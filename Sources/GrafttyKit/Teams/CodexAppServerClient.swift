#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Dispatch
import Foundation

public struct CodexAppServerDeliveryResult: Sendable, Equatable {
    /// How Codex received the messages. Codex runs its prompt hook for user
    /// input only, so the sender must start the turn itself after tool output.
    public enum Form: Sendable, Equatable { case userInput, toolOutput }

    public let threadID: String
    public let form: Form
    /// The tool output joined a turn that waits for the user's answer or
    /// approval. Codex reads the messages only once the user responds.
    public let turnWaitsForUser: Bool

    public init(threadID: String, form: Form = .userInput, turnWaitsForUser: Bool = false) {
        self.threadID = threadID
        self.form = form
        self.turnWaitsForUser = turnWaitsForUser
    }
}

/// The tool output that carries team messages into a Codex conversation.
enum CodexTeamMessage {
    static let namespace = "graftty"
    static let name = "graftty_team_message"

    /// The messages in a conversation item, or nil for other tool output.
    static func text(in item: [String: Any]) -> String? {
        guard item["namespace"] as? String == namespace, item["name"] as? String == name else { return nil }
        return item["output"] as? String
    }
}

public struct CodexAppServerTarget: Sendable, Equatable {
    public let threadID: String
    public let activeTurnID: String?

    public init(threadID: String, activeTurnID: String?) {
        self.threadID = threadID
        self.activeTurnID = activeTurnID
    }
}

public protocol CodexAppServerClienting: Sendable {
    func turnLiveness(socketPath: String, expectedCWD: String,
                      target: CodexAppServerTarget) async -> AgentLiveness?

    func prompts(socketPath: String) async -> CodexPromptReading

    func sleepActivity(
        socketPath: String,
        expectedCWD: String,
        target: CodexAppServerTarget
    ) async -> ProviderSleepActivity

    func deliver(
        socketPath: String,
        expectedCWD: String,
        message: String
    ) async throws -> CodexAppServerDeliveryResult

    func deliver(
        socketPath: String,
        expectedCWD: String,
        message: String,
        target: CodexAppServerTarget?
    ) async throws -> CodexAppServerDeliveryResult
}

public extension CodexAppServerClienting {
    func turnLiveness(socketPath: String, expectedCWD: String,
                      target: CodexAppServerTarget) async -> AgentLiveness? { nil }

    func prompts(socketPath: String) async -> CodexPromptReading { CodexPromptReading() }

    func sleepActivity(
        socketPath: String,
        expectedCWD: String,
        target: CodexAppServerTarget
    ) async -> ProviderSleepActivity { .unknown }

    func deliver(
        socketPath: String,
        expectedCWD: String,
        message: String,
        target: CodexAppServerTarget?
    ) async throws -> CodexAppServerDeliveryResult {
        try await deliver(
            socketPath: socketPath,
            expectedCWD: expectedCWD,
            message: message
        )
    }
}

struct CodexActivityKey: Hashable, Sendable {
    let socketPath: String
    let expectedCWD: String
    let threadID: String
    let currentTurnOnly: Bool
}

/// Coalesces concurrent in-flight activity queries per `(socketPath, expectedCWD, threadID, currentTurnOnly)`
/// and manages a bounded idle pool of verified, initialized Unix WebSocket sessions.
final class CodexActivityCoordinator: @unchecked Sendable {
    static let shared = CodexActivityCoordinator()

    private let coalescer = ActivityCoalescer()
    private let connectionPool = CodexActivityConnectionPool()

    init() {}

    func coalesce(
        key: CodexActivityKey,
        operation: @escaping @Sendable () async -> ProviderSleepActivity
    ) async -> ProviderSleepActivity {
        await coalescer.run(key: key, operation: operation)
    }

    func checkoutSession(for socketPath: String) -> PooledActivitySession? {
        connectionPool.checkout(for: socketPath)
    }

    func returnSession(_ session: PooledActivitySession, for socketPath: String) {
        connectionPool.store(session, for: socketPath)
    }
}

private actor ActivityCoalescer {
    private struct InFlight {
        let token: UInt64
        let task: Task<ProviderSleepActivity, Never>
    }

    private var inFlight: [CodexActivityKey: InFlight] = [:]
    private var nextToken: UInt64 = 0

    func run(
        key: CodexActivityKey,
        operation: @escaping @Sendable () async -> ProviderSleepActivity
    ) async -> ProviderSleepActivity {
        if let existing = inFlight[key] {
            return await existing.task.value
        }
        nextToken &+= 1
        let token = nextToken
        let task = Task<ProviderSleepActivity, Never> {
            let value = await operation()
            self.finish(key: key, token: token)
            return value
        }
        inFlight[key] = InFlight(token: token, task: task)
        return await task.value
    }

    private func finish(key: CodexActivityKey, token: UInt64) {
        if inFlight[key]?.token == token {
            inFlight.removeValue(forKey: key)
        }
    }
}

final class PooledActivitySession: @unchecked Sendable {
    let connection: CodexAppServerWebSocketConnection
    var nextRequestID: Int
    var lastUsed: ContinuousClock.Instant

    init(connection: CodexAppServerWebSocketConnection, nextRequestID: Int, now: ContinuousClock.Instant) {
        self.connection = connection
        self.nextRequestID = nextRequestID
        self.lastUsed = now
    }
}

private final class CodexActivityConnectionPool: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: PooledActivitySession] = [:]
    private var cleanupScheduled = false
    private let maxEntries = 16
    private let idleTTLSeconds = 10
    private var idleTTL: Duration { .seconds(idleTTLSeconds) }

    deinit {
        let stale: [PooledActivitySession] = lock.withLock {
            let values = Array(sessions.values)
            sessions.removeAll()
            return values
        }
        for session in stale {
            session.connection.disconnect()
        }
    }

    func checkout(for socketPath: String) -> PooledActivitySession? {
        let now = ContinuousClock.now
        let (candidate, expired): (PooledActivitySession?, [PooledActivitySession]) = lock.withLock {
            let expired = removeExpiredLocked(now: now)
            let candidate = sessions.removeValue(forKey: socketPath)
            return (candidate, expired)
        }
        for session in expired {
            session.connection.disconnect()
        }
        return candidate
    }

    func store(_ session: PooledActivitySession, for socketPath: String) {
        let now = ContinuousClock.now
        session.lastUsed = now
        let (evicted, shouldScheduleCleanup): ([PooledActivitySession], Bool) = lock.withLock {
            var evicted = removeExpiredLocked(now: now)
            if let existing = sessions.removeValue(forKey: socketPath) {
                evicted.append(existing)
            }
            while sessions.count >= maxEntries,
                  let oldest = sessions.min(by: { $0.value.lastUsed < $1.value.lastUsed }) {
                if let removed = sessions.removeValue(forKey: oldest.key) {
                    evicted.append(removed)
                }
            }
            sessions[socketPath] = session
            let schedule = !cleanupScheduled
            if schedule { cleanupScheduled = true }
            return (evicted, schedule)
        }
        for old in evicted {
            old.connection.disconnect()
        }
        if shouldScheduleCleanup {
            scheduleCleanup()
        }
    }

    private func scheduleCleanup() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(idleTTLSeconds)) { [weak self] in
            self?.sweepIdle()
        }
    }

    private func sweepIdle() {
        let now = ContinuousClock.now
        let (expired, reschedule): ([PooledActivitySession], Bool) = lock.withLock {
            let expired = removeExpiredLocked(now: now)
            let hasRemaining = !sessions.isEmpty
            cleanupScheduled = hasRemaining
            return (expired, hasRemaining)
        }
        for session in expired {
            session.connection.disconnect()
        }
        if reschedule {
            scheduleCleanup()
        }
    }

    private func removeExpiredLocked(now: ContinuousClock.Instant) -> [PooledActivitySession] {
        var expired: [PooledActivitySession] = []
        for (path, session) in sessions where now - session.lastUsed >= idleTTL {
            expired.append(session)
            sessions.removeValue(forKey: path)
        }
        return expired
    }
}

