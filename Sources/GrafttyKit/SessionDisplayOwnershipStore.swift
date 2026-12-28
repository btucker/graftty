import Foundation
import GrafttyProtocol
#if canImport(os)
import os
#endif

public struct SessionDisplayOwnershipResizeResult: Sendable, Equatable {
    public let accepted: Bool
    public let snapshot: DisplayOwnershipSnapshot

    public init(accepted: Bool, snapshot: DisplayOwnershipSnapshot) {
        self.accepted = accepted
        self.snapshot = snapshot
    }
}

public struct SessionDisplayOwnershipClaimResult: Sendable, Equatable {
    public let accepted: Bool
    public let snapshot: DisplayOwnershipSnapshot

    public init(accepted: Bool, snapshot: DisplayOwnershipSnapshot) {
        self.accepted = accepted
        self.snapshot = snapshot
    }
}

public final class SessionDisplayOwnershipStore: @unchecked Sendable {
    private enum Device: Equatable {
        case localMac
        case authenticated(String)
        case connection(DisplayClientID)
    }

    private enum Scope: Hashable {
        case worktree(String)
        case session(String)
    }

    private struct ExplicitClaim: Equatable {
        let device: Device
        let id = UUID()
    }

    private struct AttachedClient {
        var kind: DisplayClientKind
        var role: DisplayClientRole
        var visible: Bool
        var identity: String?
        /// The client said that its app opens links addressed to its device.
        var opensLinks: Bool
        let firstAttachedRevision: UInt64

        // Only the host can supply a stable identity. Never trust the hello ID
        // to identify a returning device on an anonymous connection.
        func device(_ id: DisplayClientID) -> Device {
            if let identity { return .authenticated(identity) }
            return kind == .mac ? .localMac : .connection(id)
        }

        /// A client may own the display only while it is visible, interactive
        /// (non-preview by both role and kind), and still presenting as the
        /// kind the caller is claiming as. This is the single source of truth
        /// for owner eligibility — every claim/restore path routes through it
        /// so the rule can't drift between them.
        func isOwnerEligible(claimingAs kind: DisplayClientKind) -> Bool {
            self.kind == kind
                && self.kind != .preview
                && role != .preview
                && visible
        }
    }

    private struct Record {
        var rollback: (claim: ExplicitClaim, previous: ExplicitClaim?)?
        var ownerClientID: DisplayClientID?
        var ownerKind: DisplayClientKind?
        var ownerIdentity: String?
        var grid: DisplayGrid?
        var epoch: UInt64 = 0
        /// Monotonic mutation counter. Advances on every observable mutation,
        /// including same-epoch grid changes, so followers can reject a
        /// reordered/superseded delivery that `epoch` alone cannot distinguish.
        /// Accepted owner-resize no-ops validate authority without advancing it.
        var revision: UInt64 = 0
        var attachedClients: [DisplayClientID: AttachedClient] = [:]

        func isAttachedOwner(_ clientID: DisplayClientID) -> Bool {
            guard ownerClientID == clientID, let ownerKind,
                  let client = attachedClients[clientID] else { return false }
            return client.isOwnerEligible(claimingAs: ownerKind)
        }

        var hasActiveOwner: Bool {
            ownerClientID.map { isAttachedOwner($0) } ?? false
        }
    }

    /// Diagnostic trail of every ownership transition (claims, owner
    /// resizes, detaches, releases, restores). Stream it with
    /// `log stream --predicate 'subsystem == "com.graftty.app" AND category == "ownership-trace"'`.
    private static let trace = Logger(subsystem: "com.graftty.app", category: "ownership-trace")

    private static func trace(
        _ event: StaticString,
        _ sessionName: String,
        _ record: Record,
        client: DisplayClientID? = nil,
        accepted: Bool? = nil
    ) {
        let owner = record.ownerClientID.map { "\(record.ownerKind?.rawValue ?? "?"):\($0.rawValue)" } ?? "none"
        let grid = record.grid.map { "\($0.cols)x\($0.rows)" } ?? "nil"
        let outcome = accepted.map { $0 ? " accepted" : " REJECTED" } ?? ""
        trace.notice("\(event, privacy: .public) \(sessionName, privacy: .public)\(outcome, privacy: .public) client=\(client?.rawValue ?? "-", privacy: .public) owner=\(owner, privacy: .public) grid=\(grid, privacy: .public) epoch=\(record.epoch) rev=\(record.revision) clients=\(record.attachedClients.count)")
    }

