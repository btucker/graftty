#if os(macOS)
import Foundation
import GrafttyProtocol

struct CloudHistory {
    private var seen = Set<String>()
    /// The run behind each open request. A single session's events name no run.
    private var requests: [String: String] = [:]
    /// The newest run in a timeline. Only its status is the conversation's.
    private var currentRun = ""
    var pending: Set<String> { Set(requests.keys) }
    private(set) var cursor: String?
    private(set) var lastInput: Date?
    private(set) var running = false
    private(set) var ended = false
    /// Why the session last went idle. Nil once it runs again.
    private(set) var stopReason: String?
    /// The calls an idle session waits for.
    private var awaited: [String] = []
    /// Custom tool calls that the user's own program answers.
    private var externalCalls = Set<String>()

    /// The asking event may be older than what was read, but the stop reason isn't.
    var needsApproval: Bool {
        !requests.isEmpty || (stopReason == "requires_action" && (awaited.isEmpty || !awaited.allSatisfy(externalCalls.contains)))
    }

    static func date(_ timestamp: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions.insert(.withFractionalSeconds)
        return format.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp)
    }

    static func needsReply(lastInput: Date, now: Date) -> Bool {
        now.timeIntervalSince(lastInput) >= (6 * 60 - 15) * 60
    }

    mutating func resolve(_ id: String) -> [AgentChatEvent] {
        guard requests.removeValue(forKey: id) != nil else { return [] }
        return [.requestResolved(id: id)]
    }

    private mutating func resolveAll(in run: String, except kept: [String] = []) -> [AgentChatEvent] {
        requests.filter { $0.value == run && !kept.contains($0.key) }.keys.flatMap { resolve($0) }
    }

    mutating func apply(_ event: [String:Any]) -> [AgentChatEvent] {
        guard let id = event["id"] as? String, let type = event["type"] as? String,
              seen.insert(id).inserted else { return [] }
        cursor = id
        let run = event[CloudAgentTimeline.runKey] as? String ?? ""
        let isCurrent = run == currentRun
        if isCurrent, type.hasPrefix("user."), let timestamp = (event["processed_at"] ?? event["created_at"]) as? String {
            lastInput = Self.date(timestamp) ?? lastInput
        }
        func item(_ kind: AgentChatItem.Kind, _ text: String, detail: String? = nil) -> AgentChatEvent {
            .item(.init(id: id, turnID: nil, kind: kind, text: String(text.prefix(32000)),
                        detail: detail.map { String($0.prefix(8000)) }, isComplete: true))
        }
        switch type {
        case CloudAgentTimeline.runStarted:
            currentRun = run
            running = false
            stopReason = nil
            let started = (event["created_at"] as? String).flatMap(Self.date)
            lastInput = started
            return [item(.notice, started.map { "Run started " + $0.formatted(date: .abbreviated, time: .shortened) } ?? "Run started")]
        case CloudAgentTimeline.runGone:
            if isCurrent {
                currentRun = event[CloudAgentTimeline.nextKey] as? String ?? ""
                running = false
                stopReason = nil
                lastInput = nil
            }
            return resolveAll(in: run)
        case CloudAgentTimeline.notice:
            return [item(.notice, event["text"] as? String ?? "")]
        case "user.message", "agent.message":
            let parts = event["content"] as? [[String:Any]] ?? []
            var text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if type == "user.message" {
                let suffix = "\n\n" + CloudPreview.instructions(codex: false)
                if text.hasSuffix(suffix) { text.removeLast(suffix.count) }
                return [item(.user, text.isEmpty ? "Non-text message" : text)]
            }
            var row = AgentChatItem(id: id, turnID: nil, kind: .agent,
                                    text: text.isEmpty ? "Non-text message" : text, isComplete: true)
            CloudPreview.parse(&row)
            row.text = String(row.text.prefix(32000))
            return [.item(row)]
        case "agent.tool_use", "agent.mcp_tool_use":
            let name = event["name"] as? String ?? "Tool"
            let input = event["input"] ?? [:]
            let encoded = try? JSONSerialization.data(withJSONObject: input, options: [.fragmentsAllowed, .sortedKeys])
            let detail = encoded.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            var events = [item(.tool, name, detail: detail)]
            if event["evaluated_permission"] as? String == "ask" {
                requests[id] = run
                events.append(.requestOpened(.init(id: id, kind: .other, summary: name,
                    detail: String(detail.prefix(16000)), canAnswerInChat: true,
                    decisions: detail.count > 16000 ? [.decline] : [.accept,.decline])))
            }
            return events
        case "user.tool_confirmation", "agent.tool_result", "agent.mcp_tool_result":
            return resolve(event["tool_use_id"] as? String ?? event["mcp_tool_use_id"] as? String ?? "")
        case "agent.custom_tool_use":
            if event["evaluated_permission"] as? String != "ask" { externalCalls.insert(id) }
            return [item(.notice, "This custom tool needs an external handler. Open Claude Console to review it.")]
        case "session.status_running", "session.status_rescheduled":
            guard isCurrent else { return [] }
            running = true
            stopReason = nil
            return [.turnState(.active)]
        case "session.status_idle":
            let reason = event["stop_reason"] as? [String:Any]
            var events: [AgentChatEvent] = []
            let stop = reason?["type"] as? String
            if isCurrent {
                running = false
                stopReason = stop
                awaited = reason?["event_ids"] as? [String] ?? []
                events.append(.turnState(.idle))
            }
            if stop == "budget_reached" {
                events.append(item(.notice, "Session budget reached. Review it in Claude Console."))
            }
            if stop == "requires_action" {
                // On reconnect a historical tool use can still say "ask" after
                // its thread has ended. Never offer an obsolete approval.
                if let ids = reason?["event_ids"] as? [String] {
                    events += resolveAll(in: run, except: ids)
                }
            } else {
                events += resolveAll(in: run)
            }
            return events
        case "user.interrupt":
            return [item(.notice, "Interrupt requested.")] + resolveAll(in: run)
        case "session.status_terminated":
            let resolved = resolveAll(in: run)
            if isCurrent { running = false }
            // The end of one run is not the end of its schedule.
            guard run.isEmpty else { return resolved + (isCurrent ? [.turnState(.idle)] : []) }
            ended = true
            return resolved + [.ended(reason: "This cloud session has ended.")]
        case "session.error":
            return [item(.notice, "Claude reported a session error. Check the session in Claude Console.")]
        default: return []
        }
    }
}