public struct CodexAppServerClient: CodexAppServerClienting, Sendable {
    private let timeout: TimeInterval
    private var activityCoordinator: CodexActivityCoordinator

    struct SleepRPC: Sendable {
        let request: @Sendable (String, Data) throws -> Data
        let notify: @Sendable (String) throws -> Void
    }

    var sleepRPC: SleepRPC? {
        didSet {
            activityCoordinator = sleepRPC == nil ? .shared : CodexActivityCoordinator()
        }
    }

    public init(timeout: TimeInterval = 5.0) {
        self.timeout = timeout
        self.activityCoordinator = .shared
    }

    init(timeout: TimeInterval = 5.0, activityCoordinator: CodexActivityCoordinator) {
        self.timeout = timeout
        self.activityCoordinator = activityCoordinator
    }

    public func deliver(
        socketPath: String,
        expectedCWD: String,
        message: String
    ) async throws -> CodexAppServerDeliveryResult {
        try await deliver(
            socketPath: socketPath,
            expectedCWD: expectedCWD,
            message: message,
            target: nil
        )
    }

    public func deliver(
        socketPath: String,
        expectedCWD: String,
        message: String,
        target: CodexAppServerTarget?
    ) async throws -> CodexAppServerDeliveryResult {
        #if os(macOS)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    continuation.resume(returning: try deliverOnMacOS(
                        socketPath: socketPath,
                        expectedCWD: expectedCWD,
                        message: message,
                        target: target
                    ))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        #else
        throw CodexAppServerClientError.unsupportedPlatform
        #endif
    }

    /// Reads activity for a hook-bound exact thread through the existing daemon.
    /// Never resumes a thread, starts a turn, answers approvals, or selects by cwd.
    /// Codex 0.160.0 exposes turns, background terminals, goals, queued submissions,
    /// and last-known collaboration states. It has no complete read API for all
    /// subagent execution and scheduled wakeups. These observations can establish
    /// busy, but cannot establish idle. Unsupported methods and transport failures
    /// remain unknown. The installed protocol was verified with generate-ts
    /// --experimental; no live provider process was queried during development.
    /// https://learn.chatgpt.com/docs/app-server
    public func sleepActivity(
        socketPath: String,
        expectedCWD: String,
        target: CodexAppServerTarget
    ) async -> ProviderSleepActivity {
        await activity(socketPath: socketPath, expectedCWD: expectedCWD,
                       target: target, currentTurnOnly: false)
    }

    /// Reads only the bound thread's current turn, including whether it waits for input.
    public func turnLiveness(socketPath: String, expectedCWD: String,
                             target: CodexAppServerTarget) async -> AgentLiveness? {
        switch await activity(socketPath: socketPath, expectedCWD: expectedCWD,
                              target: target, currentTurnOnly: true) {
        case .busy: .busy
        case .idle: .idle
        case .unknown: nil
        }
    }

    private func activity(socketPath: String, expectedCWD: String,
                          target: CodexAppServerTarget, currentTurnOnly: Bool) async -> ProviderSleepActivity {
        guard !target.threadID.isEmpty, !expectedCWD.isEmpty else { return .unknown }
        let key = CodexActivityKey(
            socketPath: socketPath,
            expectedCWD: expectedCWD,
            threadID: target.threadID,
            currentTurnOnly: currentTurnOnly
        )
        if let sleepRPC {
            return await activityCoordinator.coalesce(key: key) {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async {
                        let transport = TestSleepRPCTransport(rpc: sleepRPC)
                        let activity = try? readActivity(
                            expectedCWD: expectedCWD,
                            target: target,
                            currentTurnOnly: currentTurnOnly,
                            transport: transport
                        )
                        continuation.resume(returning: activity ?? .unknown)
                    }
                }
            }
        }
        return await activityCoordinator.coalesce(key: key) {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let activity = try? exchange(socketPath: socketPath) {
                        try readActivityAfterInitialize(expectedCWD: expectedCWD, target: target,
                                                        currentTurnOnly: currentTurnOnly, transport: $0)
                    }
                    continuation.resume(returning: activity ?? .unknown)
                }
            }
        }
    }

    /// Reads which loaded conversations wait for the user. Codex's terminal shows
    /// a subagent's prompt too, so every conversation counts.
    public func prompts(socketPath: String) async -> CodexPromptReading {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let reading: CodexPromptReading?
                if let sleepRPC {
                    let transport = TestSleepRPCTransport(rpc: sleepRPC)
                    reading = try? { try initialize(transport); return try readPrompts(transport: transport) }()
                } else {
                    reading = try? exchange(socketPath: socketPath) { try readPrompts(transport: $0) }
                }
                continuation.resume(returning: reading ?? CodexPromptReading())
            }
        }
    }

    private func readPrompts<Transport: ActivityRPCTransport>(transport: Transport) throws -> CodexPromptReading {
        var reading = CodexPromptReading(isComplete: true)
        for threadID in try listLoadedThreadIDs(transport: transport) {
            let thread = try optionalRPCResult {
                try transport.request("thread/read", params: ThreadReadParams(threadId: threadID, includeTurns: false),
                                      as: ThreadSummaryResult.self)
            }?.thread
            guard let thread, thread.id == threadID else {
                reading.isComplete = false
                continue
            }
            switch thread.status?.type {
            case "idle", "notLoaded", "systemError":
                continue
            case "active":
                let flags = thread.status?.activeFlags
                if flags?.contains("waitingOnApproval") == true {
                    reading.waiting.append(.init(threadID: threadID, reason: .permission))
                } else if flags?.contains("waitingOnUserInput") == true {
                    reading.waiting.append(.init(threadID: threadID, reason: .question))
                } else if flags?.isEmpty != true {
                    reading.isComplete = false
                }
            default:
                reading.isComplete = false
            }
        }
        return reading
    }

    /// Runs read-only requests on a pooled connection, or on a new one that it then pools.
    private func exchange<Value>(socketPath: String, _ body: (WebSocketActivityTransport) throws -> Value) throws -> Value {
        let deadline = Date().addingTimeInterval(timeout)
        if let pooled = activityCoordinator.checkoutSession(for: socketPath) {
            if pooled.connection.isReusable(for: socketPath) {
                let transport = WebSocketActivityTransport(
                    connection: pooled.connection,
                    deadline: deadline,
                    nextRequestID: pooled.nextRequestID
                )
                func returnToPool() {
                    pooled.nextRequestID = transport.nextRequestID
                    activityCoordinator.returnSession(pooled, for: socketPath)
                }
                do {
                    let value = try body(transport)
                    returnToPool()
                    return value
                } catch CodexAppServerClientError.jsonRPCError(let method, let message) {
                    // The server answered our exact request ID cleanly; keep the
                    // synchronized connection pooled and fail closed.
                    returnToPool()
                    throw CodexAppServerClientError.jsonRPCError(method: method, message: message)
                } catch {
                    // Pooled connection closed, timed out, or desynchronized.
                    // Drop it and retry once on a fresh connection within the
                    // remaining deadline.
                    pooled.connection.disconnect()
                    guard deadline.timeIntervalSinceNow > 0 else { throw error }
                }
            } else {
                pooled.connection.disconnect()
            }
        }

        let connection = try CodexAppServerWebSocketConnection(socketPath: socketPath, deadline: deadline)
        try connection.performHandshake(deadline: deadline)
        let transport = WebSocketActivityTransport(
            connection: connection,
            deadline: deadline,
            nextRequestID: 1
        )
        try initialize(transport)
        let value = try body(transport)
        activityCoordinator.returnSession(
            PooledActivitySession(
                connection: connection,
                nextRequestID: transport.nextRequestID,
                now: .now
            ),
            for: socketPath
        )
        return value
    }

    private func initialize<Transport: ActivityRPCTransport>(_ transport: Transport) throws {
        _ = try transport.request(
            "initialize",
            params: InitializeParams(
                clientInfo: ClientInfoParams(name: "graftty", version: clientVersion()),
                capabilities: CapabilitiesParams(experimentalApi: true)
            ),
            as: EmptyObjectResult.self
        )
        try transport.notify("initialized")
    }

    /// Runs the read-only activity exchange independently of process startup
    /// and WebSocket I/O. Tests supply synchronous, recorded RPC replies.
    private func readActivity<Transport: ActivityRPCTransport>(
        expectedCWD: String,
        target: CodexAppServerTarget,
        currentTurnOnly: Bool,
        transport: Transport
    ) throws -> ProviderSleepActivity {
        try initialize(transport)
        return try readActivityAfterInitialize(
            expectedCWD: expectedCWD,
            target: target,
            currentTurnOnly: currentTurnOnly,
            transport: transport
        )
    }

    private func readActivityAfterInitialize<Transport: ActivityRPCTransport>(
        expectedCWD: String,
        target: CodexAppServerTarget,
        currentTurnOnly: Bool,
        transport: Transport
    ) throws -> ProviderSleepActivity {
        let summary = try transport.request(
            "thread/read",
            params: ThreadReadParams(threadId: target.threadID, includeTurns: false),
            as: ThreadSummaryResult.self
        )
        guard let thread = summary.thread,
              thread.id == target.threadID,
              thread.cwd == expectedCWD else { return .unknown }

        let status = thread.status?.type
        if currentTurnOnly {
            switch status {
            case "active":
                guard let flags = thread.status?.activeFlags else { return .unknown }
                return flags.isEmpty ? .busy : .idle
            case "idle", "notLoaded":
                return .idle
            default:
                return .unknown
            }
        }

        // Fast path: an active thread is immediately busy without downloading
        // full conversation history.
        if status == "active" {
            return .busy
        }

        // Read lightweight endpoints before falling back to includeTurns: true.
        // An unsupported or malformed optional endpoint must not hide known busy
        // work in another endpoint, while transport/framing failures still abort.
        if let terminals = try optionalRPCResult({
            try transport.request(
                "thread/backgroundTerminals/list",
                params: ThreadListLimitParams(threadId: target.threadID, limit: 1),
                as: NonEmptyDataResult.self
            )
        }), terminals.hasEntries {
            return .busy
        }
        if let goalResult = try optionalRPCResult({
            try transport.request(
                "thread/goal/get",
                params: ThreadIDParams(threadId: target.threadID),
                as: ThreadGoalResult.self
            )
        }), let goal = goalResult.goal,
           goal.threadId == target.threadID,
           goal.status == "active" {
            return .busy
        }
        if let queue = try optionalRPCResult({
            try transport.request(
                "thread/queue/list",
                params: ThreadListLimitParams(threadId: target.threadID, limit: 1),
                as: NonEmptyDataResult.self
            )
        }), queue.hasEntries {
            return .busy
        }

        // Fallback: inspect turns only when lightweight checks did not establish
        // activity, to catch in-progress turns or running/pendingInit child agents.
        // These are last-known collaboration states, so even completed children
        // cannot prove that every child is currently idle.
        let full = try transport.request(
            "thread/read",
            params: ThreadReadParams(threadId: target.threadID, includeTurns: true),
            as: ThreadTurnsResult.self
        )
        guard let fullThread = full.thread,
              fullThread.id == target.threadID,
              fullThread.cwd == expectedCWD else { return .unknown }
        if fullThread.status?.type == "active" {
            return .busy
        }
        for turn in fullThread.turns ?? [] {
            if turn.status == "inProgress" {
                return .busy
            }
            if turn.items?.contains(where: \.hasActiveChildAgent) == true {
                return .busy
            }
        }
        return .unknown
    }

    private func listLoadedThreadIDs<Transport: ActivityRPCTransport>(transport: Transport) throws -> [String] {
        var cursor: String?
        var threadIDs: [String] = []
        repeat {
            let result = try transport.request(
                "thread/loaded/list",
                params: LoadedListParams(limit: 100, cursor: cursor),
                as: LoadedListResult.self
            )
            threadIDs.append(contentsOf: result.data)
            cursor = result.nextCursor
        } while cursor != nil
        return threadIDs
    }

    private func optionalRPCResult<T>(_ body: () throws -> T) throws -> T? {
        do {
            return try body()
        } catch CodexAppServerClientError.jsonRPCError, CodexAppServerClientError.invalidResponse {
            return nil
        }
    }

    #if os(macOS)
    private func deliverOnMacOS(
        socketPath: String,
        expectedCWD: String,
        message: String,
        target: CodexAppServerTarget?
    ) throws -> CodexAppServerDeliveryResult {
        let deadline = Date().addingTimeInterval(timeout)
        let connection = try CodexAppServerWebSocketConnection(socketPath: socketPath, deadline: deadline)
        try connection.performHandshake(deadline: deadline)
        let transport = WebSocketActivityTransport(
            connection: connection,
            deadline: deadline,
            nextRequestID: 1
        )

        let server = try transport.request(
            "initialize",
            params: InitializeParams(
                clientInfo: ClientInfoParams(name: "graftty", version: clientVersion()),
                capabilities: nil
            ),
            as: InitializeResult.self
        )
        try transport.notify("initialized")

        let threadID: String
        if let target {
            threadID = target.threadID
        } else {
            let threadIDs = try loadedThreadIDs(transport: transport)
            threadID = try matchingLoadedThreadID(
                from: threadIDs,
                expectedCWD: expectedCWD,
                transport: transport
            )
        }

        let turn = target == nil ? nil : try readActiveTurn(
            threadID: threadID,
            expectedCWD: expectedCWD,
            transport: transport
        )
        if message.utf8.count <= Self.teamToolOutputLimit,
           Self.acceptsTeamToolOutput(userAgent: server.userAgent ?? "") {
            // This joins an active turn or starts one, so it needs no turn ID.
            try transport.requestAcceptingNullResult(
                "turn/start",
                params: TeamMessageTurnParams(threadId: threadID, toolOutput: .init(output: message))
            )
            return CodexAppServerDeliveryResult(
                threadID: threadID, form: .toolOutput, turnWaitsForUser: turn?.waitsForUser == true
            )
        }
        var activeTurnID = turn?.id
        var attempt = 0
        while true {
            do {
                if let activeTurnID {
                    try transport.requestAcceptingNullResult(
                        "turn/steer",
                        params: TurnSteerParams(
                            threadId: threadID,
                            expectedTurnId: activeTurnID,
                            input: [TurnInputItem(type: "text", text: message)]
                        )
                    )
                } else {
                    try transport.requestAcceptingNullResult(
                        "turn/start",
                        params: TurnStartParams(
                            threadId: threadID,
                            cwd: expectedCWD,
                            input: [TurnInputItem(type: "text", text: message)]
                        )
                    )
                }
                break
            } catch CodexAppServerClientError.jsonRPCError where target != nil && attempt == 0 {
                // The turn may have started or completed between the exact
                // thread/read and the mutation. Refresh once and retry with
                // the protocol's expectedTurnId precondition.
                attempt += 1
                activeTurnID = try readActiveTurn(
                    threadID: threadID,
                    expectedCWD: expectedCWD,
                    transport: transport
                ).id
            }
        }

        return CodexAppServerDeliveryResult(threadID: threadID)
    }

    private func loadedThreadIDs(transport: WebSocketActivityTransport) throws -> [String] {
        let threadIDs = try listLoadedThreadIDs(transport: transport)
        guard !threadIDs.isEmpty else {
            throw CodexAppServerClientError.loadedThreadCount(0)
        }
        return threadIDs
    }

    private func matchingLoadedThreadID(
        from threadIDs: [String],
        expectedCWD: String,
        transport: WebSocketActivityTransport
    ) throws -> String {
        var actualCWDs: [String] = []
        var matchingThreads: [(id: String, isSubagent: Bool)] = []
        for threadID in threadIDs {
            let result = try transport.request(
                "thread/read",
                params: ThreadReadParams(threadId: threadID, includeTurns: false),
                as: ThreadMetadataResult.self
            )
            guard let thread = result.thread, let actualCWD = thread.cwd else {
                throw CodexAppServerClientError.missingThreadCWD
            }
            let isSubagent = thread.parentThreadId != nil || thread.source?.hasSubagent == true
            if actualCWD == expectedCWD {
                matchingThreads.append((id: threadID, isSubagent: isSubagent))
            } else {
                actualCWDs.append(actualCWD)
            }
        }
        if matchingThreads.count == 1 {
            return matchingThreads[0].id
        }
        if matchingThreads.count > 1 {
            let rootThreads = matchingThreads.filter { !$0.isSubagent }
            if rootThreads.count == 1 {
                return rootThreads[0].id
            }
            throw CodexAppServerClientError.multipleLoadedThreadsMatchingCWD(
                expected: expectedCWD,
                count: matchingThreads.count
            )
        }
        if threadIDs.count == 1, let actual = actualCWDs.first {
            throw CodexAppServerClientError.cwdMismatch(expected: expectedCWD, actual: actual)
        }
        throw CodexAppServerClientError.noLoadedThreadMatchingCWD(
            expected: expectedCWD,
            count: threadIDs.count
        )
    }

    private func readActiveTurn(
        threadID: String,
        expectedCWD: String,
        transport: WebSocketActivityTransport
    ) throws -> (id: String?, waitsForUser: Bool) {
        let result = try transport.request(
            "thread/read",
            params: ThreadReadParams(threadId: threadID, includeTurns: true),
            as: ActiveTurnResult.self
        )
        guard let thread = result.thread else {
            throw CodexAppServerClientError.invalidResponse("thread/read result missing thread")
        }
        if let returnedID = thread.id, returnedID != threadID {
            throw CodexAppServerClientError.invalidResponse(
                "thread/read returned \(returnedID) for exact thread \(threadID)"
            )
        }
        // A hook-bound thread ID can go stale (session storage rebound, or
        // Codex re-hosting the thread elsewhere). Refuse to inject into a
        // thread whose cwd no longer matches the recipient worktree.
        if let threadCWD = thread.cwd, threadCWD != expectedCWD {
            throw CodexAppServerClientError.invalidResponse(
                "thread/read returned cwd \(threadCWD) for exact thread \(threadID); expected \(expectedCWD)"
            )
        }
        let turns = thread.turns ?? []
        return (
            id: turns.reversed().first(where: { $0.status == "inProgress" })?.id,
            waitsForUser: thread.status?.activeFlags?.isEmpty == false
        )
    }
    #endif

    /// Codex cuts the middle out of longer tool output before the model sees it:
    /// 0.180.0 kept 11.9 KB whole and shortened 12.5 KB. It never shortens user input.
    static let teamToolOutputLimit = 10_000

    /// Codex reports `<client>/<version> (<platform>)`. Version 0.180.0 added the
    /// `delegation` kind, without which the terminal hides injected tool output.
    static func acceptsTeamToolOutput(userAgent: String) -> Bool {
        guard let match = userAgent.firstMatch(of: #/^[^/]*/(\d+)\.(\d+)\.(\d+)(-)?/#),
              let major = Int(match.1), let minor = Int(match.2), let patch = Int(match.3) else { return false }
        let version = [major, minor, patch]
        let floor = [0, 180, 0]
        // A prerelease of the floor may predate the field.
        return match.4 == nil ? !version.lexicographicallyPrecedes(floor) : floor.lexicographicallyPrecedes(version)
    }

    private func clientVersion() -> String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }
}

