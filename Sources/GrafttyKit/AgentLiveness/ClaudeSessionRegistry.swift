import Foundation
import Observation
#if canImport(os)
import os
#endif

/// Polls `claude agents --json` (+ a batched `ps eww` to recover each
/// session's inherited `ZMX_SESSION`) and merges provider hook activity
/// for Codex and Claude into per-pane busy/idle state.
/// Read-only with respect to Claude Code.
@MainActor
@Observable
public final class ClaudeSessionRegistry {
    public private(set) var livenessBySession: [String: AgentLiveness] = [:]
    @ObservationIgnored private var polledLiveness: [String: AgentLiveness] = [:]
    @ObservationIgnored private var additionalStates: [String: [String: AgentLiveness]] = [:]
    @ObservationIgnored private var hookLiveness: [String: [String: AgentLiveness]] = [:]
    @ObservationIgnored private var hookTimes: [String: [String: Date]] = [:]
    /// Hook keys per pane whose main thread stopped while background subagents work (AGENT-2.12).
    @ObservationIgnored private var subagentWaits: [String: Set<String>] = [:]
    @ObservationIgnored private var paneClearedAt: [String: Date] = [:]

    @ObservationIgnored private let executor: CLIExecutor
    @ObservationIgnored private let claudePath: String
    @ObservationIgnored let sessionsDirectory: URL
    @ObservationIgnored private let additionalLiveness: @Sendable () async -> [String: [String: AgentLiveness]]
    @ObservationIgnored private var ticker: PollingTickerLike?
    @ObservationIgnored internal var generation = 0
    /// Tests replace this to see where parsing runs.
    @ObservationIgnored var parseLiveness: @Sendable (String, String, Set<Int>) -> [String: AgentLiveness] = {
        AgentLivenessParsing.liveness(agentsJSON: $0, psOutput: $1, finishedPIDs: $2)
    }
    @ObservationIgnored private let logger =
        Logger(subsystem: "com.btucker.graftty", category: "ClaudeSessionRegistry")

    public init(executor: CLIExecutor = CLIRunner(), claudePath: String = "claude",
                sessionsDirectory: URL = ClaudePeerSessionRegistry.defaultDirectory(),
                additionalLiveness: @escaping @Sendable () async -> [String: [String: AgentLiveness]] = { [:] }) {
        self.executor = executor
        self.claudePath = claudePath
        self.sessionsDirectory = sessionsDirectory
        self.additionalLiveness = additionalLiveness
    }

    /// Begin polling on the supplied ticker (the app wires the real
    /// `PollingTicker`; tests call `refresh()` directly).
    public func start(ticker: PollingTickerLike) {
        stop()
        self.ticker = ticker
        ticker.start { [weak self] in await self?.refresh() }
    }

    public func stop() { ticker?.stop(); ticker = nil }

    /// One poll cycle. A stuck/superseded poll's late write is dropped via
    /// the generation token. Failure clears the polling result (AGENT-2.3)
    /// while independently observed provider hooks remain available.
    public func refresh() async {
        generation += 1
        let mine = generation
        let startedAt = Date()
        async let claude = Self.poll(executor: executor, claudePath: claudePath, sessionsDirectory: sessionsDirectory,
                                      parseLiveness: parseLiveness, logger: logger)
        async let additional = additionalLiveness()
        let (map, providerMap) = await (claude, additional)
        guard mine == generation else { return }
        polledLiveness = map
        // AGENT-2.14: Claude runs no Stop hook for an interrupted turn, so its own idle report ends the turn.
        for (pane, state) in map where state == .idle {
            for key in (hookLiveness[pane] ?? [:]).keys
            where key.hasPrefix(TeamHookRuntime.claude.rawValue + ":") && subagentWaits[pane]?.contains(key) != true
                && (hookTimes[pane]?[key] ?? .distantPast) <= startedAt {
                hookLiveness[pane]?[key] = nil
            }
        }
        additionalStates = providerMap
        for (pane, states) in providerMap {
            additionalStates[pane] = states.filter { key, _ in
                (hookTimes[pane]?[key] ?? .distantPast) <= startedAt
            }
            for (key, state) in additionalStates[pane] ?? [:] where state == .idle {
                hookLiveness[pane]?[key] = nil
                hookTimes[pane, default: [:]][key] = startedAt
            }
        }
        publishLiveness()
    }

    /// AGENT-2.12: a Stop with `subagentsRunning` keeps the pane busy; the
    /// subagent's report-back resumes the main thread, whose later Stop ends it.
    public func recordHook(runtime: TeamHookRuntime, event: TeamHookEvent,
                           sessionID: String?, paneSessionName: String,
                           attentionReason: AgentHookAttentionReason?, subagentsRunning: Bool = false,
                           occurredAt: Date = Date()) {
        var state: AgentLiveness
        if attentionReason != nil { state = .idle }
        else {
            switch event {
            case .stop: state = subagentsRunning ? .busy : .idle
            case .sessionStart: state = .idle
            case .userPromptSubmit, .preToolUse, .postToolUse, .postToolUseFailure: state = .busy
            case .permissionRequest: return // Codex may approve this without involving the user.
            }
        }
        let key = runtime.rawValue + ":" + (sessionID ?? "unknown")
        // File events can be drained after newer socket hooks or command exit.
        guard occurredAt > (hookTimes[paneSessionName]?[key] ?? .distantPast),
              occurredAt > (paneClearedAt[paneSessionName] ?? .distantPast) else { return }
        hookTimes[paneSessionName, default: [:]][key] = occurredAt
        additionalStates[paneSessionName]?[key] = nil
        var waits = subagentWaits[paneSessionName] ?? []
        if event == .sessionStart {
            // /clear or /resume replaces a waiting session, whose final Stop
            // can no longer arrive; compacting the waiting session keeps it.
            let superseded = waits.filter { $0 != key && $0.hasPrefix(runtime.rawValue + ":") }
            for stale in superseded { hookLiveness[paneSessionName]?[stale] = nil }
            waits.subtract(superseded)
            if waits.contains(key) { state = .busy }
        }
        if state == .busy, event == .stop || event == .sessionStart { waits.insert(key) } else { waits.remove(key) }
        subagentWaits[paneSessionName] = waits.isEmpty ? nil : waits
        hookLiveness[paneSessionName, default: [:]][key] = state == .busy ? .busy : nil
        publishLiveness()
    }

