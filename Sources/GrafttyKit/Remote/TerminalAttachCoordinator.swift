import Foundation
import GrafttyProtocol
#if canImport(os)
import os
#endif

public final class DisplayOwnershipBroadcaster: @unchecked Sendable {
    internal final class Registration: @unchecked Sendable {
        private let onCancel: () -> Void
        private let lock = NSLock()
        private var cancelled = false

        init(onCancel: @escaping () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            lock.lock()
            if cancelled {
                lock.unlock()
                return
            }
            cancelled = true
            lock.unlock()
            onCancel()
        }

        deinit {
            cancel()
        }
    }

    private struct Subscriber {
        let clientID: DisplayClientID
        let send: @Sendable (DisplayOwnershipSnapshot) -> Void
    }

    private let lock = NSLock()
    private var subscribers: [String: [UUID: Subscriber]] = [:]
    /// Held for the broadcaster's lifetime so it stays subscribed to the
    /// shared ownership store; cancels (unsubscribes) when this broadcaster
    /// is torn down.
    private var storeObserverToken: SessionDisplayOwnershipStore.ObserverToken?

    /// When `store` is provided, the broadcaster subscribes to every owner
    /// mutation on it and re-broadcasts the snapshot to connected clients.
    /// This is what propagates *Mac-host* ownership changes — those mutate the
    /// shared store directly (via `HostManagedZmxOwnership`) and never pass
    /// through this bridge's own broadcast calls, so without this subscription
    /// web/iOS followers never learn the Mac took or released the display.
    public init(store: SessionDisplayOwnershipStore? = nil) {
        if let store {
            storeObserverToken = store.addObserver { [weak self] snapshot in
                self?.broadcast(snapshot)
            }
        }
    }

    func register(
        sessionName: String,
        clientID: DisplayClientID,
        send: @escaping @Sendable (DisplayOwnershipSnapshot) -> Void
    ) -> Registration {
        let id = UUID()
        lock.lock()
        var sessionSubscribers = subscribers[sessionName] ?? [:]
        sessionSubscribers[id] = Subscriber(clientID: clientID, send: send)
        subscribers[sessionName] = sessionSubscribers
        lock.unlock()

        return Registration { [weak self] in
            self?.unregister(sessionName: sessionName, id: id)
        }
    }

    func broadcast(_ snapshot: DisplayOwnershipSnapshot) {
        lock.lock()
        let sends = subscribers[snapshot.sessionName]?.values.map(\.send) ?? []
        lock.unlock()

        for send in sends {
            send(snapshot)
        }
    }

    private func unregister(sessionName: String, id: UUID) {
        lock.lock()
        if var sessionSubscribers = subscribers[sessionName] {
            sessionSubscribers.removeValue(forKey: id)
            subscribers[sessionName] = sessionSubscribers.isEmpty ? nil : sessionSubscribers
        }
        lock.unlock()
    }
}

/// The reservation follows the actual buffer through clipboard or file I/O,
/// even if ownership changes while that asynchronous work is still queued.
final class HostUploadBudget: @unchecked Sendable {
    static let shared = HostUploadBudget(limit: 64 * 1024 * 1024)
    private let lock = NSLock()
    private let limit: Int
    private var reserved = 0

    init(limit: Int) { self.limit = limit }

    final class Reservation: Sendable {
        let id: UUID
        private let count: Int
        private let budget: HostUploadBudget
        fileprivate init(id: UUID, count: Int, budget: HostUploadBudget) {
            self.id = id
            self.count = count
            self.budget = budget
        }
        deinit { budget.release(count) }
    }

    func reserve(_ count: Int, id: UUID) throws -> Reservation {
        try lock.withLock {
            guard count > 0, count <= limit - reserved else { throw ImagePasteUpload.UploadError.invalidUpload }
            reserved += count
            return Reservation(id: id, count: count, budget: self)
        }
    }

    private func release(_ count: Int) { lock.withLock { reserved -= count } }
}

/// Transport-neutral display-ownership coordinator for a single attached
/// client. Owns the handshake/claim/resize/detach flow against the shared
/// `SessionDisplayOwnershipStore` and reports outcomes back to the caller
/// via the `sendText:resize:write:` closures supplied at init. Two
/// consumers drive it today: the `/ws` bridge (`WebSocketBridgeHandler`)
/// and `GrafttyHostAgent`'s SSH terminal path (`TerminalSessionHandler`,
/// REMOTE-9) — the transport-neutral design anticipated exactly this
/// second consumer.
///
/// Made `public` (REMOTE-9) so `TerminalSessionHandler` can construct and
/// drive it directly.
public final class TerminalAttachCoordinator: @unchecked Sendable {
    /// Diagnostic trail of remote-client ownership traffic; same category as
    /// the ownership store so one predicate shows the whole handshake.
    private static let trace = Logger(subsystem: "com.graftty.app", category: "ownership-trace")

