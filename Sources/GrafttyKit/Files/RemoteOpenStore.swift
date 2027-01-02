import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// Holds explicit file offers, never a remotely supplied filesystem path.
/// Bytes are snapshotted so edits on the host cannot corrupt an in-flight preview;
/// a followed preview takes new bytes only through an explicit revision.
public actor RemoteOpenStore {
    public static let shared: RemoteOpenStore = {
        // A deletion test running in the app must never prune the user's previews.
        if NSClassFromString("XCTestCase") != nil { return RemoteOpenStore() }
        return RemoteOpenStore(previewDirectory: AppState.defaultDirectory.appendingPathComponent("WorktreePreviews", isDirectory: true))
    }()
    private struct Entry {
        let offer: RemoteOpenOffer
        let worktree: String
        let bytes: Data
        let expires: Date
        let previewRevision: UInt64?
        var catalogDelivery = false
    }
    private var entries: [Entry] = []
    private var pendingRemovals = Set<String>()
    private var pendingPreviewRequests: [UUID: String] = [:]

    public func beginPreviewRequest(worktree: String) -> UUID {
        let token = UUID()
        pendingPreviewRequests[token] = worktree
        return token
    }

    public func endPreviewRequest(_ token: UUID) { pendingPreviewRequests.removeValue(forKey: token) }

    private var catalog: WorktreePreviewCatalog
    public init(previewDirectory: URL? = nil) { catalog = WorktreePreviewCatalog(directory: previewDirectory) }

    public func publishPreviews(_ snapshots: [FilePreviewLoader.Snapshot], worktree: String,
                                paneSessionName: String, ownerDeviceID: RemoteDeviceID?,
                                previewRevision: UInt64 = 0, request: UUID? = nil, now: Date = Date()) throws -> [RemoteOpenOffer] {
        if let request, pendingPreviewRequests.removeValue(forKey: request) != worktree { throw Failure.superseded }
        try finishRemovalIfNeeded(worktree)
        purge(now: now)
        guard !entries.contains(where: { $0.worktree == worktree && $0.offer.paneSessionName == paneSessionName
            && ($0.previewRevision ?? 0) > previewRevision }) else { throw Failure.superseded }
        // Stored offers have no automatic recipient. Only the live, expiring
        // delivery overlay below can ask a device to open a preview.
        let published = try catalog.publish(snapshots, worktree: worktree, paneSessionName: paneSessionName, now: now)
        let retained = catalog.offerIDs
        entries.removeAll { ($0.catalogDelivery && !retained.contains($0.offer.id))
            || ($0.worktree == worktree && $0.offer.paneSessionName == paneSessionName && $0.previewRevision != nil) }
        guard let ownerDeviceID else { return published }
        let deliveries = published.map { offer in
            RemoteOpenOffer(id: offer.id, filename: offer.filename, byteCount: offer.byteCount,
                paneSessionName: offer.paneSessionName, previewKind: offer.previewKind,
                previewOwnerDeviceID: ownerDeviceID, previewGroupID: offer.previewGroupID, createdAt: offer.createdAt)
        }
        for offer in deliveries {
            entries.append(Entry(offer: offer, worktree: worktree, bytes: Data(),
                expires: now.addingTimeInterval(900), previewRevision: previewRevision, catalogDelivery: true))
        }
        return deliveries
    }

    /// Stores a question's document without a recipient, leaving any pending delivery alone.
    func publishQuestionDocument(_ snapshots: [FilePreviewLoader.Snapshot], worktree: String, paneSessionName: String,
                                 isMessage: Bool, request: UUID, now: Date) throws -> UUID {
        if pendingPreviewRequests.removeValue(forKey: request) != worktree { throw Failure.superseded }
        try finishRemovalIfNeeded(worktree)
        let published = try catalog.publish(snapshots, worktree: worktree, paneSessionName: paneSessionName,
                                            isMessage: isMessage, now: now)
        let retained = catalog.offerIDs
        entries.removeAll { $0.catalogDelivery && !retained.contains($0.offer.id) }
        guard let group = published.first?.previewGroupID, let first = published.first, retained.contains(first.id) else {
            throw Failure.expired
        }
        return group
    }

    /// A pane's newest preview in `interval`, or a copy that every device can list.
    func latestPreview(worktree: String, paneSessionName: String, created interval: ClosedRange<Date>,
                       request: UUID, now: Date) -> UUID? {
        purge(now: now)
        guard let offers = (try? catalog.previews(worktree: worktree, paneSessionName: paneSessionName, created: interval))?.first,
              let group = offers.first?.previewGroupID else { return nil }
        guard isAddressed(group) else { return group }
        let copy = try? publishQuestionDocument(offers.map { .init(filename: $0.filename, bytes: try contents(of: $0, worktree: worktree)) },
                                                worktree: worktree, paneSessionName: paneSessionName, isMessage: false,
                                                request: request, now: now)
        return copy ?? group
    }

    /// Until its delivery ends, only the recipient can list this preview (REMOTE-13.83).
    private func isAddressed(_ group: UUID) -> Bool {
        entries.contains { $0.offer.previewGroupID == group && $0.offer.previewOwnerDeviceID != nil }
    }

    /// The newest of a pane's previews in `interval` with exactly these files that every device can list.
    func preview(matching snapshots: [FilePreviewLoader.Snapshot], worktree: String, paneSessionName: String,
                 created interval: ClosedRange<Date>, now: Date) -> UUID? {
        purge(now: now)
        let candidates = (try? catalog.previews(worktree: worktree, paneSessionName: paneSessionName, created: interval)) ?? []
        return candidates.first { offers in
            offers.map(\.filename) == snapshots.map(\.filename) && offers.map(\.byteCount) == snapshots.map(\.bytes.count)
                && offers.first?.previewGroupID.map(isAddressed) == false
                && zip(offers, snapshots).allSatisfy { (try? contents(of: $0, worktree: worktree)) == $1.bytes }
        }?.first?.previewGroupID
    }

    private func contents(of offer: RemoteOpenOffer, worktree: String) throws -> Data {
        var bytes = Data()
        while bytes.count < offer.byteCount {
            guard let chunk = try catalog.read(id: offer.id, worktree: worktree, offset: bytes.count, now: Date()), !chunk.isEmpty else {
                throw Failure.expired
            }
            bytes.append(chunk)
        }
        return bytes
    }

    /// Updates a stored collection whose source files changed. A pending delivery
    /// keeps its recipient and expiry, and tracks the new bytes.
    public func revisePreview(group: UUID, snapshots: [FilePreviewLoader.Snapshot], worktree: String) throws -> [RemoteOpenOffer] {
        try finishRemovalIfNeeded(worktree)
        let revised = try catalog.revise(group: group, snapshots: snapshots, worktree: worktree)
        let offers = Dictionary(uniqueKeysWithValues: revised.map { ($0.id, $0) })
        entries = entries.map { entry in
            guard entry.worktree == worktree, let offer = offers[entry.offer.id] else { return entry }
            return Entry(offer: entry.offer.revised(byteCount: offer.byteCount, contentRevision: offer.contentRevision ?? 0),
                         worktree: worktree, bytes: entry.bytes, expires: entry.expires, previewRevision: entry.previewRevision, catalogDelivery: entry.catalogDelivery)
        }
        return revised
    }

    public enum Failure: LocalizedError, Equatable {
        case invalidFile, invalidBrowserOwner, tooLarge, expired, invalidOffset, superseded, notControlling
        /// The device can't open this link's address.
        case unopenableAddress(URL)
        case outsideWorktree(UInt16)
        case controlChanged
        public var errorDescription: String? {
            switch self {
            case .invalidFile: "Choose a readable regular file."
            case .invalidBrowserOwner: "The device that controls this pane is unavailable. Try again."
            case .tooLarge: "File previews are limited to 20 MB."
            case .expired: "This file offer expired. Run graftty open again."
            case .invalidOffset: "Invalid file download offset."
            case .superseded: "A newer request already replaced this preview."
            case .notControlling: "Take control of the pane that opened this link and try again."
            case .unopenableAddress(let url): BrowserPlace.cannotOpen(url, on: "The device that controls this pane")
            case .outsideWorktree(let port):
                "Port \(port) isn’t part of this worktree. Start the server in this worktree, then try again."
            case .controlChanged: "Another device took control of this pane. Try again."
            }
        }
    }

    public func offer(
        file: URL,
        worktree: String,
        browserOwnerClientID: DisplayClientID? = nil,
        paneSessionName: String? = nil,
        controlEpoch: UInt64? = nil,
        server: BrowserTunnelApprovalStore.KnownServer? = nil,
        now: Date = Date()
    ) throws -> RemoteOpenOffer {
        if !file.isFileURL {
            guard let destination = BrowserDestination(url: file), !destination.isBlocked else {
                throw Failure.unopenableAddress(file)
            }
            purge(now: now)
            let expires = now.addingTimeInterval(900)
            guard let browserOwnerClientID,
                  let deviceID = BrowserTunnelApprovalStore.deviceID(for: browserOwnerClientID) else {
                throw Failure.invalidBrowserOwner
            }
            if let server {
                BrowserTunnelApprovalStore.shared.approve(
                    deviceID: deviceID, host: destination.host, port: destination.port, until: expires, server: server
                )
            }
            if entries.count >= 20 { evictOldest() }
            let offer = RemoteOpenOffer(id: UUID(), filename: file.absoluteString, byteCount: 0, url: file,
                                        paneSessionName: paneSessionName, browserOwnerDeviceID: deviceID,
                                        controlEpoch: controlEpoch, createdAt: now)
            entries.append(Entry(offer: offer, worktree: worktree, bytes: Data(), expires: expires, previewRevision: nil))
            return offer
        }
        let snapshot: FilePreviewLoader.Snapshot
        do { snapshot = try FilePreviewLoader.snapshot(file) }
        catch FilePreviewLoader.Failure.tooLarge { throw Failure.tooLarge }
        catch { throw Failure.invalidFile }
        return try offerSnapshot(bytes: snapshot.bytes, filename: snapshot.filename, worktree: worktree,
                                 paneSessionName: paneSessionName, now: now)
    }

    /// Offers what `graftty open` was given to the device that controls the pane, which can change while this looks
    /// for the link's server or reads the file.
    @discardableResult
    public nonisolated func offer(
        _ target: OpenResourceTarget,
        to client: DisplayClientID,
        fileRecipient: RemoteDeviceID?,
        worktree: String,
        paneSessionName: String?,
        controlEpoch: UInt64? = nil,
        listeners: WorktreeListeners,
        stillControls: @Sendable () -> Bool = { true }
    ) async throws -> RemoteOpenOffer {
        switch target {
        case .web(let url):
            var server: BrowserTunnelApprovalStore.KnownServer?
            if let link = BrowserDestination(url: url), link.isLoopback {
                guard let listening = await WorktreePageAccessStore.shared.server(at: link, in: worktree, listeners: listeners) else {
                    throw Failure.outsideWorktree(link.port)
                }
                server = .init(link: link, worktree: worktree, listening: listening)
            }
            guard stillControls() else { throw Failure.controlChanged }
            return try await offer(file: url, worktree: worktree, browserOwnerClientID: client,
                                   paneSessionName: paneSessionName, controlEpoch: controlEpoch, server: server)
        case .document(let document):
            let snapshot = try await OffMainIO.run { try document.snapshot() }
            guard stillControls() else { throw Failure.controlChanged }
            return try await offerSnapshot(bytes: snapshot.bytes, filename: snapshot.filename, worktree: worktree,
                                           paneSessionName: paneSessionName, browserOwnerDeviceID: fileRecipient,
                                           controlEpoch: controlEpoch)
        }
    }

    /// Inserts a collection atomically so polling never observes half a request.
    public func offerPreviews(_ snapshots: [FilePreviewLoader.Snapshot], worktree: String,
                              paneSessionName: String, previewRevision: UInt64,
                              ownerDeviceID: RemoteDeviceID, now: Date = Date()) throws -> [RemoteOpenOffer] {
        guard (1...FilePreviewLoader.maximumFiles).contains(snapshots.count) else {
            throw FilePreviewLoader.Failure.invalidCollection
        }
        guard snapshots.allSatisfy({ $0.bytes.count <= RemoteOpenOffer.maxBytes }),
              snapshots.reduce(0, { $0 + $1.bytes.count }) <= FilePreviewLoader.maximumTotalBytes else { throw Failure.tooLarge }
        guard snapshots.allSatisfy({ !$0.filename.isEmpty && $0.filename != "." && $0.filename != ".."
            && !$0.filename.contains("/") && !$0.filename.contains("\0") }) else { throw Failure.invalidFile }
        purge(now: now)
        guard !entries.contains(where: { $0.worktree == worktree && $0.offer.paneSessionName == paneSessionName
            && ($0.previewRevision ?? 0) > previewRevision }) else { throw Failure.superseded }
        entries.removeAll { $0.worktree == worktree && $0.offer.paneSessionName == paneSessionName && $0.previewRevision != nil }
        let byteCount = snapshots.reduce(0) { $0 + $1.bytes.count }
        while entries.count + snapshots.count > 20 || entries.reduce(0, { $0 + $1.bytes.count }) + byteCount > FilePreviewLoader.maximumTotalBytes {
            evictOldest()
        }
        let group = UUID()
        return snapshots.map { snapshot in
            let offer = RemoteOpenOffer(id: UUID(), filename: snapshot.filename, byteCount: snapshot.bytes.count,
                                       paneSessionName: paneSessionName, previewKind: "file",
                                       previewOwnerDeviceID: ownerDeviceID, previewGroupID: group, createdAt: now)
            entries.append(Entry(offer: offer, worktree: worktree, bytes: snapshot.bytes,
                                 expires: now.addingTimeInterval(900), previewRevision: previewRevision))
            return offer
        }
    }

    /// Offers bytes already read and validated by a native preview loader.
    public func offerSnapshot(bytes: Data, filename: String, worktree: String,
                              paneSessionName: String? = nil, previewRevision: UInt64? = nil,
                              previewKind: String? = nil, previewOwnerDeviceID: RemoteDeviceID? = nil,
                              browserOwnerDeviceID: RemoteDeviceID? = nil, controlEpoch: UInt64? = nil,
                              now: Date = Date()) throws -> RemoteOpenOffer {
        guard bytes.count <= RemoteOpenOffer.maxBytes else { throw Failure.tooLarge }
        guard !filename.isEmpty, URL(fileURLWithPath: filename).lastPathComponent == filename else { throw Failure.invalidFile }
        purge(now: now)
        if let previewRevision, let paneSessionName {
            let priorPreviews = entries.filter {
                $0.worktree == worktree && $0.offer.paneSessionName == paneSessionName && $0.previewRevision != nil
            }
            guard !priorPreviews.contains(where: { ($0.previewRevision ?? 0) > previewRevision }) else { throw Failure.superseded }
            entries.removeAll {
                $0.worktree == worktree && $0.offer.paneSessionName == paneSessionName && $0.previewRevision != nil
            }
        }
        while entries.count >= 20 || entries.reduce(0, { $0 + $1.bytes.count }) + bytes.count > 50 * 1024 * 1024 {
            evictOldest()
        }
        let offer = RemoteOpenOffer(id: UUID(), filename: filename, byteCount: bytes.count, paneSessionName: paneSessionName,
                                    browserOwnerDeviceID: browserOwnerDeviceID, controlEpoch: controlEpoch, previewKind: previewKind, previewOwnerDeviceID: previewOwnerDeviceID, createdAt: now)
        entries.append(Entry(offer: offer, worktree: worktree, bytes: bytes, expires: now.addingTimeInterval(900),
                             previewRevision: previewRevision))
        return offer
    }

    public func removeWorktree(_ worktree: String) throws {
        entries.removeAll { $0.worktree == worktree }
        pendingPreviewRequests = pendingPreviewRequests.filter { $0.value != worktree }
        pendingRemovals.insert(worktree)
        try finishRemovalIfNeeded(worktree)
    }

    public func worktreeRemoved(_ worktree: String) {
        do { try removeWorktree(worktree) }
        catch { NSLog("[Graftty] Preview cleanup is pending: %@", error.localizedDescription) }
    }

    private func finishRemovalIfNeeded(_ worktree: String) throws {
        guard pendingRemovals.contains(worktree) else { return }
        try catalog.remove(worktree: worktree)
        pendingRemovals.remove(worktree)
    }

    public func withdraw(id: UUID, worktree: String) {
        guard let entry = entries.first(where: { $0.offer.id == id && $0.worktree == worktree }) else { return }
        if let group = entry.offer.previewGroupID {
            entries.removeAll { $0.offer.previewGroupID == group && $0.worktree == worktree }
        } else { entries.removeAll { $0.offer.id == id && $0.worktree == worktree } }
    }

    public func list(worktree: String, now: Date = Date()) -> [RemoteOpenOffer] {
        purge(now: now)
        do { try finishRemovalIfNeeded(worktree) } catch { return [] }
        let stored = (try? catalog.list(worktree: worktree, now: now)) ?? []
        let storedIDs = Set(stored.map(\.id))
        let delivery = entries.filter { $0.worktree == worktree && (!$0.catalogDelivery || storedIDs.contains($0.offer.id)) }.map(\.offer)
        let overrides = Dictionary(uniqueKeysWithValues: delivery.map { ($0.id, $0) })
        return delivery.filter { !storedIDs.contains($0.id) } + stored.map { overrides[$0.id] ?? $0 }
    }

    /// Remote callers must supply the authenticated transport identity.
    public func list(worktree: String, deviceID: RemoteDeviceID, now: Date = Date()) -> [RemoteOpenOffer] {
        list(worktree: worktree, now: now).filter { isVisible($0, to: deviceID) }
    }

    /// A link that this device was asked to open.
    public func link(id: UUID, worktree: String, deviceID: RemoteDeviceID, now: Date = Date()) throws -> (url: URL, paneSessionName: String?) {
        purge(now: now)
        guard let offer = entries.first(where: { $0.offer.id == id && $0.worktree == worktree })?.offer,
              offer.browserOwnerDeviceID == deviceID, let url = offer.url else { throw Failure.expired }
        return (url, offer.paneSessionName)
    }

    public func read(id: UUID, worktree: String, offset: Int, deviceID: RemoteDeviceID, now: Date = Date()) throws -> Data {
        purge(now: now)
        let delivery = entries.first { $0.offer.id == id && $0.worktree == worktree }
        let offer = try delivery?.offer ?? catalog.list(worktree: worktree, now: now).first { $0.id == id }
        guard let offer, isVisible(offer, to: deviceID) else { throw Failure.expired }
        return try read(id: id, worktree: worktree, offset: offset, now: now)
    }

    public func read(id: UUID, worktree: String, offset: Int, now: Date = Date()) throws -> Data {
        purge(now: now)
        try finishRemovalIfNeeded(worktree)
        if let bytes = try catalog.read(id: id, worktree: worktree, offset: offset, now: now) { return bytes }
        guard let entry = entries.first(where: { !$0.catalogDelivery && $0.offer.id == id && $0.worktree == worktree }) else {
            throw Failure.expired
        }
        guard offset >= 0, offset <= entry.bytes.count else { throw Failure.invalidOffset }
        return entry.bytes.subdata(in: offset..<min(entry.bytes.count, offset + RemoteOpenOffer.chunkBytes))
    }

    private func isVisible(_ offer: RemoteOpenOffer, to deviceID: RemoteDeviceID) -> Bool {
        (offer.previewOwnerDeviceID == nil || offer.previewOwnerDeviceID == deviceID)
            && (offer.browserOwnerDeviceID == nil || offer.browserOwnerDeviceID == deviceID)
    }

    private func evictOldest() {
        guard let first = entries.first else { return }
        if let group = first.offer.previewGroupID {
            entries.removeAll { $0.offer.previewGroupID == group }
        } else { entries.removeFirst() }
    }

    private func purge(now: Date) { entries.removeAll { $0.expires <= now } }
}