    /// Cancels an observer registration. Cancels automatically on
    /// deinit, so a holder that drops its token (e.g. a `WebServer` being
    /// torn down) is unsubscribed without an explicit call.
    public final class ObserverToken: @unchecked Sendable {
        private let onCancel: () -> Void
        private let lock = NSLock()
        private var cancelled = false

        init(onCancel: @escaping () -> Void) {
            self.onCancel = onCancel
        }

        public func cancel() {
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

    private let lock = NSLock()
    private var records: [String: Record] = [:]
    private var worktreePaths: [String: String] = [:]
    private var explicitClaims: [Scope: ExplicitClaim] = [:]
    private var observers: [UUID: @Sendable (DisplayOwnershipSnapshot) -> Void] = [:]

    public init() {}

    /// Pane grids and transport authority stay session-local. Only the choice
    /// made by an explicit takeover applies across the worktree.
    public func register(sessionName: String, worktreePath: String) {
        lock.withLock { worktreePaths[sessionName] = worktreePath }
    }

    public func removeWorktree(atPath path: String) {
        lock.withLock {
            explicitClaims[.worktree(path)] = nil
            worktreePaths = worktreePaths.filter { $0.value != path }
        }
    }

    public func requiresLocalTakeover(sessionName: String) -> Bool {
        lock.withLock {
            guard let choice = explicitClaims[scope(for: sessionName)] else { return false }
            return choice.device != .localMac
        }
    }

    private func scope(for sessionName: String) -> Scope {
        worktreePaths[sessionName].map(Scope.worktree) ?? .session(sessionName)
    }

    private func permitsAutomaticControl(_ client: AttachedClient, id: DisplayClientID, sessionName: String) -> Bool {
        guard let claim = explicitClaims[scope(for: sessionName)] else { return true }
        return claim.device == client.device(id)
    }

    /// Observe every owner-changing mutation. The store is the single source
    /// of truth shared across the Mac host, web, and iOS transports, but only
    /// the web bridge historically broadcast its own mutations — Mac-side
    /// claims/releases mutated the store silently, so web/iOS followers never
    /// learned the Mac took or dropped ownership. Subscribing the web
    /// broadcaster here closes that gap: any mutation, whoever made it, is
    /// pushed to connected clients. The returned token unsubscribes on
    /// `cancel()` / deinit.
    public func addObserver(
        _ observer: @escaping @Sendable (DisplayOwnershipSnapshot) -> Void
    ) -> ObserverToken {
        let id = UUID()
        lock.lock()
        observers[id] = observer
        lock.unlock()
        return ObserverToken { [weak self] in
            self?.removeObserver(id)
        }
    }

    private func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Fan a post-mutation snapshot out to observers. MUST be called after the
    /// records lock is released (observers may re-enter store reads); the
    /// mutation methods do this via a `defer` that runs after the unlock
    /// `defer`. Copies the observer list under the lock, then calls outside it.
    private func notifyObservers(_ snapshot: DisplayOwnershipSnapshot) {
        lock.lock()
        let current = Array(observers.values)
        lock.unlock()
        for observe in current {
            observe(snapshot)
        }
    }

    public func attachClient(
        sessionName: String,
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        grid: DisplayGrid,
        identity: String? = nil,
        opensLinks: Bool = false
    ) -> DisplayOwnershipSnapshot {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        let previousAttachment = record.attachedClients[clientID]
        let attached = AttachedClient(kind: kind, role: role, visible: visible, identity: identity,
                                      opensLinks: opensLinks && role == .interactive,
                                      firstAttachedRevision: previousAttachment?.firstAttachedRevision ?? record.revision + 1)
        record.attachedClients[clientID] = attached
        // A repeated hello on a superseded channel is not a new open. Local
        // mirrors on the same Mac also share a single active display.
        let opening = attached.isOwnerEligible(claimingAs: kind)
            && previousAttachment?.isOwnerEligible(claimingAs: kind) != true
        let localMirror = attached.device(clientID) == .localMac && record.hasActiveOwner
            && record.ownerKind == .mac && record.ownerIdentity == nil
        let allowed = permitsAutomaticControl(attached, id: clientID, sessionName: sessionName)
        let previousEpoch = record.epoch
        if opening && allowed && !localMirror && record.ownerClientID != clientID {
            // Keep the authoritative grid until the new owner confirms its viewport.
            record.ownerClientID = clientID
            record.ownerKind = kind
            record.ownerIdentity = identity
            record.grid = record.grid ?? grid
            record.epoch += 1
        } else if opening && !allowed && record.ownerClientID == clientID {
            // A sibling pane established a different controller while hidden.
            record.ownerClientID = nil
            record.ownerKind = nil
            record.ownerIdentity = nil
            record.epoch += 1
        }
        record.revision += 1

        records[sessionName] = record
        Self.trace("attach", sessionName, record, client: clientID)
        let result = snapshot(for: sessionName, record: record, fallbackGrid: grid)
        // Refresh the Mac affordance on a blocked first open. Epoch zero
        // keeps the hello's fallback dimensions non-authoritative.
        if previousEpoch != record.epoch || (opening && !allowed && record.epoch == 0) {
            changedSnapshot = result
        }
        return result
    }

    public func claimOwner(
        sessionName: String,
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        grid: DisplayGrid,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> SessionDisplayOwnershipClaimResult {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        guard let attachedClient = record.attachedClients[clientID],
              attachedClient.isOwnerEligible(claimingAs: kind) else {
            Self.trace("claim", sessionName, record, client: clientID, accepted: false)
            return SessionDisplayOwnershipClaimResult(
                accepted: false,
                snapshot: snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
            )
        }

        let scope = scope(for: sessionName)
        let claim = ExplicitClaim(device: attachedClient.device(clientID))
        record.rollback = (claim, explicitClaims.updateValue(claim, forKey: scope))
        let ownerChanged = record.ownerClientID != clientID || record.ownerKind != kind
        record.ownerClientID = clientID
        record.ownerKind = kind
        record.ownerIdentity = attachedClient.identity
        record.grid = grid
        if ownerChanged {
            record.epoch += 1
        }
        record.revision += 1

        records[sessionName] = record
        let result = snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
        changedSnapshot = result
        Self.trace("claim", sessionName, record, client: clientID, accepted: true)
        return SessionDisplayOwnershipClaimResult(accepted: true, snapshot: result)
    }

    public func claimOwnerIfOwnerlessOrCurrent(
        sessionName: String,
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        grid: DisplayGrid,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> SessionDisplayOwnershipClaimResult {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        guard let attachedClient = record.attachedClients[clientID],
              attachedClient.isOwnerEligible(claimingAs: kind) else {
            Self.trace("claim", sessionName, record, client: clientID, accepted: false)
            return SessionDisplayOwnershipClaimResult(
                accepted: false,
                snapshot: snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
            )
        }

        let alreadyCurrentOwner = record.ownerClientID == clientID && record.ownerKind == kind
        guard alreadyCurrentOwner || (!record.hasActiveOwner
            && permitsAutomaticControl(attachedClient, id: clientID, sessionName: sessionName)) else {
            Self.trace("claim", sessionName, record, client: clientID, accepted: false)
            return SessionDisplayOwnershipClaimResult(
                accepted: false,
                snapshot: snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
            )
        }

        let ownerChanged = !alreadyCurrentOwner
        record.ownerClientID = clientID
        record.ownerKind = kind
        record.ownerIdentity = attachedClient.identity
        record.grid = grid
        if ownerChanged {
            record.epoch += 1
        }
        record.revision += 1

        records[sessionName] = record
        let result = snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
        changedSnapshot = result
        Self.trace("claim", sessionName, record, client: clientID, accepted: true)
        return SessionDisplayOwnershipClaimResult(accepted: true, snapshot: result)
    }

    public func ownerResize(
        sessionName: String,
        clientID: DisplayClientID,
        epoch: UInt64,
        grid: DisplayGrid
    ) -> SessionDisplayOwnershipResizeResult {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        let accepted = record.isAttachedOwner(clientID) && record.epoch == epoch
        let changed = accepted && record.grid != grid
        if changed {
            record.grid = grid
            record.revision += 1
            records[sessionName] = record
        }

        let result = snapshot(for: sessionName, record: record, fallbackGrid: DisplayGrid.daemonFallback)
        if changed { changedSnapshot = result }
        if !accepted || changed {
            Self.trace("ownerResize", sessionName, record, client: clientID, accepted: accepted)
        }
        return SessionDisplayOwnershipResizeResult(accepted: accepted, snapshot: result)
    }

    /// Retained leadership alone does not authorize a disconnected transport's input.
    public func isAttachedOwner(sessionName: String, clientID: DisplayClientID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return records[sessionName]?.isAttachedOwner(clientID) ?? false
    }

    /// Disconnect preserves both the last grid and any explicit device choice.
    public func detachClient(
        sessionName: String,
        clientID: DisplayClientID,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> DisplayOwnershipSnapshot {
        lock.lock()
        defer { lock.unlock() }
        var record = records[sessionName] ?? Record()
        record.attachedClients.removeValue(forKey: clientID)
        storeOrRemove(record, for: sessionName)
        Self.trace("detach", sessionName, record, client: clientID)
        return snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
    }

    public func releaseOwner(
        sessionName: String,
        clientID: DisplayClientID,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> DisplayOwnershipSnapshot {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        var ownerCleared = false
        if record.ownerClientID == clientID {
            let scope = scope(for: sessionName)
            if let rollback = record.rollback, explicitClaims[scope] == rollback.claim {
                explicitClaims[scope] = nil
            }
            record.rollback = nil
            record.ownerClientID = nil
            record.ownerKind = nil
            record.ownerIdentity = nil
            record.epoch += 1
            record.revision += 1
            ownerCleared = true
        }

        let result = snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
        storeOrRemove(record, for: sessionName)
        if ownerCleared { Self.trace("release", sessionName, record, client: clientID) }
        if ownerCleared { changedSnapshot = result }
        return result
    }

    public func restoreOwnerAfterFailedClaim(
        sessionName: String,
        failedClientID: DisplayClientID,
        failedKind: DisplayClientKind,
        failedEpoch: UInt64,
        previousOwnerClientID: DisplayClientID?,
        previousOwnerKind: DisplayClientKind?,
        previousGrid: DisplayGrid,
        previousOwnerIdentity: String? = nil,
        previousRevision: UInt64? = nil,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> DisplayOwnershipSnapshot {
        var changedSnapshot: DisplayOwnershipSnapshot?
        defer { changedSnapshot.map(notifyObservers) }
        lock.lock()
        defer { lock.unlock() }

        var record = records[sessionName] ?? Record()
        var restored = false
        if record.ownerClientID == failedClientID,
           record.ownerKind == failedKind,
           record.epoch == failedEpoch {
            // A later takeover in another pane must survive this rollback.
            let scope = scope(for: sessionName)
            if let rollback = record.rollback, explicitClaims[scope] == rollback.claim {
                explicitClaims[scope] = rollback.previous
            }
            record.rollback = nil
            record.ownerClientID = nil
            record.ownerKind = nil
            record.ownerIdentity = nil
            if let previousOwnerClientID, let previousOwnerKind {
                let previousAttachment = record.attachedClients[previousOwnerClientID]
                let identity = previousOwnerIdentity ?? previousAttachment?.identity
                // The former leader may have reconnected while the failed claim
                // temporarily hid its identity. Resume its newest eligible channel.
                let replacement: DisplayClientID?
                if let identity, let previousRevision {
                    replacement = record.attachedClients.filter {
                        $0.value.identity == identity
                            && $0.value.firstAttachedRevision > previousRevision
                            && $0.value.isOwnerEligible(claimingAs: previousOwnerKind)
                    }.max { $0.value.firstAttachedRevision < $1.value.firstAttachedRevision }?.key
                } else {
                    replacement = nil
                }
                let previousIsEligible = previousAttachment.map {
                    $0.isOwnerEligible(claimingAs: previousOwnerKind)
                } ?? true
                if let restoredClientID = replacement ?? (previousIsEligible ? previousOwnerClientID : nil) {
                    record.ownerClientID = restoredClientID
                    record.ownerKind = previousOwnerKind
                    record.ownerIdentity = identity
                }
            }
            record.grid = previousGrid
            record.epoch += 1
            record.revision += 1
            restored = true
            Self.trace("restoreAfterFailedClaim", sessionName, record, client: failedClientID)
        }

        let result = snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
        storeOrRemove(record, for: sessionName)
        if restored { changedSnapshot = result }
        return result
    }

    public func snapshot(
        sessionName: String,
        fallbackGrid: DisplayGrid = .daemonFallback
    ) -> DisplayOwnershipSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let record = records[sessionName] ?? Record()
        return snapshot(for: sessionName, record: record, fallbackGrid: fallbackGrid)
    }

    private func snapshot(
        for sessionName: String,
        record: Record,
        fallbackGrid: DisplayGrid
    ) -> DisplayOwnershipSnapshot {
        try! DisplayOwnershipSnapshot(
            sessionName: sessionName,
            ownerClientID: record.ownerClientID,
            ownerKind: record.ownerKind,
            grid: record.grid ?? fallbackGrid,
            epoch: record.epoch,
            revision: record.revision,
            ownerIdentity: record.ownerIdentity,
            // Read from the attachment, so it ends when the owner changes or disconnects.
            ownerOpensLinks: record.ownerClientID.flatMap { record.attachedClients[$0] }?.opensLinks ?? false
        )
    }

    private func storeOrRemove(_ record: Record, for sessionName: String) {
        if record.ownerClientID == nil, record.grid == nil, record.attachedClients.isEmpty {
            records.removeValue(forKey: sessionName)
        } else {
            records[sessionName] = record
        }
    }
}