    private let sessionName: String
    private let clientID: DisplayClientID
    private let ownerIdentity: String?
    private let defaultKind: DisplayClientKind
    private let ownershipStore: SessionDisplayOwnershipStore
    private let broadcaster: DisplayOwnershipBroadcaster
    private let sendText: @Sendable (String) -> Void
    /// REMOTE-9.12: only `ownerResize` carries pixels; every other path
    /// passes a grid-only size whose zero pixels mean unspecified.
    private let resize: @Sendable (PtyProcess.WindowSize) -> Void
    private let followDisplayGrid: @Sendable (DisplayOwnershipSnapshot) -> Void
    private let write: @Sendable (Data) -> Void
    private let lock = NSLock()

    private var registration: DisplayOwnershipBroadcaster.Registration?
    private var boundProtocolClientID: DisplayClientID?
    private var attachment: (role: DisplayClientRole, grid: DisplayGrid, opensLinks: Bool)?
    private var attached: Bool { attachment != nil }
    private var detached = false
    private var lastAcceptedOwnerGrid: DisplayGrid?
    private var latestSourceGrid: DisplayGrid?
    private let supportsImagePaste: Bool
    private let pasteImage: @MainActor @Sendable (Data) -> Bool
    /// Run the final ownership check and input enqueue together on the
    /// transport's event loop, after clipboard work leaves MainActor.
    private let dispatchImageCommit: @Sendable (@escaping @Sendable () -> Void) -> Void
    /// Nil when the pane's shell cannot read this host's files (IOS-11.33).
    private let fileStaging: HostFileStaging?
    /// A device without this permission can't fetch what `graftty open` addresses to it.
    private let canListOffers: @Sendable () -> Bool
    private var imageUpload = ImagePasteUpload()
    private var reservation: HostUploadBudget.Reservation?
    private var uploadDeadline: Task<Void, Never>?
    private var imageUploadEpoch: UInt64?
    /// The current upload's file name; nil for an image upload.
    private var imageUploadFileName: String?
    private var pendingImageCommit: HostUploadBudget.Reservation?