/// Records the Mac user's short-lived approval created by `graftty open URL`.
/// The SSH host still applies each paired device's port-tunnel capability;
/// this store only supplies the approval required by `askEachTime`.
public final class BrowserTunnelApprovalStore: @unchecked Sendable {
    public struct PortRequestContext: Sendable {
        public let deviceID: RemoteDeviceID
        public let capability: PairedDeviceCapabilities.PortTunnel
        /// The device already reached a server that accepts network connections, and may reach its restart.
        var hasNetworkServer = false
        let found = NIOLockedValueBox<PortBinding?>(nil)

        public init(deviceID: RemoteDeviceID, capability: PairedDeviceCapabilities.PortTunnel) {
            self.deviceID = deviceID
            self.capability = capability
        }
    }

    @TaskLocal public static var portRequest: PortRequestContext?

    public static let shared = BrowserTunnelApprovalStore()
    private struct Approval {
        /// `graftty open`, sign-in and the host's own confirmation approve a port for a set time.
        var fixedUntil = Date.distantPast
        var confirmedUntil = Date.distantPast
        var opened: OpenedServer?

        func isActive(at now: Date) -> Bool {
            fixedUntil > now || opened.map { !$0.wasReplaced && $0.expires > now } ?? false
        }
        func isWorthKeeping(at now: Date) -> Bool {
            isActive(at: now) || opened.map { $0.expires.addingTimeInterval(BrowserTunnelApprovalStore.longestPause) > now } ?? false
        }
    }
    /// How long an open page can make no connections and still get its access back.
    private static let longestPause: TimeInterval = 24 * 60 * 60
    private struct OpenedServer {
        var known: KnownServer
        var expires: Date
        var wasReplaced = false
    }
    public static let accessDuration: TimeInterval = 900
    private let lock = NSLock()
    private var approvals: [RemoteDeviceID: [BrowserDestination: Approval]] = [:]
    private var revisions: [RemoteDeviceID: UInt64] = [:]
    private var subscribers: [UUID: AsyncStream<RemoteDeviceID>.Continuation] = [:]