    /// Both hosts consume the same durable activity, including when provider
    /// hooks cannot connect to the control socket from their sandbox.
    public func recordFileActivity(_ activity: AttentionFileActivityEvent, in appState: AppState) {
        let path: String
        let runtime: TeamHookRuntime
        let event: TeamHookEvent
        let agentID: String?
        let sessionID: String?
        let pane: String?
        let occurredAt: Date
        let attentionReason: AgentHookAttentionReason?
        var toolCall: String?
        var subagentsRunning = false
        switch activity {
        case .progress(let progress):
            guard let hook = progress.hookEvent else { return }
            path = progress.worktree; runtime = progress.runtime; event = hook
            agentID = progress.agentID; sessionID = progress.sessionID
            pane = progress.paneSessionName; occurredAt = progress.progressedAt
            attentionReason = progress.attentionReason; toolCall = progress.toolCall
        case .stop(let stop):
            path = stop.worktree; runtime = stop.runtime; event = .stop
            agentID = stop.agentID; sessionID = stop.sessionID
            pane = stop.paneSessionName; occurredAt = stop.stoppedAt
            attentionReason = nil; subagentsRunning = stop.subagentsRunning == true
        case .recap, .response, .prompt:
            return
        }
        guard let pane, OpenResourceRouting.hasPane(pane, path: path, isPrompt: attentionReason != nil, state: appState)
        else { return }
        if attentionReason == nil, appState.staysWaiting(
            after: event, toolCall: toolCall, subagentsRunning: subagentsRunning, callerAgentID: agentID, runtime: runtime,
            sessionID: sessionID, paneSessionName: pane, at: occurredAt) { return }
        recordHook(runtime: runtime, event: event, sessionID: sessionID ?? agentID, paneSessionName: pane,
                   attentionReason: attentionReason, subagentsRunning: subagentsRunning, occurredAt: occurredAt)
    }

    public func removePane(_ sessionName: String) {
        generation += 1 // A poll started before command exit must not restore its busy state.
        paneClearedAt[sessionName] = Date()
        hookTimes[sessionName] = nil
        hookLiveness[sessionName] = nil
        subagentWaits[sessionName] = nil
        polledLiveness[sessionName] = nil
        additionalStates[sessionName] = nil
        publishLiveness()
    }

    private func publishLiveness() {
        var merged = polledLiveness
        var states = hookLiveness
        for (pane, observations) in additionalStates {
            states[pane, default: [:]].merge(observations) { _, observed in observed }
        }
        for (pane, agents) in states {
            if agents.values.contains(.busy) { merged[pane] = .busy }
            else if merged[pane] == nil { merged[pane] = .idle }
        }
        if livenessBySession != merged { livenessBySession = merged }
    }

    /// Bounds each poll subprocess. `PollingTicker` awaits every tick before
    /// sleeping, so one wedged `claude`/`ps` would otherwise stall liveness
    /// polling until restart (AGENT-2.6).
    nonisolated static let pollTimeout: Duration = .seconds(5)

    /// Runs off the main actor: `ps` prints each agent's whole environment
    /// and launch prompt, which takes long enough to parse to stall the app.
    @concurrent
    private nonisolated static func poll(
        executor: CLIExecutor, claudePath: String, sessionsDirectory: URL,
        parseLiveness: @Sendable (String, String, Set<Int>) -> [String: AgentLiveness], logger: Logger
    ) async -> [String: AgentLiveness] {
        do {
            let agents = try await executor.capture(
                command: claudePath, args: ["agents", "--json"], at: ".", timeout: pollTimeout)
            guard agents.exitCode == 0 else { return [:] }
            let pids = AgentLivenessParsing.pids(agentsJSON: agents.stdout)
            guard !pids.isEmpty else { return [:] }
            let ps = try await executor.capture(
                command: "ps",
                args: ["eww", "-o", "pid=,command=", "-p", pids.map(String.init).joined(separator: ",")],
                at: ".", timeout: pollTimeout)
            // AGENT-2.13: `claude agents` reports a finished turn as busy while a background
            // shell command runs. The session files tell the two apart.
            let finished = await OffMainIO.run {
                Set(pids.filter { pid in
                    Int32(exactly: pid).flatMap { ClaudeSessionStatus.read(pid: $0, in: sessionsDirectory) }?.status == .idle
                })
            }
            return parseLiveness(agents.stdout, ps.stdout, finished)
        } catch {
            logger.debug("claude agents poll failed: \(String(describing: error))")
            return [:]
        }
    }
}
