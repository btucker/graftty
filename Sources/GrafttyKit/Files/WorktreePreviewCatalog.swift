import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Host-owned snapshots, indexed by worktree rather than the current display owner.
/// Only opaque offer IDs cross the wire; filenames never become host paths.
struct WorktreePreviewCatalog {
    struct Record: Codable {
        let worktree: String
        let offers: [RemoteOpenOffer]
        /// An agent's last message, kept as a question's document. Each pane has at most one.
        var isMessage: Bool? = nil
    }
    let directory: URL?
    private var records: [Record] = []
    private var memory: [UUID: Data] = [:]
    private var loaded = false
    private var indexSignature: TeamFileSignature?
    private var needsBlobCleanup = false

    private static let lifetime: TimeInterval = 7 * 24 * 60 * 60
    private var nextExpiry = Date.distantPast
    private(set) var offerIDs: Set<UUID> = []

    init(directory: URL?) { self.directory = directory }

    // Serialize the index and its payloads across store instances. Lock the
    // directory itself so an empty catalog needs no companion file.
    private func transaction(create: Bool = false) throws -> FileHandle? {
        guard let directory else { return nil }
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        }
        let fd = GrafttyPOSIX.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw LocalIPC.posixError() }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX) == 0 else { throw LocalIPC.posixError() }
        return lock
    }

    private var indexURL: URL? { directory?.appendingPathComponent("index.json") }

    private mutating func load(now: Date, forWriting: Bool = false) throws {
        let signature = indexURL.flatMap { TeamFileSignature(path: $0.path) }
        if !loaded || signature != indexSignature {
            if let indexURL, signature != nil {
                records = try JSONDecoder().decode([Record].self, from: Data(contentsOf: indexURL))
            } else if directory != nil { records = [] }
            needsBlobCleanup = true
            nextExpiry = .distantPast
            indexSignature = signature
            loaded = true
        }
        if nextExpiry <= now { try replace(with: retained(records, now: now)) }
        if needsBlobCleanup {
            if forWriting { try cleanBlobs() }
            else { try? cleanBlobs() } // Readable, indexed files survive an unrelated failed unlink.
        }
    }

    /// Retry interrupted or failed eviction before admitting more bytes.
    private mutating func cleanBlobs() throws {
        if let directory, FileManager.default.fileExists(atPath: directory.path) {
            let live = Set(records.flatMap(\.offers).map { storedFile(for: $0, in: directory).lastPathComponent })
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path)
            where !live.contains(name) && UUID(uuidString: String(name.prefix(36))) != nil {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
        }
        needsBlobCleanup = false
    }

    mutating func publish(_ snapshots: [FilePreviewLoader.Snapshot], worktree: String,
                          paneSessionName: String, isMessage: Bool = false, now: Date) throws -> [RemoteOpenOffer] {
        let lock = try transaction(create: true)
        defer { withExtendedLifetime(lock) {} }
        try load(now: now, forWriting: true)
        try validate(snapshots)
        let group = UUID()
        let offers = snapshots.map {
            RemoteOpenOffer(id: UUID(), filename: $0.filename, byteCount: $0.bytes.count,
                paneSessionName: paneSessionName, previewKind: "file",
                previewGroupID: group, createdAt: now)
        }
        let record = Record(worktree: worktree, offers: offers, isMessage: isMessage ? true : nil)
        // Messages must not crowd real previews out of the library.
        let others = isMessage ? records.filter {
            $0.isMessage != true || $0.worktree != worktree || $0.offers.first?.paneSessionName != paneSessionName
        } : records
        try replace(with: retained(others + [record], now: now), offers: offers, snapshots: snapshots)
        if needsBlobCleanup { try cleanBlobs() }
        return offers
    }

    /// Replaces a collection's bytes under its existing identities. A client mid-download
    /// can still straddle a revision: its stale offsets fail if a file shrank, and otherwise
    /// it holds the older revision number, so its next poll fetches the collection again.
    mutating func revise(group: UUID, snapshots: [FilePreviewLoader.Snapshot], worktree: String) throws -> [RemoteOpenOffer] {
        let lock = try transaction()
        defer { withExtendedLifetime(lock) {} }
        let now = Date()
        try load(now: now, forWriting: true)
        try validate(snapshots)
        guard let index = records.firstIndex(where: { $0.worktree == worktree && $0.offers.first?.previewGroupID == group }) else {
            throw RemoteOpenStore.Failure.expired
        }
        let current = records[index].offers
        guard current.map(\.filename) == snapshots.map(\.filename) else { throw FilePreviewLoader.Failure.invalidCollection }
        let revision = (current.first?.contentRevision ?? 0) + 1
        let offers = zip(current, snapshots).map { $0.revised(byteCount: $1.bytes.count, contentRevision: revision) }
        var revised = records
        revised[index] = Record(worktree: worktree, offers: offers)
        let kept = retained(revised, now: now)
        guard kept.contains(where: { $0.offers.first?.previewGroupID == group }) else { throw RemoteOpenStore.Failure.expired }
        try replace(with: kept, offers: offers, snapshots: snapshots)
        if needsBlobCleanup { try cleanBlobs() }
        return offers
    }

    /// Records are in publication order. Keep complete collections, newest first.
    private func retained(_ candidates: [Record], now: Date) -> [Record] {
        var perWorktree: [String: Int] = [:]
        var bytesLeft = 256 * 1024 * 1024
        var kept: [Record] = []
        for record in candidates.reversed() where kept.count < 128 {
            guard let created = record.offers.first?.createdAt, created.addingTimeInterval(Self.lifetime) > now,
                  perWorktree[record.worktree, default: 0] < 32,
                  (1...FilePreviewLoader.maximumFiles).contains(record.offers.count),
                  record.offers.allSatisfy({ (0...RemoteOpenOffer.maxBytes).contains($0.byteCount) }) else { continue }
            let bytes = record.offers.reduce(0) { $0 + $1.byteCount }
            guard bytes <= bytesLeft else { continue }
            bytesLeft -= bytes
            perWorktree[record.worktree, default: 0] += 1
            kept.append(record)
        }
        return kept.reversed()
    }

    mutating func remove(worktree: String) throws {
        let lock = try transaction()
        defer { withExtendedLifetime(lock) {} }
        try load(now: Date())
        try replace(with: records.filter { $0.worktree != worktree })
        if needsBlobCleanup { try cleanBlobs() }
    }

    private mutating func replace(with kept: [Record], offers: [RemoteOpenOffer] = [],
                                  snapshots: [FilePreviewLoader.Snapshot] = []) throws {
        let retainedOffers = kept.flatMap(\.offers)
        let ids = Set(retainedOffers.map(\.id))
        if let directory, !offers.isEmpty || records.count != kept.count {
            // On write failure the old index still owns its files. The next
            // transaction reconciles any new blobs that rollback could not unlink.
            needsBlobCleanup = true
            try commit(offers, snapshots: snapshots, index: kept, to: directory)
            indexSignature = indexURL.flatMap { TeamFileSignature(path: $0.path) }
        } else if directory == nil {
            memory = memory.filter { ids.contains($0.key) }
            for (offer, snapshot) in zip(offers, snapshots) { memory[offer.id] = snapshot.bytes }
        }
        records = kept
        offerIDs = ids
        nextExpiry = kept.compactMap { $0.offers.first?.createdAt }.min()?.addingTimeInterval(Self.lifetime) ?? .distantFuture
    }

    /// Each revision has its own files, so the index alone commits it and a failure
    /// at any step leaves the previous revision readable.
    private func storedFile(for offer: RemoteOpenOffer, in directory: URL) -> URL {
        directory.appendingPathComponent(offer.id.uuidString + (offer.contentRevision.map { ".\($0)" } ?? ""))
    }

    private func commit(_ offers: [RemoteOpenOffer], snapshots: [FilePreviewLoader.Snapshot],
                        index: [Record], to directory: URL) throws {
        do {
            for (offer, snapshot) in zip(offers, snapshots) {
                try snapshot.bytes.write(to: storedFile(for: offer, in: directory), options: .atomic)
            }
            try JSONEncoder().encode(index).write(to: directory.appendingPathComponent("index.json"), options: .atomic)
        } catch {
            for offer in offers { try? FileManager.default.removeItem(at: storedFile(for: offer, in: directory)) }
            throw error
        }
    }

    private func validate(_ snapshots: [FilePreviewLoader.Snapshot]) throws {
        guard (1...FilePreviewLoader.maximumFiles).contains(snapshots.count),
              snapshots.allSatisfy({ (0...RemoteOpenOffer.maxBytes).contains($0.bytes.count) }),
              snapshots.reduce(0, { $0 + $1.bytes.count }) <= FilePreviewLoader.maximumTotalBytes else {
            throw FilePreviewLoader.Failure.invalidCollection
        }
        guard snapshots.allSatisfy({ !$0.filename.isEmpty && $0.filename != "." && $0.filename != ".."
            && !$0.filename.contains("/") && !$0.filename.contains("\0") }) else { throw FilePreviewLoader.Failure.unreadable }
    }

    mutating func list(worktree: String, now: Date) throws -> [RemoteOpenOffer] {
        let lock = try transaction()
        defer { withExtendedLifetime(lock) {} }
        try load(now: now)
        return records.filter { $0.worktree == worktree }.flatMap(\.offers)
    }

    /// One pane's previews created in `interval`, newest first, without stored messages.
    mutating func previews(worktree: String, paneSessionName: String, created interval: ClosedRange<Date>) throws -> [[RemoteOpenOffer]] {
        let lock = try transaction()
        defer { withExtendedLifetime(lock) {} }
        try load(now: Date())
        return records.reversed().filter { record in
            record.worktree == worktree && record.isMessage != true && record.offers.first?.paneSessionName == paneSessionName
                && record.offers.first?.createdAt.map(interval.contains) == true
        }.map(\.offers)
    }

    mutating func read(id: UUID, worktree: String, offset: Int, now: Date) throws -> Data? {
        let lock = try transaction()
        defer { withExtendedLifetime(lock) {} }
        try load(now: now)
        guard let offer = records.first(where: { $0.worktree == worktree && $0.offers.contains { $0.id == id } })?.offers.first(where: { $0.id == id }) else { return nil }
        guard (0...offer.byteCount).contains(offset) else { throw RemoteOpenStore.Failure.invalidOffset }
        if let directory {
            let handle = try FileHandle(forReadingFrom: storedFile(for: offer, in: directory))
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: min(RemoteOpenOffer.chunkBytes, offer.byteCount - offset)) ?? Data()
        }
        guard let bytes = memory[id] else { throw RemoteOpenStore.Failure.expired }
        return bytes.subdata(in: offset..<min(bytes.count, offset + RemoteOpenOffer.chunkBytes))
    }
}