    private let servers: ListeningServerReader

    public convenience init() { self.init(servers: .live) }
    init(servers: ListeningServerReader) { self.servers = servers }

    public func permits(_ listener: WorktreePort, request: PortRequestContext? = BrowserTunnelApprovalStore.portRequest) -> Bool {
        guard let url = listener.url, let destination = BrowserDestination(url: url), !destination.isBlocked else { return false }
        if listener.scope == .loopback { return destination.isLoopback }
        guard let request else { return false }
        if request.capability == .allowedLoopback || request.hasNetworkServer { return destination.isLoopback }
        return request.capability == .askEachTime && isApproved(deviceID: request.deviceID, host: destination.host,
            port: Int(destination.port), requiresHostConfirmation: true)
    }

    /// Like `permits`, and notes which process the device is about to reach.
    /// The host's own confirmation is for a set time, so that access isn't tied to a process that could renew it.
    public func admits(_ listener: WorktreePort, among bindings: [PortBinding]) -> Bool {
        guard permits(listener) else { return false }
        if let request = Self.portRequest,
           listener.scope == .loopback || request.capability == .allowedLoopback || request.hasNetworkServer {
            let server = bindings.filter { $0.port == listener.port && $0.host == listener.host }.min { $0.pid < $1.pid }
            request.found.withLockedValue { $0 = server }
        }
        return true
    }

