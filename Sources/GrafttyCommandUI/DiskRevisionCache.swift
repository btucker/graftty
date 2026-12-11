#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// Bounded, content-addressed disk cache keyed by hex revision hashes (SHA-256).
/// Persists decoded project icons and worktree drawings across app cold launches
/// so clients avoid re-fetching megabytes of static assets on every start.
public struct DiskRevisionCache: Sendable {
    private final class PruneState: @unchecked Sendable {
        private let lock = NSLock()
        private var estimatedEntryCount: Int?
        private var isScanning = false
        private var writesDuringScan = 0
        private var scanCount: Int = 0

        var directoryScanCount: Int {
            lock.lock()
            defer { lock.unlock() }
            return scanCount
        }

        func beginScanIfNeeded(maxEntries: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if isScanning {
                writesDuringScan += 1
                return false
            }
            guard let count = estimatedEntryCount else {
                isScanning = true
                writesDuringScan = 0
                return true
            }
            let next = count + 1
            estimatedEntryCount = next
            if next > maxEntries {
                isScanning = true
                writesDuringScan = 0
                return true
            }
            return false
        }

        func finishScan(remainingCount: Int?) {
            lock.lock()
            defer { lock.unlock() }
            isScanning = false
            if let remainingCount {
                scanCount &+= 1
                estimatedEntryCount = remainingCount + writesDuringScan
            }
            writesDuringScan = 0
        }
    }

    public let directory: URL
    public let maxEntries: Int
    public let maxEntryBytes: Int
    private let pruneState = PruneState()

    /// Diagnostic counter for tests verifying amortized directory scans on writes.
    var directoryScanCount: Int { pruneState.directoryScanCount }

    public init(directory: URL, maxEntries: Int = 256, maxEntryBytes: Int = 262_144) {
        self.directory = directory
        self.maxEntries = maxEntries
        self.maxEntryBytes = maxEntryBytes
    }

    public static var defaultIconsDirectory: URL {
        cachesRoot.appendingPathComponent("ProjectIcons", isDirectory: true)
    }

    public static var defaultDrawingsDirectory: URL {
        cachesRoot.appendingPathComponent("WorktreeDrawings", isDirectory: true)
    }

    private static var cachesRoot: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Graftty", isDirectory: true)
    }

    public func read(revision: String) -> Data? {
        guard let url = fileURL(for: revision),
              let data = try? Data(contentsOf: url),
              !data.isEmpty, data.count <= maxEntryBytes else { return nil }
        return data
    }

    public func write(_ data: Data, revision: String) {
        guard !data.isEmpty, data.count <= maxEntryBytes, let url = fileURL(for: revision) else { return }
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int,
           size > 0, size <= maxEntryBytes {
            return
        }
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            return
        }
        if pruneState.beginScanIfNeeded(maxEntries: maxEntries) {
            pruneIfNeeded(fileManager: fm)
        }
    }

    private func fileURL(for revision: String) -> URL? {
        guard !revision.isEmpty, revision.count <= 128,
              revision.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":") }) else {
            return nil
        }
        // Hash the revision to a fixed-length lowercase hex filename so `:` vs `_`
        // and case-insensitive APFS filenames can never collide.
        let digest = SHA256.hash(data: Data(revision.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".png", isDirectory: false)
    }

    private func pruneIfNeeded(fileManager fm: FileManager) {
        var recordedCount: Int?
        defer { pruneState.finishScan(remainingCount: recordedCount) }
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        guard urls.count > maxEntries else {
            recordedCount = urls.count
            return
        }
        let targetCount = maxEntries >= 8 ? max(1, (maxEntries * 7) / 8) : max(0, maxEntries)
        let dated: [(url: URL, date: Date)] = urls.map { url in
            let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, date)
        }
        let sorted = dated.sorted { $0.date < $1.date }
        let removeCount = max(0, urls.count - targetCount)
        var removed = 0
        for stale in sorted.prefix(removeCount) {
            if (try? fm.removeItem(at: stale.url)) != nil {
                removed += 1
            }
        }
        recordedCount = urls.count - removed
    }
}