// MARK: - Typed JSON-RPC Transport & Minimal Payloads

private protocol ActivityRPCTransport {
    func request<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        as type: Result.Type
    ) throws -> Result
    func notify(_ method: String) throws
}

private final class TestSleepRPCTransport: ActivityRPCTransport {
    private let rpc: CodexAppServerClient.SleepRPC
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    init(rpc: CodexAppServerClient.SleepRPC) {
        self.rpc = rpc
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    func request<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        as type: Result.Type
    ) throws -> Result {
        let paramsData = try encoder.encode(params)
        let responseData = try rpc.request(method, paramsData)
        return try decodeRPCResult(from: responseData, as: type, method: method, decoder: decoder)
    }

    func notify(_ method: String) throws {
        try rpc.notify(method)
    }
}

private final class WebSocketActivityTransport: ActivityRPCTransport {
    private static let maxSkippedNotifications = 64

    private let connection: CodexAppServerWebSocketConnection
    private let deadline: Date
    var nextRequestID: Int
    private let encoder: JSONEncoder
    private let decoder = JSONDecoder()

    init(connection: CodexAppServerWebSocketConnection, deadline: Date, nextRequestID: Int) {
        self.connection = connection
        self.deadline = deadline
        self.nextRequestID = nextRequestID
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
    }