    /// The server that a device opened, and the request that finds it in its worktree.
    public struct KnownServer: Sendable {
        var listening: ListeningServer
        let request: WorktreeManagementRequest

        init(listening: ListeningServer, request: WorktreeManagementRequest) {
            self.listening = listening
            self.request = request
        }

        init(link: BrowserDestination, worktree: String, listening: ListeningServer) {
            // A server on every IPv6 address answers at 127.0.0.1 too, but a scan shows only the IPv6 address.
            let isAtLink = BrowserDestination(host: listening.binding.host, port: Int(link.port))
                .map { AgentLink.accepts($0, for: link.host) } ?? false
            let host = isAtLink ? link.host : listening.binding.host
            self.init(listening: listening, request: .openResource(worktreeID: worktree,
                                                                   request: .port(link.port, host: host, session: nil)))
        }
    }

    public func serverFound(by context: PortRequestContext, for request: WorktreeManagementRequest) -> KnownServer? {
        context.found.withLockedValue { $0 }.flatMap(servers.read).map { KnownServer(listening: $0, request: request) }
    }

    /// Answers `.ok` if the device may connect now, and renews access to a server that it opened.
    /// An open page can also restore access that ran out while it made no connections.
    public func access(by peer: TrustedPeer, host: String, port: Int, pageIsOpen: Bool, now: Date = Date(),
                       resolve: @Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse) async -> WorktreeManagementResponse {
        guard peer.capabilities.portTunnel != .disabled else { return PageAccess.disabled }
        let context = PortRequestContext(deviceID: peer.id, capability: peer.capabilities.portTunnel)
        let ended = PageAccess.accessEnded(UInt16(clamping: port))
        guard let destination = BrowserDestination(host: host, port: port).map(Self.shared) else { return ended }
        let (approval, revision) = lock.withLock {
            (approvals[context.deviceID]?[destination], revisions[context.deviceID, default: 0])
        }
        guard let approval, approval.isWorthKeeping(at: now) else { return ended }
        var answer = ended
        if let opened = approval.opened {
            if opened.wasReplaced { answer = PageAccess.serverChanged(destination.port) }
            else if opened.expires > now || pageIsOpen && Self.renews(opened.known.listening, for: context.capability) {
                let identity = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
                guard let checked = await PairedHostRequest.$identity.withValue(identity, operation: {
                    await check(opened.known, at: destination, context: context, revision: revision, now: now, resolve: resolve)
                }) else {
                    return await access(by: peer, host: host, port: port, pageIsOpen: pageIsOpen, now: now, resolve: resolve)
                }
                answer = checked
            }
        }
        return lock.withLock {
            guard revisions[context.deviceID, default: 0] == revision else { return ended }
            return approval.fixedUntil > now ? .ok : answer
        }
    }