/// One feed for all viewers. Poll only while attached. A new viewer catches up
/// from the persisted provider history, even after a Mac restart.
actor CloudChat {
    private var log = CloudHistory()
    private var broadcaster: AgentChatBroadcaster
    private let read: @Sendable (String?) async throws -> [[String:Any]]
    private let send: @Sendable ([String:Any]) async throws -> Void
    private let aws: Bool
    private var warnedAt: Date?
    private var opening: Task<Void,Error>?
    private var polling: Task<Void,Never>?
    private var sending = false
    private var answering = Set<String>()
    private var stopped = false

    init(session: CloudSession, aws: Bool,
         read: @escaping @Sendable (String?) async throws -> [[String:Any]],
         send: @escaping @Sendable ([String:Any]) async throws -> Void) {
        self.aws = aws
        self.read = read
        self.send = send
        broadcaster = AgentChatBroadcaster(binding: session.binding)
    }

    var hasViewers: Bool { broadcaster.hasSubscribers }

    func previews(for id: String) -> [CloudPreviewReference]? {
        guard !stopped else { return nil }
        return broadcaster.snapshot.items.first { $0.id == id }?.cloudPreviews
    }

    nonisolated var connection: AgentChatConnection {
        AgentChatConnection(openResuming: { await self.open($0) },
            submit: { await self.submit($0) },
            answer: { await self.answer(binding: $0, id: $1, decision: $2) })
    }

    private func open(_ cursor: AgentChatResumeCursor?) async -> AgentChatFeed {
        guard !stopped else { return .unavailable("This cloud connection has changed.") }
        let needsSnapshot = polling == nil
        if polling == nil, !log.ended {
            // Fold the backlog before subscribing. This keeps obsolete requests
            // and long bursts of historical updates off the paired channel.
            let initial = opening ?? Task {
                defer { self.opening = nil }
                try await self.refresh()
            }
            opening = initial
            do { try await initial.value }
            catch { return .unavailable("Couldn’t load the session. " + error.localizedDescription) }
            guard !stopped, !Task.isCancelled else { return .unavailable("This cloud connection has changed.") }
            if polling == nil, !log.ended { polling = Task { await self.poll() } }
        }
        return broadcaster.subscribe(features: [], resume: needsSnapshot ? nil : cursor) { [weak self] id in
            Task { await self?.detach(id) }
        }
    }

    private func detach(_ id: UUID) {
        broadcaster.removeSubscriber(id)
        if !broadcaster.hasSubscribers {
            polling?.cancel()
            polling = nil
        }
    }

    func stop() {
        stopped = true
        opening?.cancel()
        polling?.cancel()
        broadcaster.finish(reason: "The host changed this cloud connection. Reopen Chat.")
    }

    private func refresh() async throws {
        let events = try await read(log.cursor)
        // A timeline hands over each event once, so keep them even if the last viewer just left.
        guard !stopped else { throw CancellationError() }
        for event in events {
            for update in log.apply(event) { broadcaster.emit(update) }
            if log.ended {
                broadcaster.finish(reason: "This cloud session has ended.")
                return
            }
        }
        let state: AgentChatTurnState = log.running ? .active : .idle
        if state != broadcaster.snapshot.turnState { broadcaster.emit(.turnState(state)) }
        if aws, log.running, let last = log.lastInput, warnedAt != last,
           CloudHistory.needsReply(lastInput: last, now: Date()) {
            warnedAt = last
            notice("AWS requires a reply after six hours without input. Send a message to continue.")
        }
    }

    private func poll() async {
        var offline = false
        while !Task.isCancelled, !log.ended {
            do {
                try await Task.sleep(for: .seconds(offline ? 15 : log.running ? 2 : 6))
                try await refresh()
                if offline && !log.ended { notice("Cloud session reconnected.") }
                offline = false
            } catch {
                if Task.isCancelled { return }
                if !offline { notice("Couldn’t refresh the session. Retrying. " + error.localizedDescription) }
                offline = true
            }
        }
        // A cancelled task may wake after a new viewer has started another poll.
        if !Task.isCancelled { polling = nil }
    }

    private func notice(_ text: String) {
        broadcaster.emit(.item(.init(id: UUID().uuidString, turnID: nil, kind: .notice, text: text, isComplete: true)))
    }

    func submit(_ turn: AgentChatSubmission) async -> AgentChatSubmissionResult {
        guard !stopped, !log.ended, turn.binding == broadcaster.snapshot.binding else { return .rejected(.staleBinding) }
        if let result = broadcaster.rememberedResult(for: turn.submissionID) { return result }
        guard !sending, broadcaster.snapshot.requests.isEmpty else { return .rejected(.busy) }
        sending = true
        defer { sending = false }
        broadcaster.remember(.uncertain, for: turn.submissionID)
        do {
            try await send(CloudLaunch.message(turn.text))
            broadcaster.remember(.accepted, for: turn.submissionID)
            return .accepted
        } catch let error as CloudClient.EventRejected {
            notice(error.localizedDescription)
            broadcaster.remember(.rejected(.unavailable), for: turn.submissionID)
            return .rejected(.unavailable)
        } catch {
            notice(error.localizedDescription)
            return .uncertain
        }
    }

    private func answer(binding: AgentChatBinding, id: String, decision: AgentChatDecision) async -> Bool {
        guard !stopped, !log.ended, binding == broadcaster.snapshot.binding,
              broadcaster.snapshot.requests.contains(where: { $0.id == id && $0.allows(decision) }),
              answering.insert(id).inserted else { return false }
        defer { answering.remove(id) }
        do {
            try await send(["type":"user.tool_confirmation", "tool_use_id":id, "result":decision == .accept ? "allow" : "deny"])
            for event in log.resolve(id) { broadcaster.emit(event) }
            return true
        } catch { notice(error.localizedDescription); return false }
    }
}
#endif