    func request<Params: Encodable, Result: Decodable>(
        _ method: String,
        params: Params,
        as type: Result.Type
    ) throws -> Result {
        let requestID = nextRequestID
        nextRequestID += 1
        try sendEncoded(RPCRequestEnvelope(id: requestID, method: method, params: params))
        return try readTypedResponse(expectedID: requestID, method: method, as: type)
    }

    func requestAcceptingNullResult<Params: Encodable>(_ method: String, params: Params) throws {
        let requestID = nextRequestID
        nextRequestID += 1
        try sendEncoded(RPCRequestEnvelope(id: requestID, method: method, params: params))
        _ = try readEnvelope(expectedID: requestID, method: method, as: AnyPresentResult.self, allowNullResult: true)
    }

    func notify(_ method: String) throws {
        try sendEncoded(RPCNotificationEnvelope(method: method))
    }

    private func sendEncoded<Payload: Encodable>(_ payload: Payload) throws {
        do {
            let data = try encoder.encode(payload)
            try connection.sendTextData(data, deadline: deadline)
        } catch let error as CodexAppServerClientError {
            throw error
        } catch {
            throw CodexAppServerClientError.writeFailed(String(describing: error))
        }
    }

    private func readTypedResponse<Result: Decodable>(
        expectedID: Int,
        method: String,
        as type: Result.Type
    ) throws -> Result {
        guard let result = try readEnvelope(expectedID: expectedID, method: method, as: type, allowNullResult: false) else {
            throw CodexAppServerClientError.invalidResponse("\(method) response missing result object")
        }
        return result
    }