    /// With "ask each time", only the host can give longer access to a server that accepts network connections.
    private static func renews(_ server: ListeningServer, for capability: PairedDeviceCapabilities.PortTunnel) -> Bool {
        server.binding.scope == .loopback || capability == .allowedLoopback
    }

    /// `nil` if the device opened the port again during the check.
    private func check(_ known: KnownServer, at destination: BrowserDestination, context: PortRequestContext, revision: UInt64, now: Date,
                       resolve: @Sendable (WorktreeManagementRequest) async -> WorktreeManagementResponse) async -> WorktreeManagementResponse? {
        var current = known.listening
        var context = context
        context.hasNetworkServer = current.binding.scope == .lan
        var isSameServer = await servers.isListening(current)
        if !isSameServer {
            let response = await Self.$portRequest.withValue(context) { await resolve(known.request) }
            guard case .openResource(.url(let url)) = response else {
                if case .error = response { return response }
                return PageAccess.serverStopped(destination.port)
            }
            // A link to localhost can lead to a server on a numeric address.
            guard let answered = BrowserDestination(url: url), answered.port == destination.port,
                  Self.shared(answered) == destination || AgentLink.accepts(answered, for: destination.host)
                    || answered.host == current.binding.host else {
                return PageAccess.serverStopped(destination.port)
            }
            if let found = serverFound(by: context, for: known.request)?.listening {
                isSameServer = found.isSameProcess(as: current) || found.isRestart(of: current)
                if isSameServer { current = found }
            } else if context.found.withLockedValue({ $0?.pid == current.binding.pid }) {
                // The scan began before the server stopped.
                return PageAccess.serverStopped(destination.port)
            }
        }
        return lock.withLock {
            guard revisions[context.deviceID, default: 0] == revision,
                  var opened = approvals[context.deviceID]?[destination]?.opened else {
                return PageAccess.accessEnded(destination.port)
            }
            let latest = opened.known.listening
            guard latest.isSameProcess(as: known.listening) || latest.isSameProcess(as: current) else { return nil }
            if isSameServer {
                opened.known.listening = current
                if Self.renews(current, for: context.capability) {
                    opened.expires = max(opened.expires, now.addingTimeInterval(Self.accessDuration))
                }
            } else { opened.wasReplaced = true }
            approvals[context.deviceID]?[destination]?.opened = opened
            return isSameServer ? .ok : PageAccess.serverChanged(destination.port)
        }
    }