    public init(
        sessionName: String,
        clientID: DisplayClientID,
        defaultKind: DisplayClientKind,
        ownerIdentity: String? = nil,
        ownershipStore: SessionDisplayOwnershipStore,
        broadcaster: DisplayOwnershipBroadcaster,
        sendText: @escaping @Sendable (String) -> Void,
        resize: @escaping @Sendable (PtyProcess.WindowSize) -> Void,
        write: @escaping @Sendable (Data) -> Void,
        followDisplayGrid: @escaping @Sendable (DisplayOwnershipSnapshot) -> Void = { _ in },
        supportsImagePaste: Bool = true,
        pasteImage: (@MainActor @Sendable (Data) -> Bool)? = nil,
        fileStaging: HostFileStaging? = nil,
        canListOffers: @escaping @Sendable () -> Bool = { true },
        dispatchImageCommit: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }
    ) {
        self.sessionName = sessionName
        self.clientID = clientID
        self.defaultKind = defaultKind
        self.ownerIdentity = ownerIdentity
        self.ownershipStore = ownershipStore
        self.broadcaster = broadcaster
        self.sendText = sendText
        self.resize = resize
        self.followDisplayGrid = followDisplayGrid
        self.write = write
        self.supportsImagePaste = supportsImagePaste
        self.pasteImage = pasteImage ?? { HostImagePasteboard.write($0) }
        self.fileStaging = fileStaging
        self.canListOffers = canListOffers
        self.dispatchImageCommit = dispatchImageCommit
        self.registration = broadcaster.register(sessionName: sessionName, clientID: clientID) { [weak self] snapshot in
            self?.sendOwnershipSnapshot(snapshot)
        }
    }

    deinit {
        detach()
    }

    public func handleControl(_ envelope: WebControlEnvelope) {
        guard lock.withLock({ !detached }) else { return }
        switch envelope {
        case let .hello(protocolClientID, _, role, visible, cols, rows, opensLinks):
            guard bindOrVerify(protocolClientID: protocolClientID) else { return }
            let kind = defaultKind
            let grid = try! DisplayGrid(cols: cols, rows: rows)
            let opensLinks = opensLinks == true && canListOffers()
            lock.lock()
            attachment = (role, grid, opensLinks)
            lock.unlock()
            Self.trace.notice("coordinator hello \(self.sessionName, privacy: .public) client=\(self.clientID.rawValue, privacy: .public) kind=\(kind.rawValue, privacy: .public) role=\(String(describing: role), privacy: .public) visible=\(visible) grid=\(cols)x\(rows)")
            let snapshot = ownershipStore.attachClient(
                sessionName: sessionName,
                clientID: clientID,
                kind: kind,
                role: role,
                visible: visible,
                grid: grid,
                identity: ownerIdentity,
                opensLinks: opensLinks
            )
            noteAcceptedOwnerGridIfCurrentOwner(snapshot: snapshot)
            broadcaster.broadcast(snapshot)
            // SSH suppresses control frames until hello. A source may have
            // reported its initial grid before that carrier was enabled.
            if let sourceGrid = lock.withLock({ latestSourceGrid }) {
                sendText(WebControlEnvelope.grid(cols: sourceGrid.cols, rows: sourceGrid.rows).encoded())
            }
            if supportsImagePaste { sendText(WebControlEnvelope.imagePaste(.available).encoded()) }
            if fileStaging != nil { sendText(WebControlEnvelope.imagePaste(.fileAvailable).encoded()) }

        case let .takeControl(protocolClientID, _, cols, rows):
            guard bindOrVerify(protocolClientID: protocolClientID) else { return }
            let kind = defaultKind
            ensureAttached(kind: kind, grid: try! DisplayGrid(cols: cols, rows: rows))
            let grid = try! DisplayGrid(cols: cols, rows: rows)
            let result = ownershipStore.claimOwner(
                sessionName: sessionName,
                clientID: clientID,
                kind: kind,
                grid: grid,
                fallbackGrid: grid
            )
            Self.trace.notice("coordinator takeControl \(self.sessionName, privacy: .public) client=\(self.clientID.rawValue, privacy: .public) grid=\(cols)x\(rows) accepted=\(result.accepted) epoch=\(result.snapshot.epoch)")
            if result.accepted {
                acceptOwnerGrid(grid)
                resize(PtyProcess.WindowSize(cols: cols, rows: rows))
            }
            broadcaster.broadcast(result.snapshot)

        case let .ownerResize(protocolClientID, epoch, cols, rows, xpixel, ypixel):
            guard bindOrVerify(protocolClientID: protocolClientID) else { return }
            let grid = try! DisplayGrid(cols: cols, rows: rows)
            let result = ownershipStore.ownerResize(
                sessionName: sessionName,
                clientID: clientID,
                epoch: epoch,
                grid: grid
            )
            Self.trace.notice("coordinator ownerResize \(self.sessionName, privacy: .public) client=\(self.clientID.rawValue, privacy: .public) grid=\(cols)x\(rows) pixels=\(xpixel)x\(ypixel) epoch=\(epoch) accepted=\(result.accepted)")
            if result.accepted {
                acceptOwnerGrid(grid)
                // A half-specified pixel size is unspecified (TERM-12.29).
                let pixelsKnown = xpixel > 0 && ypixel > 0
                resize(PtyProcess.WindowSize(
                    cols: cols, rows: rows,
                    xpixel: pixelsKnown ? xpixel : 0, ypixel: pixelsKnown ? ypixel : 0
                ))
            }
            broadcaster.broadcast(result.snapshot)

        case let .resize(cols, rows):
            handleLegacyResize(cols: cols, rows: rows)

        case .imagePaste(let message):
            handleImagePaste(message)

        case .visibility(let mode):
            guard let attachment = lock.withLock({ self.attachment }) else { return }
            let snapshot = ownershipStore.attachClient(
                sessionName: sessionName, clientID: clientID, kind: defaultKind,
                role: attachment.role, visible: mode == .visible, grid: attachment.grid, identity: ownerIdentity,
                opensLinks: attachment.opensLinks
            )
            noteAcceptedOwnerGridIfCurrentOwner(snapshot: snapshot)
            broadcaster.broadcast(snapshot)

        case .grid, .ownership, .pause, .resume, .streamSync, .resumeAck:
            break
        }
    }

    private func handleImagePaste(_ message: ImagePasteMessage) {
        let id: UUID
        switch message {
        case .begin(let value, _, _), .chunk(let value, _, _), .commit(let value), .cancel(let value):
            id = value
        case .available, .fileAvailable, .result:
            return
        }
        do {
            let completed: (data: Data, fileName: String?, reservation: HostUploadBudget.Reservation)? = try lock.withLock {
                let snapshot = ownershipStore.snapshot(sessionName: sessionName)
                guard !detached, attached,
                      ownershipStore.isAttachedOwner(sessionName: sessionName, clientID: clientID) else {
                    throw ImagePasteUpload.UploadError.invalidUpload
                }
                if case .cancel = message {
                    cancelUpload(id)
                    if pendingImageCommit?.id == id { pendingImageCommit = nil }
                    return nil
                }
                guard pendingImageCommit == nil else { throw ImagePasteUpload.UploadError.invalidUpload }
                switch message {
                case .begin(_, let byteCount, let fileName):
                    guard fileName == nil ? supportsImagePaste : fileStaging != nil else {
                        throw ImagePasteUpload.UploadError.invalidUpload
                    }
                    guard (fileName?.utf8.count ?? 0) <= 4096 else { throw ImagePasteUpload.UploadError.invalidUpload }
                    discardUpload()
                    reservation = try HostUploadBudget.shared.reserve(byteCount, id: id)
                    try imageUpload.begin(id: id, byteCount: byteCount)
                    imageUploadEpoch = snapshot.epoch
                    imageUploadFileName = fileName
                    uploadDeadline = Task { [weak self, weak reservation] in
                        do { try await Task.sleep(for: .seconds(60)) } catch { return }
                        guard let self, let reservation else { return }
                        self.lock.withLock {
                            if self.reservation === reservation { self.discardUpload() }
                        }
                    }
                case .chunk(_, let offset, let data):
                    guard imageUploadEpoch == snapshot.epoch else { throw ImagePasteUpload.UploadError.invalidUpload }
                    try imageUpload.append(id: id, offset: offset, data: data)
                case .commit:
                    guard imageUploadEpoch == snapshot.epoch else { throw ImagePasteUpload.UploadError.invalidUpload }
                    guard let reservation, reservation.id == id else { throw ImagePasteUpload.UploadError.invalidUpload }
                    let data = try imageUpload.finish(id: id)
                    let name = imageUploadFileName
                    discardUpload()
                    pendingImageCommit = reservation
                    return (data, name, reservation)
                default:
                    break
                }
                return nil
            }
            guard let completed else { return }
            if let fileName = completed.fileName, let fileStaging {
                stageFile(completed.data, named: fileName, id: id, in: fileStaging, reservation: completed.reservation)
                return
            }
            let image = completed.data
            Task { @MainActor [weak self, reservation = completed.reservation] in
                defer { withExtendedLifetime(reservation) {} }
                guard let self else { return }
                let error: String? = self.lock.withLock {
                    let snapshot = self.ownershipStore.snapshot(sessionName: self.sessionName)
                    guard !self.detached, self.pendingImageCommit === reservation,
                          self.ownershipStore.isAttachedOwner(sessionName: self.sessionName, clientID: self.clientID),
                          snapshot.epoch == self.imageUploadEpoch else {
                        if self.pendingImageCommit === reservation { self.pendingImageCommit = nil }
                        return "Pane control changed before the image could be pasted."
                    }
                    guard self.pasteImage(image) else {
                        self.pendingImageCommit = nil
                        return "The host could not put this image on its clipboard."
                    }
                    return nil
                }
                if let error {
                    self.sendText(WebControlEnvelope.imagePaste(.result(id: id, error: error)).encoded())
                } else {
                    self.dispatchImageCommit { [weak self] in
                        _ = self?.enqueuePaste(reservation: reservation, input: Data([0x16]))
                    }
                }
            }
        } catch {
            lock.withLock { cancelUpload(id) }
            sendText(WebControlEnvelope.imagePaste(.result(
                id: id, error: "Upload rejected. Check pane control and try pasting again."
            )).encoded())
        }
    }

    private func cancelUpload(_ id: UUID) {
        if reservation?.id == id { discardUpload() }
    }

    private func discardUpload() {
        imageUpload = .init()
        reservation = nil
        uploadDeadline?.cancel()
        uploadDeadline = nil
        imageUploadFileName = nil
    }

    /// Writes an uploaded file where the pane's shell can read it, then
    /// types its quoted path as a paste, followed by a space so a further
    /// file's path or the user's words stay separate (IOS-11.30). The
    /// host cannot see whether the program enabled bracketed paste; the
    /// phone's own clipboard paste wraps unconditionally (IOS-11.9) and
    /// this matches it.
    private func stageFile(_ data: Data, named name: String, id: UUID, in staging: HostFileStaging,
                           reservation: HostUploadBudget.Reservation) {
        Task.detached(priority: .userInitiated) { [weak self] in
            defer { withExtendedLifetime(reservation) {} }
            let staged: HostFileStaging.PendingFile
            do {
                staged = try staging.stageForPaste(data, named: name, id: id)
            } catch {
                guard let self else { return }
                self.lock.withLock { if self.pendingImageCommit === reservation { self.pendingImageCommit = nil } }
                self.sendText(WebControlEnvelope.imagePaste(.result(
                    id: id, error: "The host could not save this file."
                )).encoded())
                return
            }
            let input = Data("\u{1B}[200~\(FileDropFormatter.format(paths: [staged.url.path])) \u{1B}[201~".utf8)
            // A path that is never typed leaves nothing to refer to its file.
            let folder = staged.url.deletingLastPathComponent()
            guard let self else {
                try? FileManager.default.removeItem(at: folder)
                return
            }
            self.dispatchImageCommit { [weak self] in
                defer { withExtendedLifetime(staged) {} }
                if self?.enqueuePaste(reservation: reservation, input: input) != true {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
    }

    /// Types `input` for the upload `id` if this client still owns the pane
    /// at the upload's epoch, and reports whether it did.
    private func enqueuePaste(reservation: HostUploadBudget.Reservation, input: Data) -> Bool {
        let id = reservation.id
        let error: String? = lock.withLock {
            defer { if pendingImageCommit === reservation { pendingImageCommit = nil } }
            let snapshot = ownershipStore.snapshot(sessionName: sessionName)
            guard !detached, pendingImageCommit === reservation,
                  ownershipStore.isAttachedOwner(sessionName: sessionName, clientID: clientID),
                  snapshot.epoch == imageUploadEpoch else {
                return "Pane control changed before the paste could finish."
            }
            return nil
        }
        // A writer may close its channel synchronously on queue overflow,
        // which re-enters detach(). Do not hold our lock across that call.
        if error == nil { write(input) }
        // Success confirms submission to the transport's input writer.
        // The terminal protocol cannot acknowledge the CLI's clipboard read.
        sendText(WebControlEnvelope.imagePaste(.result(id: id, error: error)).encoded())
        return error == nil
    }

    public func handleBinary(_ data: Data) {
        if isCurrentOwner() {
            write(data)
            return
        }

        let snapshot = ownershipStore.snapshot(sessionName: sessionName)
        broadcaster.broadcast(snapshot)
    }

    public func handlePTYSize(cols: UInt16, rows: UInt16) {
        guard let grid = try? DisplayGrid(cols: cols, rows: rows) else { return }
        lock.withLock { latestSourceGrid = grid }
        sendText(WebControlEnvelope.grid(cols: cols, rows: rows).encoded())
        let snapshot = ownershipStore.snapshot(sessionName: sessionName, fallbackGrid: grid)
        let currentOwner = snapshot.ownerClientID == clientID
        Self.trace.notice("coordinator ptySize \(self.sessionName, privacy: .public) client=\(self.clientID.rawValue, privacy: .public) grid=\(cols)x\(rows) currentOwner=\(currentOwner)")
        if currentOwner, currentLastAcceptedOwnerGrid() == grid {
            broadcaster.broadcast(snapshot)
        } else {
            sendOwnershipSnapshot(snapshot)
        }
    }

    public func detach() {
        lock.lock()
        if detached {
            lock.unlock()
            return
        }
        detached = true
        discardUpload()
        imageUploadEpoch = nil
        pendingImageCommit = nil
        let wasAttached = attached
        let fallbackGrid = lastAcceptedOwnerGrid
        let registration = self.registration
        self.registration = nil
        lock.unlock()

        registration?.cancel()
        guard wasAttached else { return }
        let snapshot = ownershipStore.detachClient(
            sessionName: sessionName,
            clientID: clientID,
            fallbackGrid: fallbackGrid ?? .daemonFallback
        )
        broadcaster.broadcast(snapshot)
    }

    private func handleLegacyResize(cols: UInt16, rows: UInt16) {
        let grid = try! DisplayGrid(cols: cols, rows: rows)
        // A resize alone is not an interactive attachment or a takeover.
        let snapshot = ownershipStore.snapshot(sessionName: sessionName, fallbackGrid: grid)
        if snapshot.ownerClientID == clientID {
            let result = ownershipStore.ownerResize(
                sessionName: sessionName,
                clientID: clientID,
                epoch: snapshot.epoch,
                grid: grid
            )
            if result.accepted {
                acceptOwnerGrid(grid)
                resize(PtyProcess.WindowSize(cols: cols, rows: rows))
            }
            broadcaster.broadcast(result.snapshot)
            return
        }

        broadcaster.broadcast(snapshot)
    }

    private func ensureAttached(kind: DisplayClientKind, grid: DisplayGrid) {
        lock.lock()
        if attached {
            lock.unlock()
            return
        }
        // Without a hello, nothing says that this client opens links.
        attachment = (.interactive, grid, false)
        lock.unlock()
        let snapshot = ownershipStore.attachClient(
            sessionName: sessionName,
            clientID: clientID,
            kind: kind,
            role: .interactive,
            visible: true,
            grid: grid,
            identity: ownerIdentity
        )
        noteAcceptedOwnerGridIfCurrentOwner(snapshot: snapshot)
        broadcaster.broadcast(snapshot)
    }

    private func bindOrVerify(protocolClientID: DisplayClientID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if protocolClientID == clientID { return true }
        if let boundProtocolClientID {
            return boundProtocolClientID == protocolClientID
        }
        boundProtocolClientID = protocolClientID
        return true
    }

    private func isCurrentOwner() -> Bool {
        lock.withLock { attached && !detached }
            && ownershipStore.isAttachedOwner(sessionName: sessionName, clientID: clientID)
    }

    private func acceptOwnerGrid(_ grid: DisplayGrid) {
        lock.lock()
        lastAcceptedOwnerGrid = grid
        lock.unlock()
    }

    private func currentLastAcceptedOwnerGrid() -> DisplayGrid? {
        lock.lock()
        defer { lock.unlock() }
        return lastAcceptedOwnerGrid
    }

    private func noteAcceptedOwnerGridIfCurrentOwner(snapshot: DisplayOwnershipSnapshot) {
        guard snapshot.ownerClientID == clientID else { return }
        acceptOwnerGrid(snapshot.grid)
    }

    private func sendOwnershipSnapshot(_ snapshot: DisplayOwnershipSnapshot) {
        lock.withLock {
            if let epoch = imageUploadEpoch,
               snapshot.epoch > epoch || (snapshot.epoch == epoch && snapshot.ownerClientID != clientID) {
                discardUpload()
                imageUploadEpoch = nil
            }
        }
        let shouldFollow = lock.withLock { attached && !detached }
            && !snapshot.isOwnerless && snapshot.ownerClientID != clientID
        let follows = shouldFollow && ownershipStore.snapshot(sessionName: sessionName).grid == snapshot.grid
        Self.trace.notice("coordinator ownershipSnapshot \(self.sessionName, privacy: .public) client=\(self.clientID.rawValue, privacy: .public) owner=\(snapshot.ownerClientID?.rawValue ?? "none", privacy: .public) grid=\(snapshot.grid.cols)x\(snapshot.grid.rows) epoch=\(snapshot.epoch) follow=\(follows)")
        if follows {
            followDisplayGrid(snapshot)
        }
        sendText(WebControlEnvelope.ownership(localizedSnapshot(snapshot)).encoded())
    }

    private func localizedSnapshot(_ snapshot: DisplayOwnershipSnapshot) -> DisplayOwnershipSnapshot {
        guard let ownerClientID = snapshot.ownerClientID else { return snapshot }
        let protocolClientID = currentProtocolClientID()
        let localizedOwnerID: DisplayClientID
        if ownerClientID == clientID {
            localizedOwnerID = protocolClientID ?? ownerClientID
        } else if ownerClientID == protocolClientID {
            localizedOwnerID = DisplayClientID("remote-owner:\(ownerClientID.rawValue)")
        } else {
            localizedOwnerID = ownerClientID
        }

        return try! DisplayOwnershipSnapshot(
            sessionName: snapshot.sessionName,
            ownerClientID: localizedOwnerID,
            ownerKind: snapshot.ownerKind,
            grid: snapshot.grid,
            epoch: snapshot.epoch,
            revision: snapshot.revision,
            ownerIdentity: snapshot.ownerIdentity,
            ownerOpensLinks: snapshot.ownerOpensLinks
        )
    }

    private func currentProtocolClientID() -> DisplayClientID? {
        lock.lock()
        defer { lock.unlock() }
        return boundProtocolClientID
    }
}