    private func readEnvelope<Result: Decodable>(
        expectedID: Int,
        method: String,
        as type: Result.Type,
        allowNullResult: Bool
    ) throws -> Result? {
        var skippedNotifications = 0
        decoder.userInfo[.codexExpectedResponseID] = expectedID
        while true {
            let data = try connection.readTextData(deadline: deadline)
            let envelope: RPCResponseEnvelope<Result>
            do {
                envelope = try decoder.decode(RPCResponseEnvelope<Result>.self, from: data)
            } catch let error as CodexAppServerClientError {
                throw error
            } catch {
                let preview = String(data: data.prefix(256), encoding: .utf8) ?? "<non-utf8>"
                throw CodexAppServerClientError.invalidResponse("response was not valid JSON: \(preview)")
            }
            switch envelope.outcome {
            case .notification:
                skippedNotifications += 1
                guard skippedNotifications <= Self.maxSkippedNotifications else {
                    throw CodexAppServerClientError.invalidResponse("too many notifications before \(method) response")
                }
                continue
            case .missingID:
                throw CodexAppServerClientError.invalidResponse("\(method) response missing id")
            case .mismatchedID(let actual):
                throw CodexAppServerClientError.mismatchedResponseID(method: method, expected: expectedID, actual: actual)
            case .result(let resultOutcome):
                switch resultOutcome {
                case .rpcError(let message):
                    throw CodexAppServerClientError.jsonRPCError(method: method, message: message)
                case .missingResult:
                    throw CodexAppServerClientError.invalidResponse("\(method) response missing result")
                case .nullResult:
                    guard allowNullResult else {
                        throw CodexAppServerClientError.invalidResponse("\(method) response missing result object")
                    }
                    return nil
                case .success(let value):
                    return value
                }
            }
        }
    }
}

private extension CodingUserInfoKey {
    static let codexExpectedResponseID = CodingUserInfoKey(rawValue: "codexExpectedResponseID")!
}

private struct RPCResponseEnvelope<Result: Decodable>: Decodable {
    enum Outcome {
        case notification
        case missingID
        case mismatchedID(Int)
        case result(RPCResultOutcome<Result>)
    }

    let outcome: Outcome

    private enum CodingKeys: String, CodingKey { case id, method }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let id = try? c.decodeIfPresent(Int.self, forKey: .id) else {
            if let method = try? c.decodeIfPresent(String.self, forKey: .method), !method.isEmpty {
                outcome = .notification
            } else {
                outcome = .missingID
            }
            return
        }
        if let expectedID = decoder.userInfo[.codexExpectedResponseID] as? Int, id != expectedID {
            outcome = .mismatchedID(id)
            return
        }
        outcome = .result(try RPCResultEnvelope<Result>(from: decoder).outcome)
    }
}

private func decodeRPCResult<Result: Decodable>(
    from data: Data,
    as type: Result.Type,
    method: String,
    decoder: JSONDecoder
) throws -> Result {
    let envelope: RPCResultEnvelope<Result>
    do {
        envelope = try decoder.decode(RPCResultEnvelope<Result>.self, from: data)
    } catch let error as CodexAppServerClientError {
        throw error
    } catch {
        throw CodexAppServerClientError.invalidResponse("\(method) response was not valid JSON")
    }
    switch envelope.outcome {
    case .rpcError(let message):
        throw CodexAppServerClientError.jsonRPCError(method: method, message: message)
    case .missingResult, .nullResult:
        throw CodexAppServerClientError.invalidResponse("\(method) response missing result object")
    case .success(let value):
        return value
    }
}

private struct RPCRequestEnvelope<Params: Encodable>: Encodable {
    let id: Int
    let method: String
    let params: Params
}

private struct RPCNotificationEnvelope: Encodable {
    let method: String
}

private struct RPCErrorPayload: Decodable {
    let code: Int?
    let message: String?

    private enum CodingKeys: String, CodingKey { case code, message }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        code = try? c.decodeIfPresent(Int.self, forKey: .code)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
    }
}

private enum RPCResultOutcome<Result> {
    case rpcError(String)
    case missingResult
    case nullResult
    case success(Result)
}

private struct RPCResultEnvelope<Result: Decodable>: Decodable {
    let outcome: RPCResultOutcome<Result>

    private enum CodingKeys: String, CodingKey { case error, result }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if c.contains(.error), !((try? c.decodeNil(forKey: .error)) ?? true) {
            let err = try? c.decode(RPCErrorPayload.self, forKey: .error)
            let message = err?.message ?? err?.code.map { "code \($0)" } ?? "unknown error"
            outcome = .rpcError(message)
            return
        }
        guard c.contains(.result) else {
            outcome = .missingResult
            return
        }
        if try c.decodeNil(forKey: .result) {
            outcome = .nullResult
            return
        }
        outcome = .success(try c.decode(Result.self, forKey: .result))
    }
}

private struct ClientInfoParams: Encodable {
    let name: String
    let version: String
}

private struct CapabilitiesParams: Encodable {
    let experimentalApi: Bool
}

private struct InitializeParams: Encodable {
    let clientInfo: ClientInfoParams
    let capabilities: CapabilitiesParams?
}

private struct ThreadReadParams: Encodable {
    let threadId: String
    let includeTurns: Bool
}

private struct ThreadListLimitParams: Encodable {
    let threadId: String
    let limit: Int
}

private struct ThreadIDParams: Encodable {
    let threadId: String
}

private struct EmptyObjectResult: Decodable {
    init(from decoder: Decoder) throws {
        _ = try decoder.container(keyedBy: DynamicCodingKey.self)
    }
}

private struct ThreadStatusPayload: Decodable {
    let type: String?
    let activeFlags: [String]?

    private enum CodingKeys: String, CodingKey { case type, activeFlags }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try? c.decodeIfPresent(String.self, forKey: .type)
        activeFlags = try? c.decodeIfPresent([String].self, forKey: .activeFlags)
    }
}

private struct ThreadSummaryPayload: Decodable {
    let id: String?
    let cwd: String?
    let status: ThreadStatusPayload?

    private enum CodingKeys: String, CodingKey { case id, cwd, status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        status = try? c.decodeIfPresent(ThreadStatusPayload.self, forKey: .status)
    }
}

private struct ThreadSummaryResult: Decodable {
    let thread: ThreadSummaryPayload?

    private enum CodingKeys: String, CodingKey { case thread }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try? c.decodeIfPresent(ThreadSummaryPayload.self, forKey: .thread)
    }
}

private struct NonEmptyDataResult: Decodable {
    let hasEntries: Bool

    private enum CodingKeys: String, CodingKey { case data }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let array = try c.nestedUnkeyedContainer(forKey: .data)
        hasEntries = !array.isAtEnd
    }
}

private struct ThreadGoalPayload: Decodable {
    let threadId: String?
    let status: String?

    private enum CodingKeys: String, CodingKey { case threadId, status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try? c.decodeIfPresent(String.self, forKey: .threadId)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
    }
}

private struct ThreadGoalResult: Decodable {
    let goal: ThreadGoalPayload?

    private enum CodingKeys: String, CodingKey { case goal }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        goal = try? c.decodeIfPresent(ThreadGoalPayload.self, forKey: .goal)
    }
}

private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { nil }
    init?(intValue: Int) { nil }
}

private struct CollaborationAgentStatePayload: Decodable {
    let status: String?

    private enum CodingKeys: String, CodingKey { case status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
    }
}

private struct TurnItemPayload: Decodable {
    let hasActiveChildAgent: Bool