    /// Every localhost name reaches the same server, so they share an approval.
    private static func shared(_ destination: BrowserDestination) -> BrowserDestination {
        BrowserDestination(host: destination.canonicalHost, port: Int(destination.port)) ?? destination
    }

    public func revision(for deviceID: RemoteDeviceID) -> UInt64 {
        lock.withLock { revisions[deviceID, default: 0] }
    }

    /// Non-loopback endpoints require host confirmation of the numeric address and port.
    @discardableResult
    public func approve(deviceID: RemoteDeviceID, host: String = "localhost", port: UInt16, until expiry: Date,
                        requiredRevision: UInt64? = nil, hostConfirmed: Bool = false, server: KnownServer? = nil) -> Bool {
        guard let destination = BrowserDestination(host: host, port: Int(port)),
              destination.numericHost != nil, !destination.isBlocked,
              destination.isLoopback || hostConfirmed else { return false }
        return lock.withLock {
            if let requiredRevision, requiredRevision != revisions[deviceID, default: 0] { return false }
            let destination = Self.shared(destination)
            var approval = approvals[deviceID]?[destination] ?? Approval()
            if let server { approval.opened = OpenedServer(known: server, expires: expiry) }
            else { approval.fixedUntil = max(approval.fixedUntil, expiry) }
            if hostConfirmed { approval.confirmedUntil = max(approval.confirmedUntil, expiry) }
            approvals[deviceID, default: [:]][destination] = approval
            return true
        }
    }

