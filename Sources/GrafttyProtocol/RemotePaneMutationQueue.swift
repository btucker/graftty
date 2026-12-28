import Foundation

/// Serializes split and close requests for each worktree and reconciles
/// successful mutations with the host's pane snapshots.
@MainActor
public final class RemotePaneMutationQueue<HostID: Hashable> {
    public struct Key: Hashable {
        public let hostID: HostID
        public let worktreePath: String

        public init(hostID: HostID, worktreePath: String) {
            self.hostID = hostID
            self.worktreePath = worktreePath
        }
    }

    public enum Mutation {
        case split(PaneControlRequest.SplitDirection)
        case close
        /// A close the user already confirmed. It applies only to the pane they
        /// confirmed, so it is dropped if that pane is already gone.
        case closeConfirmed

        fileprivate func request(target: String) -> PaneControlRequest {
            switch self {
            case .split(let direction): .split(target: target, direction: direction)
            case .close: .close(target: target, confirmIfRunning: true)
            case .closeConfirmed: .close(target: target)
            }
        }

        fileprivate var canMoveToReplacement: Bool {
            if case .closeConfirmed = self { false } else { true }
        }
    }

    public enum Event {
        /// A split the user asked for made a pane. New Terminal, which follows
        /// no pane, sends none. The host may not have published the pane yet.
        case splitCreated(session: String, target: String, direction: PaneControlRequest.SplitDirection)
        case focusCreatedPane(String)
        case closed(session: String, remaining: [String])
        case focusCloseReplacement(String)
        /// The pane is running something. `message` says what.
        case confirmClose(session: String, message: String)
        case error(String)
        case timedOut
    }

    public typealias Send = @MainActor (PaneControlRequest) async -> PaneControlResponse
    public typealias Receive = @MainActor (Event) -> Void
    /// Picks the pane that takes over from a closed one, out of those that remain.
    public typealias Replacement = @MainActor (_ closed: String, _ remaining: [String]) -> String?

    private struct Intent {
        let sequence: UInt64
        let mutation: Mutation
        var target: String
        let focusGeneration: UInt64
        let followingFocus: Bool
        let replacement: Replacement
        let send: Send
        let receive: Receive
    }

    private struct PendingFocus {
        let intent: Intent
        let session: String
    }

    private struct PendingCloseFocus {
        let removedSession: String
        let receive: Receive
    }

    private final class WorktreeState {
        var pending: [Intent] = []
        var request: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var projectionExpiry: Task<Void, Never>?
        var splitBaseline: Set<String> = []
        var waitingForLegacySnapshot = false
        var snapshot: [String]
        var projectedOrder: [String]
        var added: Set<String> = []
        var removed: Set<String> = []
        var unseenRemovals: Set<String> = []
        var pendingFocus: [PendingFocus] = []
        var pendingCloseFocus: [PendingCloseFocus] = []

        init(sessions: [String]) {
            snapshot = sessions
            projectedOrder = sessions
        }

        deinit {
            request?.cancel()
            deadline?.cancel()
            projectionExpiry?.cancel()
        }
    }

    private var worktrees: [Key: WorktreeState] = [:]
    private var focusGeneration: UInt64 = 0
    private var nextSequence: UInt64 = 0
    private let replyTimeout: Duration?
    private let sleep: @MainActor (Duration) async -> Void

    /// Use nil when the caller's transport already enforces a reply deadline.
    public init(replyTimeout: Duration? = .seconds(30),
                sleep: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.replyTimeout = replyTimeout
        self.sleep = sleep
    }

    public func reset(for hostID: HostID) {
        worktrees = worktrees.filter { $0.key.hostID != hostID }
    }

    public func reset() {
        worktrees.removeAll()
    }

    public func invalidateFocus() {
        focusGeneration &+= 1
        for state in worktrees.values {
            state.pendingFocus.removeAll()
            state.pendingCloseFocus.removeAll()
        }
    }

    public func removedSessions(for key: Key) -> Set<String> {
        worktrees[key]?.removed ?? []
    }

    public func enqueue(
        _ mutation: Mutation, for key: Key, target: String, sessions: [String],
        followingFocus: Bool = true, replacement: @escaping Replacement = { $1.first },
        send: @escaping Send, receive: @escaping Receive
    ) {
        let state = worktrees[key] ?? WorktreeState(sessions: sessions)
        var target = followingFocus ? state.pendingFocus.last?.session ?? target : target
        if state.removed.contains(target) {
            guard mutation.canMoveToReplacement, let successor = replacement(target, state.projectedOrder) else { return }
            target = successor
        }
        worktrees[key] = state
        nextSequence &+= 1
        state.pending.append(Intent(sequence: nextSequence, mutation: mutation, target: target,
                                    focusGeneration: focusGeneration, followingFocus: followingFocus,
                                    replacement: replacement, send: send, receive: receive))
        dispatchNext(to: key.hostID)
    }