    private enum CodingKeys: String, CodingKey { case agentsStates }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let states = try? c.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .agentsStates) else {
            hasActiveChildAgent = false
            return
        }
        var active = false
        for key in states.allKeys {
            if let state = try? states.decode(CollaborationAgentStatePayload.self, forKey: key),
               let status = state.status,
               status == "running" || status == "pendingInit" {
                active = true
                break
            }
        }
        hasActiveChildAgent = active
    }
}

private struct TurnPayload: Decodable {
    let status: String?
    let items: [TurnItemPayload]?

    private enum CodingKeys: String, CodingKey { case status, items }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
        items = try? c.decodeIfPresent([TurnItemPayload].self, forKey: .items)
    }
}

private struct ThreadTurnsPayload: Decodable {
    let id: String?
    let cwd: String?
    let status: ThreadStatusPayload?
    let turns: [TurnPayload]?

    private enum CodingKeys: String, CodingKey { case id, cwd, status, turns }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        status = try? c.decodeIfPresent(ThreadStatusPayload.self, forKey: .status)
        turns = try? c.decodeIfPresent([TurnPayload].self, forKey: .turns)
    }
}

private struct ThreadTurnsResult: Decodable {
    let thread: ThreadTurnsPayload?

    private enum CodingKeys: String, CodingKey { case thread }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try? c.decodeIfPresent(ThreadTurnsPayload.self, forKey: .thread)
    }
}

private struct LoadedListParams: Encodable {
    let limit: Int
    let cursor: String?
}

private struct LoadedListResult: Decodable {
    let data: [String]
    let nextCursor: String?

    private enum CodingKeys: String, CodingKey {
        case data, nextCursor, next_cursor
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard c.contains(.data), !(try c.decodeNil(forKey: .data)) else {
            throw CodexAppServerClientError.invalidResponse("thread/loaded/list result missing data array")
        }
        var array: UnkeyedDecodingContainer
        do {
            array = try c.nestedUnkeyedContainer(forKey: .data)
        } catch {
            throw CodexAppServerClientError.invalidResponse("thread/loaded/list result missing data array")
        }
        var ids: [String] = []
        while !array.isAtEnd {
            do {
                ids.append(try array.decode(String.self))
            } catch {
                throw CodexAppServerClientError.invalidResponse("thread/loaded/list data contained non-string thread ids")
            }
        }
        self.data = ids
        let camel = try? c.decodeIfPresent(String.self, forKey: .nextCursor)
        let snake = try? c.decodeIfPresent(String.self, forKey: .next_cursor)
        if let camel, !camel.isEmpty {
            self.nextCursor = camel
        } else if let snake, !snake.isEmpty {
            self.nextCursor = snake
        } else {
            self.nextCursor = nil
        }
    }
}

#if os(macOS)
private struct ThreadSourcePayload: Decodable {
    let hasSubagent: Bool

    private enum CodingKeys: String, CodingKey { case subAgent, subagent }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let hasCamel = c.contains(.subAgent) && !((try? c.decodeNil(forKey: .subAgent)) ?? true)
        let hasLower = c.contains(.subagent) && !((try? c.decodeNil(forKey: .subagent)) ?? true)
        hasSubagent = hasCamel || hasLower
    }
}

private struct ThreadMetadataPayload: Decodable {
    let cwd: String?
    let parentThreadId: String?
    let source: ThreadSourcePayload?

    private enum CodingKeys: String, CodingKey { case cwd, parentThreadId, source }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        parentThreadId = try? c.decodeIfPresent(String.self, forKey: .parentThreadId)
        source = try? c.decodeIfPresent(ThreadSourcePayload.self, forKey: .source)
    }
}

private struct ThreadMetadataResult: Decodable {
    let thread: ThreadMetadataPayload?

    private enum CodingKeys: String, CodingKey { case thread }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try? c.decodeIfPresent(ThreadMetadataPayload.self, forKey: .thread)
    }
}

private struct ActiveTurnItemPayload: Decodable {
    let id: String?
    let status: String?

    private enum CodingKeys: String, CodingKey { case id, status }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        status = try? c.decodeIfPresent(String.self, forKey: .status)
    }
}

private struct ActiveTurnThreadPayload: Decodable {
    let id: String?
    let cwd: String?
    let status: ThreadStatusPayload?
    let turns: [ActiveTurnItemPayload]?

    private enum CodingKeys: String, CodingKey { case id, cwd, status, turns }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        cwd = try? c.decodeIfPresent(String.self, forKey: .cwd)
        status = try? c.decodeIfPresent(ThreadStatusPayload.self, forKey: .status)
        turns = try? c.decodeIfPresent([ActiveTurnItemPayload].self, forKey: .turns)
    }
}

private struct ActiveTurnResult: Decodable {
    let thread: ActiveTurnThreadPayload?

    private enum CodingKeys: String, CodingKey { case thread }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        thread = try? c.decodeIfPresent(ActiveTurnThreadPayload.self, forKey: .thread)
    }
}

private struct TurnInputItem: Encodable {
    let type: String
    let text: String
}

private struct TurnStartParams: Encodable {
    let threadId: String
    let cwd: String
    let input: [TurnInputItem]
}

private struct TeamMessageTurnParams: Encodable {
    struct ToolOutput: Encodable {
        let namespace = CodexTeamMessage.namespace
        let name = CodexTeamMessage.name
        let kind = "delegation"
        /// Compaction keeps the user's prompts but drops tool output without this.
        let retain = true
        let output: String
    }

    let threadId: String
    let input: [TurnInputItem] = []
    let toolOutput: ToolOutput
}

private struct InitializeResult: Decodable {
    let userAgent: String?
}

private struct TurnSteerParams: Encodable {
    let threadId: String
    let expectedTurnId: String
    let input: [TurnInputItem]
}

private struct AnyPresentResult: Decodable {
    init(from decoder: Decoder) throws {}
}
#endif

enum CodexAppServerClientError: Error, Equatable, CustomStringConvertible {
    case unsupportedPlatform
    case untrustedSocket
    case writeFailed(String)
    case writeTimedOut
    case timeout
    case closed
    case readFailed(String)
    case invalidResponse(String)
    case mismatchedResponseID(method: String, expected: Int, actual: Int)
    case jsonRPCError(method: String, message: String)
    case loadedThreadCount(Int)
    case missingThreadCWD
    case cwdMismatch(expected: String, actual: String)
    case noLoadedThreadMatchingCWD(expected: String, count: Int)
    case multipleLoadedThreadsMatchingCWD(expected: String, count: Int)

    var description: String {
        switch self {
        case .unsupportedPlatform:
            "Codex app-server delivery is only supported on macOS."
        case .untrustedSocket:
            "Codex app-server socket or peer failed validation. Relaunch Codex to create a private socket."
        case .writeFailed(let detail):
            "Codex app-server write failed: \(detail)"
        case .writeTimedOut:
            "Codex app-server write timed out."
        case .timeout:
            "Codex app-server timed out waiting for a response."
        case .closed:
            "Codex app-server closed before sending a response."
        case .readFailed(let detail):
            "Codex app-server read failed: \(detail)"
        case .invalidResponse(let detail):
            "Codex app-server returned an invalid response: \(detail)"
        case .mismatchedResponseID(let method, let expected, let actual):
            "Codex app-server \(method) response id mismatch: expected id \(expected), got \(actual)."
        case .jsonRPCError(let method, let message):
            "Codex app-server \(method) JSON-RPC error: \(message)"
        case .loadedThreadCount(let count):
            "Codex app-server expected exactly one loaded thread, got \(count)."
        case .missingThreadCWD:
            "Codex app-server thread/read response missing thread cwd."
        case .cwdMismatch(let expected, let actual):
            "Codex app-server thread cwd mismatch: expected \(expected), got \(actual)."
        case .noLoadedThreadMatchingCWD(let expected, let count):
            "Codex app-server found no loaded thread for cwd \(expected) among \(count) loaded threads."
        case .multipleLoadedThreadsMatchingCWD(let expected, let count):
            "Codex app-server found \(count) loaded threads for cwd \(expected); refusing ambiguous delivery."
        }
    }
}