    public func isApproved(deviceID: RemoteDeviceID, host: String, port: Int, now: Date = Date(),
                           requiresHostConfirmation: Bool = false) -> Bool {
        guard let destination = BrowserDestination(host: host, port: port) else { return false }
        return lock.withLock {
            let kept = approvals[deviceID]?.filter { $0.value.isWorthKeeping(at: now) } ?? [:]
            approvals[deviceID] = kept.isEmpty ? nil : kept
            guard let approval = kept[Self.shared(destination)], approval.isActive(at: now) else { return false }
            return !requiresHostConfirmation || approval.confirmedUntil > now
        }
    }

    /// The address to dial for a server that the device opened. `localhost` can also lead to another program,
    /// which uses the same port at the other localhost address.
    public func listeningHost(deviceID: RemoteDeviceID, host: String, port: Int, now: Date = Date()) -> String? {
        guard let destination = BrowserDestination(host: host, port: port) else { return nil }
        return lock.withLock {
            guard let opened = approvals[deviceID]?[Self.shared(destination)]?.opened,
                  !opened.wasReplaced, opened.expires > now else { return nil }
            return opened.known.listening.binding.host
        }
    }

    public func revoke(deviceID: RemoteDeviceID) {
        let streams = lock.withLock {
            approvals[deviceID] = nil
            revisions[deviceID, default: 0] &+= 1
            return Array(subscribers.values)
        }
        for stream in streams { stream.yield(deviceID) }
    }

    public func revocations() -> AsyncStream<RemoteDeviceID> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RemoteDeviceID>.makeStream()
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.subscribers[id] = nil }
        }
        lock.withLock { subscribers[id] = continuation }
        return stream
    }

    public static func deviceID(for ownerClientID: DisplayClientID) -> RemoteDeviceID? {
        // TerminalSessionHandler names mobile owners ssh-<device ID>-<session UUID>.
        let raw = ownerClientID.rawValue
        guard raw.hasPrefix("ssh-"), raw.count > 41 else { return nil }
        let suffix = String(raw.suffix(37))
        guard suffix.first == "-", UUID(uuidString: String(suffix.dropFirst())) != nil else { return nil }
        let device = String(raw.dropFirst(4).dropLast(37))
        guard !device.isEmpty else { return nil }
        return RemoteDeviceID(value: device)
    }

}