    /// Apply an authoritative host snapshot, including an empty list for a
    /// worktree with no running panes. A disconnected host has no snapshot.
    public func reconcile(hostID: HostID, worktrees rows: [WorktreePanes]) {
        for (key, state) in worktrees where key.hostID == hostID {
            guard let row = rows.first(where: { $0.path == key.worktreePath }) else {
                worktrees[key] = nil
                continue
            }
            state.snapshot = row.layout?.leaves.map(\.sessionName) ?? []
            state.unseenRemovals.subtract(state.snapshot)
            state.removed.formIntersection(Set(state.snapshot).union(state.unseenRemovals))
            updateProjection(state)
            if state.waitingForLegacySnapshot, let intent = state.pending.first {
                acceptLegacySnapshot(state: state, intent: intent)
            }
            applyFocus(state)
            applyCloseFocus(state)
            prune(key, state: state)
        }
        dispatchNext(to: hostID)
    }

    // The RPC transport is serial per host. A legacy response releases
    // that transport slot but keeps its own worktree waiting on the feed.
    private func dispatchNext(to hostID: HostID) {
        let candidates = worktrees.filter { $0.key.hostID == hostID }
        guard !candidates.values.contains(where: { $0.request != nil }) else { return }
        let ready = candidates.compactMap { key, state -> (Key, WorktreeState, Intent)? in
            guard state.deadline == nil, let intent = state.pending.first else { return nil }
            return (key, state, intent)
        }
        guard let (key, state, intent) = ready.min(by: { $0.2.sequence < $1.2.sequence }) else { return }
        state.splitBaseline = Set(state.snapshot + state.projectedOrder).union(state.removed)
        if let replyTimeout { setDeadline(for: key, state: state, intent: intent, after: replyTimeout) }
        state.request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let response = await intent.send(intent.mutation.request(target: intent.target))
            self?.complete(response, for: key, sequence: intent.sequence)
        }
    }

    private func setDeadline(for key: Key, state: WorktreeState, intent: Intent, after duration: Duration) {
        state.deadline?.cancel()
        state.deadline = Task { [weak self, sleep] in
            await sleep(duration)
            guard !Task.isCancelled, let self,
                  let current = worktrees[key], current.pending.first?.sequence == intent.sequence else { return }
            finish(current, droppingBatch: true)
            prune(key, state: current)
            intent.receive(.timedOut)
            dispatchNext(to: key.hostID)
        }
    }

    private func complete(_ response: PaneControlResponse, for key: Key, sequence: UInt64) {
        guard let state = worktrees[key], let intent = state.pending.first, intent.sequence == sequence else { return }
        if case .split = intent.mutation, response == .ok {
            state.request = nil
            state.waitingForLegacySnapshot = true
            setDeadline(for: key, state: state, intent: intent, after: .seconds(10))
            acceptLegacySnapshot(state: state, intent: intent)
            applyFocus(state)
            prune(key, state: state)
            dispatchNext(to: key.hostID)
            return
        }

        switch (intent.mutation, response) {
        case (.close, .error(PaneControlResponse.runningProcessCode, let message)):
            finish(state)
            intent.receive(.confirmClose(session: intent.target, message: message))
        case (_, .error(let code, let message)):
            finish(state, droppingBatch: code == "cancelled" || code == "downstream-unavailable")
            if code != "cancelled" && code != "no-matching-split" { intent.receive(.error(message)) }
        case (.split(let direction), .splitCreated(let session)):
            finish(state)
            projectSplit(session, direction: direction, intent: intent, state: state)
        case (.close, _), (.closeConfirmed, _):
            finish(state)
            projectClose(intent: intent, state: state)
        case (.split, .ok):
            return
        }
        applyFocus(state)
        dispatchNext(to: key.hostID)
        prune(key, state: state)
    }

    private func acceptLegacySnapshot(state: WorktreeState, intent: Intent) {
        guard state.removed.isDisjoint(with: state.snapshot), case .split(let direction) = intent.mutation,
              let session = state.snapshot.first(where: { !state.splitBaseline.contains($0) }) else { return }
        finish(state)
        projectSplit(session, direction: direction, intent: intent, state: state)
    }

    private func finish(_ state: WorktreeState, droppingBatch: Bool = false) {
        state.deadline?.cancel()
        state.deadline = nil
        if droppingBatch {
            state.request?.cancel()
            state.pending.removeAll()
            state.pendingFocus.removeAll()
        } else {
            state.pending.removeFirst()
        }
        state.request = nil
        state.waitingForLegacySnapshot = false
    }

    private func projectSplit(
        _ session: String, direction: PaneControlRequest.SplitDirection, intent: Intent, state: WorktreeState
    ) {
        state.projectionExpiry?.cancel()
        state.projectionExpiry = nil
        state.added.insert(session)
        state.projectedOrder = PaneCloseProjection.sessionOrder(
            state.projectedOrder, afterSplitting: intent.target, created: session, direction: direction
        )
        for index in state.pending.indices
        where state.pending[index].followingFocus && state.pending[index].target == intent.target
            && state.pending[index].focusGeneration == intent.focusGeneration {
            state.pending[index].target = session
        }
        if intent.focusGeneration == focusGeneration {
            state.pendingFocus.append(PendingFocus(intent: intent, session: session))
        }
        updateProjection(state)
        if intent.followingFocus { intent.receive(.splitCreated(session: session, target: intent.target, direction: direction)) }
    }

    private func projectClose(intent: Intent, state: WorktreeState) {
        let session = intent.target
        let wasAwaitingSnapshot = state.added.remove(session) != nil
        if wasAwaitingSnapshot || state.snapshot.contains(session) {
            state.removed.insert(session)
        }
        if wasAwaitingSnapshot, !state.snapshot.contains(session) {
            state.unseenRemovals.insert(session)
            state.projectionExpiry?.cancel()
            state.projectionExpiry = nil
        }
        state.pendingFocus.removeAll { $0.session == session }
        state.projectedOrder.removeAll { $0 == session }
        state.pending.removeAll { $0.target == session && !$0.mutation.canMoveToReplacement }
        if let replacement = intent.replacement(session, state.projectedOrder) {
            for index in state.pending.indices where state.pending[index].target == session {
                state.pending[index].target = replacement
            }
        } else {
            state.pending.removeAll { $0.target == session }
        }
        if state.removed.contains(session) {
            state.pendingCloseFocus.append(PendingCloseFocus(removedSession: session, receive: intent.receive))
        }
        intent.receive(.closed(session: session, remaining: state.projectedOrder))
    }

    private func updateProjection(_ state: WorktreeState) {
        let observed = Set(state.snapshot)
        state.added.subtract(observed)
        if state.added.isEmpty && state.removed.isEmpty {
            state.projectedOrder = state.snapshot
        } else {
            let known = Set(state.projectedOrder)
            state.projectedOrder.removeAll { !observed.contains($0) && !state.added.contains($0) }
            state.projectedOrder += state.snapshot.filter { !known.contains($0) && !state.removed.contains($0) }
        }
    }

    private func applyFocus(_ state: WorktreeState) {
        guard let index = state.pendingFocus.lastIndex(where: {
            state.snapshot.contains($0.session) && !state.removed.contains($0.session)
        }) else { return }
        let focus = state.pendingFocus[index]
        state.pendingFocus.removeFirst(index + 1)
        focus.intent.receive(.focusCreatedPane(focus.session))
    }

    private func applyCloseFocus(_ state: WorktreeState) {
        let replacement = state.projectedOrder.first(where: state.snapshot.contains)
        guard replacement != nil || state.added.isEmpty else { return }
        let resolved = state.pendingCloseFocus.filter { !state.removed.contains($0.removedSession) }
        state.pendingCloseFocus.removeAll { !state.removed.contains($0.removedSession) }
        if let replacement {
            for close in resolved { close.receive(.focusCloseReplacement(replacement)) }
        }
    }

    private func prune(_ key: Key, state: WorktreeState) {
        guard worktrees[key] === state else { return }
        if state.pending.isEmpty && state.added.isEmpty && state.removed.isEmpty && state.pendingFocus.isEmpty
            && state.pendingCloseFocus.isEmpty {
            worktrees[key] = nil
        } else if (!state.added.isEmpty || !state.unseenRemovals.isEmpty) && state.projectionExpiry == nil {
            // The host may create and remove a pane between snapshots. Keep
            // its projection through stale frames, then expire it if no
            // confirming frame ever arrives.
            state.projectionExpiry = Task { [weak self, weak state, sleep] in
                await sleep(.seconds(30))
                guard !Task.isCancelled, let self, let state, worktrees[key] === state else { return }
                state.projectionExpiry = nil
                state.pendingFocus.removeAll { state.added.contains($0.session) }
                state.added.removeAll()
                state.removed.subtract(state.unseenRemovals)
                state.unseenRemovals.removeAll()
                updateProjection(state)
                applyCloseFocus(state)
                prune(key, state: state)
            }
        }
    }
}
