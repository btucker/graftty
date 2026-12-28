import Foundation

/// Attention transition observed on a live Antigravity conversation stream.
public enum AntigravityAttentionTransition: Equatable, Sendable {
    /// `action` is what a permission prompt asks for, when the provider names it.
    case needsAttention(AgentHookAttentionReason, action: String? = nil)
    case cleared(isRunning: Bool)
}

/// One pane-scoped attention change detected from Antigravity's local agent server.
public struct AntigravityAttentionEvent: Equatable, Sendable {
    public let worktreePath: String
    public let paneSessionName: String
    public let conversationID: String
    public let callerAgentID: String?
    public let transition: AntigravityAttentionTransition

    public init(
        worktreePath: String,
        paneSessionName: String,
        conversationID: String,
        callerAgentID: String?,
        transition: AntigravityAttentionTransition
    ) {
        self.worktreePath = worktreePath
        self.paneSessionName = paneSessionName
        self.conversationID = conversationID
        self.callerAgentID = callerAgentID
        self.transition = transition
    }
}

/// Tracks waiting interaction steps on one Antigravity `StreamAgentStateUpdates`
/// feed and emits only transitions into or out of Needs Attention.
struct AntigravityAttentionState: Sendable {
    private var trajectoryID: String?
    private var runStatus: String?
    private var waitingSteps: [Int: (reason: AgentHookAttentionReason, action: String?)] = [:]
    private var announcedSteps: Set<Int> = []
    /// The waiting step that the attention names.
    private var namedStep: Int?
    private(set) var isRaisingAttention: Bool

    init(wasRaisingAttention: Bool = false) {
        self.isRaisingAttention = wasRaisingAttention
    }

    mutating func apply(_ message: Data) -> AntigravityAttentionTransition? {
        let update = AntigravityChatDecoder.streamUpdate(message)
        if let id = update.trajectoryID, id != trajectoryID {
            if trajectoryID != nil {
                waitingSteps.removeAll()
                announcedSteps.removeAll()
            }
            trajectoryID = id
        }
        if let status = update.runStatus {
            runStatus = status
        }
        for (index, step) in update.steps {
            if let reason = AntigravityChatDecoder.waitingAttentionReason(step: step) {
                waitingSteps[index] = (reason, AntigravityChatDecoder.permissionAction(step: step))
            } else {
                waitingSteps.removeValue(forKey: index)
                announcedSteps.remove(index)
            }
        }
        if let status = runStatus, !AntigravityChatDecoder.isRunning(status) {
            waitingSteps.removeAll()
            announcedSteps.removeAll()
        }
        if !waitingSteps.isEmpty {
            var candidates = Set(waitingSteps.keys).subtracting(announcedSteps)
            if candidates.isEmpty {
                // Once the named prompt is answered, name one that still waits.
                guard namedStep.map({ waitingSteps[$0] == nil }) == true else { return nil }
                candidates = Set(waitingSteps.keys)
            }
            announcedSteps.formUnion(candidates)
            isRaisingAttention = true
            let ordered = candidates.sorted()
            namedStep = ordered.first { waitingSteps[$0]?.reason == .permission } ?? ordered.first
            guard let shown = namedStep.flatMap({ waitingSteps[$0] }) else { return nil }
            return .needsAttention(shown.reason, action: shown.action)
        }
        if isRaisingAttention {
            isRaisingAttention = false
            return .cleared(isRunning: AntigravityChatDecoder.isRunning(runStatus))
        }
        return nil
    }
}