/// One thread may read while another sends. Sends are serialized, including
/// the pong a read answers a ping with.
final class CodexAppServerWebSocketConnection: @unchecked Sendable {
    private struct SocketIdentity: Equatable, Sendable {
        let aliasParentPath: String
        let resolvedParentPath: String
        let device: dev_t
        let inode: ino_t
    }

    private let fd: Int32
    private let socketIdentity: SocketIdentity
    private static let maxMessageBytes = 256 << 20
    private var buffer: [UInt8] = []
    private var bufferOffset = 0
    private var readScratch = [UInt8](repeating: 0, count: 16_384)
    private let writeLock = NSLock()

    init(socketPath: String, deadline: Date) throws {
        let error = CodexAppServerClientError.untrustedSocket
        guard socketPath.hasPrefix("/"), !socketPath.utf8.contains(0) else { throw error }
        let aliasParentPath = (socketPath as NSString).deletingLastPathComponent
        guard let aliasParent = try? LocalIPC.openOwnedDirectory(aliasParentPath) else {
            throw error
        }
        defer { close(aliasParent) }

        // Recent Codex versions publish a rendezvous symlink. Connect to
        // the resolved socket after checking its own directory and owner.
        guard let resolved = realpath(socketPath, nil) else { throw LocalIPC.posixError() }
        defer { free(resolved) }
        let path = String(cString: resolved)
        let resolvedParentPath = (path as NSString).deletingLastPathComponent
        guard let parent = try? LocalIPC.openOwnedDirectory(resolvedParentPath) else {
            throw error
        }
        defer { close(parent) }
        var info = stat()
        guard fstat(parent, &info) == 0, info.st_mode & 0o777 == 0o700,
              fstatat(parent, (path as NSString).lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() else { throw error }
        // A system alias such as /tmp can fit sockaddr_un even when
        // resolving it adds enough bytes to exceed the native path limit.
        var address = try (try? LocalIPC.unixAddress(path)) ?? LocalIPC.unixAddress(socketPath)

        let fd = GrafttyPOSIX.socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
        guard fd >= 0 else { throw LocalIPC.posixError() }
        do {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
                  GrafttyPOSIX.configureNoSigPipe(fd) == 0 else { throw LocalIPC.posixError() }

            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    GrafttyPOSIX.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { throw LocalIPC.posixError() }
                try Self.waitForWritable(fd: fd, deadline: deadline)
                var code: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &size) == 0 else { throw LocalIPC.posixError() }
                guard code == 0 else { throw LocalIPC.posixError(code) }
            }
            var current = stat()
            guard GrafttyPOSIX.peerUserID(fd) == geteuid(),
                  stat(socketPath, &current) == 0,
                  current.st_dev == info.st_dev, current.st_ino == info.st_ino else { throw error }
            self.fd = fd
            self.socketIdentity = SocketIdentity(
                aliasParentPath: aliasParentPath,
                resolvedParentPath: resolvedParentPath,
                device: info.st_dev,
                inode: info.st_ino
            )
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(fd) }

    var peerProcessID: Int32? { GrafttyPOSIX.peerProcessID(fd) }

    func disconnect() { GrafttyPOSIX.shutdown(fd, Int32(SHUT_RDWR)) }

    /// Verifies that the socket identity, directory permissions, peer UID, and
    /// socket health still match before reusing an idle pooled connection.
    func isReusable(for socketPath: String) -> Bool {
        let uid = geteuid()
        if socketIdentity.aliasParentPath != socketIdentity.resolvedParentPath {
            var aliasInfo = stat()
            guard lstat(socketIdentity.aliasParentPath, &aliasInfo) == 0,
                  aliasInfo.st_mode & S_IFMT == S_IFDIR,
                  aliasInfo.st_uid == uid,
                  aliasInfo.st_mode & 0o077 == 0 else { return false }
        }
        var parentInfo = stat()
        guard lstat(socketIdentity.resolvedParentPath, &parentInfo) == 0,
              parentInfo.st_mode & S_IFMT == S_IFDIR,
              parentInfo.st_uid == uid,
              parentInfo.st_mode & 0o777 == 0o700 else { return false }
        var current = stat()
        guard stat(socketPath, &current) == 0,
              current.st_mode & S_IFMT == S_IFSOCK,
              current.st_uid == uid,
              current.st_dev == socketIdentity.device,
              current.st_ino == socketIdentity.inode,
              GrafttyPOSIX.peerUserID(fd) == uid else { return false }

        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var polled: Int32
        repeat {
            polled = poll(&descriptor, 1, 0)
        } while polled < 0 && errno == EINTR
        guard polled >= 0 else { return false }
        let errorMask = Int16(POLLHUP | POLLERR | POLLNVAL)
        return descriptor.revents & errorMask == 0
    }

    func performHandshake(deadline: Date) throws {
        let request = """
        GET /rpc HTTP/1.1\r
        Host: localhost\r
        Upgrade: websocket\r
        Connection: Upgrade\r
        Sec-WebSocket-Key: \(Self.webSocketKey())\r
        Sec-WebSocket-Version: 13\r
        \r

        """
        try writeAll(Data(request.utf8), deadline: deadline)
        let response = try readHTTPHeader(deadline: deadline)
        guard response.hasPrefix("HTTP/1.1 101 ") || response.hasPrefix("HTTP/1.0 101 ") else {
            throw CodexAppServerClientError.invalidResponse("websocket upgrade failed: \(response)")
        }
    }

    func sendText(_ text: String, deadline: Date) throws {
        try sendFrame(opcode: 0x1, payload: [UInt8](text.utf8), deadline: deadline)
    }

    func sendTextData(_ data: Data, deadline: Date) throws {
        try data.withUnsafeBytes { rawBuffer in
            try sendFrame(opcode: 0x1, payload: rawBuffer, deadline: deadline)
        }
    }

    func readText(deadline: Date) throws -> String {
        try decodeText(try readMessageBytes(deadline: deadline))
    }

    func readTextData(deadline: Date) throws -> Data {
        Data(try readMessageBytes(deadline: deadline))
    }

    private func readMessageBytes(deadline: Date) throws -> [UInt8] {
        var fragments: [UInt8]?
        while true {
            let frame = try readFrame(deadline: deadline)
            switch frame.opcode {
            case 0x0:
                guard let count = fragments?.count else {
                    throw CodexAppServerClientError.invalidResponse("websocket continuation frame without text frame")
                }
                guard count + frame.payload.count <= Self.maxMessageBytes else {
                    throw CodexAppServerClientError.invalidResponse("websocket message was too large")
                }
                fragments?.append(contentsOf: frame.payload)
                if frame.fin {
                    return fragments ?? []
                }
            case 0x1:
                guard fragments == nil else {
                    throw CodexAppServerClientError.invalidResponse("websocket text frame interrupted fragmented message")
                }
                if frame.fin {
                    return frame.payload
                }
                fragments = frame.payload
            case 0x8:
                throw CodexAppServerClientError.closed
            case 0x9:
                try sendFrame(opcode: 0xA, payload: frame.payload, deadline: deadline)
            case 0xA:
                continue
            default:
                continue
            }
        }
    }

    private func decodeText(_ payload: [UInt8]) throws -> String {
        guard let text = String(bytes: payload, encoding: .utf8) else {
            throw CodexAppServerClientError.invalidResponse("websocket text frame was not UTF-8")
        }
        return text
    }

    private var availableBufferCount: Int {
        buffer.count - bufferOffset
    }

    private func consumeBuffer(to newOffset: Int) {
        bufferOffset = newOffset
        if bufferOffset == buffer.count {
            buffer.removeAll(keepingCapacity: buffer.capacity <= 65_536)
            bufferOffset = 0
        } else if bufferOffset >= 16_384 && bufferOffset * 2 >= buffer.count {
            buffer.removeFirst(bufferOffset)
            bufferOffset = 0
        }
    }

    private func readHTTPHeader(deadline: Date) throws -> String {
        let terminator: [UInt8] = [0x0D, 0x0A, 0x0D, 0x0A]
        while true {
            if let end = buffer[bufferOffset...].firstRange(of: terminator)?.upperBound {
                let headerBytes = Array(buffer[bufferOffset..<end])
                consumeBuffer(to: end)
                guard let header = String(bytes: headerBytes, encoding: .utf8) else {
                    throw CodexAppServerClientError.invalidResponse("websocket upgrade response was not UTF-8")
                }
                return header
            }
            guard availableBufferCount < 65_536 else {
                throw CodexAppServerClientError.invalidResponse("websocket upgrade response was too large")
            }
            try readMore(deadline: deadline)
        }
    }

    private func readFrame(deadline: Date) throws -> WebSocketFrame {
        let header = try readExact(2, deadline: deadline)
        let fin = header[0] & 0x80 != 0
        let opcode = header[0] & 0x0F
        let isMasked = header[1] & 0x80 != 0
        var length = UInt64(header[1] & 0x7F)
        if length == 126 {
            length = UInt64(Self.bigEndianUInt16(try readExact(2, deadline: deadline)))
        } else if length == 127 {
            length = Self.bigEndianUInt64(try readExact(8, deadline: deadline))
        }
        guard length <= Self.maxMessageBytes else {
            throw CodexAppServerClientError.invalidResponse("websocket frame was too large")
        }
        let mask = isMasked ? try readExact(4, deadline: deadline) : []
        var payload = try readExact(Int(length), deadline: deadline)
        if isMasked {
            for index in payload.indices {
                payload[index] ^= mask[index & 3]
            }
        }
        return WebSocketFrame(fin: fin, opcode: opcode, payload: payload)
    }

    private func readExact(_ count: Int, deadline: Date) throws -> [UInt8] {
        while availableBufferCount < count {
            try readMore(deadline: deadline)
        }
        let end = bufferOffset + count
        let bytes = Array(buffer[bufferOffset..<end])
        consumeBuffer(to: end)
        return bytes
    }

    private func readMore(deadline: Date) throws {
        while true {
            guard deadline.timeIntervalSinceNow > 0 else {
                throw CodexAppServerClientError.timeout
            }
            let count = GrafttyPOSIX.read(fd, &readScratch, readScratch.count)
            if count > 0 {
                buffer.append(contentsOf: readScratch.prefix(count))
                return
            } else if count == 0 {
                throw CodexAppServerClientError.closed
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try waitForReadable(deadline: deadline)
            } else {
                throw CodexAppServerClientError.readFailed(String(cString: strerror(errno)))
            }
        }
    }

    private func sendFrame(opcode: UInt8, payload: [UInt8], deadline: Date) throws {
        try payload.withUnsafeBytes { rawBuffer in
            try sendFrame(opcode: opcode, payload: rawBuffer, deadline: deadline)
        }
    }

    private func sendFrame(opcode: UInt8, payload: UnsafeRawBufferPointer, deadline: Date) throws {
        let payloadCount = payload.count
        var frame: [UInt8] = []
        frame.reserveCapacity(14 + payloadCount)
        frame.append(0x80 | opcode)
        appendClientPayloadLength(payloadCount, to: &frame)
        var mask = [UInt8](repeating: 0, count: 4)
        arc4random_buf(&mask, mask.count)
        frame.append(contentsOf: mask)
        for index in 0..<payloadCount {
            frame.append(payload[index] ^ mask[index & 3])
        }
        try writeLock.withLock {
            try frame.withUnsafeBytes { rawBuffer in
                try writeAll(rawBuffer, deadline: deadline)
            }
        }
    }

    private func appendClientPayloadLength(_ length: Int, to frame: inout [UInt8]) {
        if length < 126 {
            frame.append(0x80 | UInt8(length))
        } else if length <= 65_535 {
            frame.append(0x80 | 126)
            frame.append(UInt8((length >> 8) & 0xFF))
            frame.append(UInt8(length & 0xFF))
        } else {
            frame.append(0x80 | 127)
            let value = UInt64(length)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((value >> UInt64(shift)) & 0xFF))
            }
        }
    }

    private func writeAll(_ data: Data, deadline: Date) throws {
        try data.withUnsafeBytes { rawBuffer in
            try writeAll(rawBuffer, deadline: deadline)
        }
    }

    private func writeAll(_ rawBuffer: UnsafeRawBufferPointer, deadline: Date) throws {
        guard let baseAddress = rawBuffer.baseAddress else { return }
        var offset = 0
        while offset < rawBuffer.count {
            guard deadline.timeIntervalSinceNow > 0 else {
                throw CodexAppServerClientError.writeTimedOut
            }
            let pointer = baseAddress.advanced(by: offset)
            let count = GrafttyPOSIX.write(fd, pointer, rawBuffer.count - offset)
            if count > 0 {
                offset += count
            } else if count == 0 {
                throw CodexAppServerClientError.writeTimedOut
            } else if errno == EINTR {
                continue
            } else if errno == EAGAIN || errno == EWOULDBLOCK {
                try Self.waitForWritable(fd: fd, deadline: deadline)
            } else if errno == EPIPE {
                throw CodexAppServerClientError.writeFailed("socket closed")
            } else {
                throw CodexAppServerClientError.writeFailed(String(cString: strerror(errno)))
            }
        }
    }

    private static func waitForWritable(fd: Int32, deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CodexAppServerClientError.writeTimedOut
            }
            let timeoutMilliseconds = max(1, Int32((min(remaining, 60) * 1000).rounded(.up)))
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let result = poll(&descriptor, 1, timeoutMilliseconds)
            if result > 0 {
                if descriptor.revents & Int16(POLLOUT) != 0 {
                    return
                }
                throw CodexAppServerClientError.writeFailed("socket is no longer writable")
            }
            if result == 0 {
                continue
            }
            if errno != EINTR {
                throw CodexAppServerClientError.writeFailed(String(cString: strerror(errno)))
            }
        }
    }

    private func waitForReadable(deadline: Date) throws {
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                throw CodexAppServerClientError.timeout
            }
            let timeoutMilliseconds = max(1, Int32((min(remaining, 60) * 1000).rounded(.up)))
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let result = poll(&descriptor, 1, timeoutMilliseconds)
            if result > 0 {
                return
            }
            if result == 0 {
                continue
            }
            if errno != EINTR {
                throw CodexAppServerClientError.readFailed(String(cString: strerror(errno)))
            }
        }
    }

    private static func webSocketKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        arc4random_buf(&bytes, bytes.count)
        return Data(bytes).base64EncodedString()
    }

    private static func bigEndianUInt16(_ bytes: [UInt8]) -> UInt16 {
        (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
    }

    private static func bigEndianUInt64(_ bytes: [UInt8]) -> UInt64 {
        bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    private struct WebSocketFrame {
        let fin: Bool
        let opcode: UInt8
        let payload: [UInt8]
    }
}