/// Watches bound top-level Antigravity agent servers via `StreamAgentStateUpdates`
/// so permission prompts (which `agy` does not emit as lifecycle hooks) raise
/// and clear Needs Attention immediately across Mac and mobile.
public actor AntigravityAttentionMonitor {
    public struct Endpoint: Hashable, Sendable {
        public let worktreePath: String
        public let paneSessionName: String
        public let conversationID: String
        public let callerAgentID: String?
        public let port: Int
        public let tokenPath: String
        public let pid: Int32
        public let processStart: Int64

        public init(
            worktreePath: String,
            paneSessionName: String,
            conversationID: String,
            callerAgentID: String?,
            port: Int,
            tokenPath: String,
            pid: Int32,
            processStart: Int64
        ) {
            self.worktreePath = worktreePath
            self.paneSessionName = paneSessionName
            self.conversationID = conversationID
            self.callerAgentID = callerAgentID
            self.port = port
            self.tokenPath = tokenPath
            self.pid = pid
            self.processStart = processStart
        }
    }

    private struct ActiveWatch {
        let token: UUID
        let task: Task<Void, Never>
        var state = AntigravityAttentionState()
    }

    private let readToken: @Sendable (String) -> String?
    private let ownsLoopbackPort: @Sendable (Int, Int32, Int64?) -> Bool
    private let streamFactory: @Sendable (Endpoint, String) -> AsyncThrowingStream<Data, Error>
    private let now: @Sendable () -> ContinuousClock.Instant
    private let onEvent: @Sendable (AntigravityAttentionEvent) async -> Void

    private var active: [Endpoint: ActiveWatch] = [:]
    private var raisingEndpoints: Set<Endpoint> = []
    private var retries: [Endpoint: (failures: Int, after: ContinuousClock.Instant)] = [:]

    public init(
        readToken: @escaping @Sendable (String) -> String? = { AntigravityServerBinder.readToken(atPath: $0) },
        ownsLoopbackPort: @escaping @Sendable (Int, Int32, Int64?) -> Bool = {
            AntigravityServerBinder.ownsLoopbackPort($0, pid: $1, start: $2)
        },
        streamFactory: (@Sendable (Endpoint, String) -> AsyncThrowingStream<Data, Error>)? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
        onEvent: @escaping @Sendable (AntigravityAttentionEvent) async -> Void
    ) {
        self.readToken = readToken
        self.ownsLoopbackPort = ownsLoopbackPort
        self.streamFactory = streamFactory ?? Self.defaultStreamFactory
        self.now = now
        self.onEvent = onEvent
    }

    /// Synchronizes active state-update streams with the current presence records.
    public func reconcile(records: [TeamPresenceRecord]) async {
        var desired = Set<Endpoint>()
        for record in records {
            guard record.runtime == .antigravity,
                  record.isSubagent != true,
                  let paneSessionName = record.paneSessionName, !paneSessionName.isEmpty,
                  case .antigravity(let port, let conversationID, let tokenPath) = record.transport,
                  !conversationID.isEmpty,
                  let processStart = record.processStartTimeMicroseconds else { continue }
            let callerAgentID = record.agentID
                ?? TeamAgentIdentity(runtime: .antigravity, nativeSessionID: conversationID).rawValue
            desired.insert(Endpoint(
                worktreePath: record.worktree,
                paneSessionName: paneSessionName,
                conversationID: conversationID,
                callerAgentID: callerAgentID,
                port: port,
                tokenPath: tokenPath,
                pid: record.pid,
                processStart: processStart
            ))
        }

        var clearEvents: [AntigravityAttentionEvent] = []
        var disappeared = Set(active.keys).subtracting(desired)
        disappeared.formUnion(raisingEndpoints.subtracting(desired))
        for endpoint in disappeared {
            if let removed = active.removeValue(forKey: endpoint) {
                removed.task.cancel()
            }
            if raisingEndpoints.remove(endpoint) != nil {
                clearEvents.append(AntigravityAttentionEvent(
                    worktreePath: endpoint.worktreePath,
                    paneSessionName: endpoint.paneSessionName,
                    conversationID: endpoint.conversationID,
                    callerAgentID: endpoint.callerAgentID,
                    transition: .cleared(isRunning: false)
                ))
            }
        }
        retries = retries.filter { desired.contains($0.key) }

        let current = now()
        for endpoint in desired where active[endpoint] == nil {
            if let retry = retries[endpoint], retry.after > current { continue }
            startWatch(for: endpoint)
        }

        for event in clearEvents {
            await onEvent(event)
        }
    }

    public func stopAll() {
        for watch in active.values {
            watch.task.cancel()
        }
        active.removeAll()
        raisingEndpoints.removeAll()
        retries.removeAll()
    }

    private func startWatch(for endpoint: Endpoint) {
        let token = UUID()
        let readToken = self.readToken
        let ownsLoopbackPort = self.ownsLoopbackPort
        let streamFactory = self.streamFactory
        let task = Task.detached(priority: .utility) { [weak self] in
            let filename = (endpoint.tokenPath as NSString).lastPathComponent
            guard filename == "\(endpoint.pid).token",
                  let secret = readToken(endpoint.tokenPath),
                  ownsLoopbackPort(endpoint.port, endpoint.pid, endpoint.processStart) else {
                await self?.watchEnded(endpoint: endpoint, token: token, receivedAny: false, cancelled: Task.isCancelled)
                return
            }
            var receivedAny = false
            let stream = streamFactory(endpoint, secret)
            do {
                for try await message in stream {
                    if Task.isCancelled { break }
                    receivedAny = true
                    guard let self else { return }
                    await self.handleMessage(message, endpoint: endpoint, token: token)
                }
            } catch {}
            await self?.watchEnded(endpoint: endpoint, token: token, receivedAny: receivedAny, cancelled: Task.isCancelled)
        }
        active[endpoint] = ActiveWatch(
            token: token,
            task: task,
            state: AntigravityAttentionState(wasRaisingAttention: raisingEndpoints.contains(endpoint))
        )
    }

    private func handleMessage(_ message: Data, endpoint: Endpoint, token: UUID) async {
        guard var watch = active[endpoint], watch.token == token else { return }
        let transition = watch.state.apply(message)
        active[endpoint] = watch
        guard let transition else { return }
        switch transition {
        case .needsAttention:
            raisingEndpoints.insert(endpoint)
        case .cleared:
            raisingEndpoints.remove(endpoint)
        }
        let event = AntigravityAttentionEvent(
            worktreePath: endpoint.worktreePath,
            paneSessionName: endpoint.paneSessionName,
            conversationID: endpoint.conversationID,
            callerAgentID: endpoint.callerAgentID,
            transition: transition
        )
        await onEvent(event)
    }

    private func watchEnded(endpoint: Endpoint, token: UUID, receivedAny: Bool, cancelled: Bool) {
        guard active[endpoint]?.token == token else { return }
        active.removeValue(forKey: endpoint)
        guard !cancelled else { return }
        if receivedAny {
            retries[endpoint] = (0, now().advanced(by: .seconds(2)))
        } else {
            let failures = min(4, (retries[endpoint]?.failures ?? 0) + 1)
            let delay = ExponentialBackoff.scale(base: .seconds(2), streak: failures, cap: .seconds(30))
            retries[endpoint] = (failures, now().advanced(by: delay))
        }
    }

    private static let defaultStreamFactory: @Sendable (Endpoint, String) -> AsyncThrowingStream<Data, Error> = { endpoint, token in
        guard let body = try? JSONSerialization.data(withJSONObject: [
            "conversationId": endpoint.conversationID,
            "subscriberId": "graftty-attention-\(UUID().uuidString)",
            "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI",
        ]) else {
            return AsyncThrowingStream { $0.finish() }
        }
        let rpc = AntigravityHTTPRPC(
            port: endpoint.port,
            token: token,
            pid: endpoint.pid,
            processStart: endpoint.processStart
        )
        return rpc.stream("StreamAgentStateUpdates", body)
    }
}
