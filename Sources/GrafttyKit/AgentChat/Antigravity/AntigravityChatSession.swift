import Foundation
import GrafttyProtocol

/// Chat for one Antigravity conversation. It joins the `agy` language server
/// as a second client: the terminal keeps running, and Chat follows the same
/// trajectory through `StreamAgentStateUpdates`.
actor AntigravityChatSession: AgentChatBackend {
    private typealias Decoder = AntigravityChatDecoder

    private let conversationID: String
    private let rpc: any AntigravityRPC
    private var feed: AgentChatBroadcaster

    private var trajectoryID: String?
    private var runStatus: String?
    private var steps: [Int: Decoder.Step] = [:]
    /// The row last sent for each step, so unchanged steps are not resent.
    private var rows: [Int: AgentChatItem] = [:]
    /// Open requests by ID, with the step that answers them.
    private var requests: [String: (request: AgentChatPendingRequest, stepIndex: Int, trajectoryID: String)] = [:]
    /// A repeated WAITING update can arrive before the server publishes the settled step.
    private var answering = Set<String>()
    /// Stream messages that arrived before the history loaded.
    private var early: [Data]? = []
    private var streamTask: Task<Void, Never>?
    private var isAdmitting = false

    init(binding: AgentChatBinding, conversationID: String, rpc: any AntigravityRPC) {
        self.conversationID = conversationID
        self.rpc = rpc
        feed = AgentChatBroadcaster(binding: binding)
    }

    var snapshot: AgentChatSnapshot { feed.snapshot }

    func start() async throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "conversationId": conversationID,
            "subscriberId": "graftty-chat-\(UUID().uuidString)",
            "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI",
        ])
        let stream = rpc.stream("StreamAgentStateUpdates", body)
        streamTask = Task { [weak self] in
            do {
                for try await message in stream { await self?.receive(message) }
            } catch {}
            await self?.stop(reason: AgentChatBackendReason.agentExited)
        }
        let reply = try await rpc.call("GetCascadeTrajectorySteps", [
            "cascadeId": conversationID, "trajectoryVerbosity": "CLIENT_TRAJECTORY_VERBOSITY_PROD_UI",
        ])
        let history = Decoder.history(reply)
        if trajectoryID == nil { trajectoryID = history.trajectoryID }
        apply(history.steps)
        let buffered = early ?? []
        early = nil
        buffered.forEach(apply)
        publishTurnState()
    }

    func subscribe(features: AgentChatFeatures) -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>) {
        feed.subscribe(features: features) { [weak self] id in
            Task { await self?.removeSubscriber(id) }
        }
    }

    func subscribe(features: AgentChatFeatures, resume: AgentChatResumeCursor?) -> AgentChatFeed {
        feed.subscribe(features: features, resume: resume) { [weak self] id in
            Task { await self?.removeSubscriber(id) }
        }
    }

    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        if let earlier = feed.rememberedResult(for: submission.submissionID) { return earlier }
        guard !feed.isEnded else { return .rejected(.ended) }
        guard !isAdmitting, feed.snapshot.canStartTurn else { return .rejected(.busy) }
        isAdmitting = true
        defer { isAdmitting = false }
        let result: AgentChatSubmissionResult
        do {
            _ = try await rpc.call("SendUserCascadeMessage", [
                "cascadeId": conversationID,
                "items": [["text": submission.text]],
                "clientMessageId": submission.submissionID,
            ])
            result = .accepted
            // The stream reports the turn shortly; until then a second send is busy.
            if !feed.isEnded, feed.snapshot.turnState == .idle { feed.emit(.turnState(.active)) }
        } catch AntigravityAgentClientError.http {
            // The server answered and refused: nothing was sent. An unreadable
            // reply to an accepted call stays uncertain.
            result = .rejected(.unavailable)
        } catch {
            result = .uncertain
        }
        feed.remember(result, for: submission.submissionID)
        return result
    }

    func answer(requestID: String, decision: AgentChatDecision) async -> Bool {
        guard !feed.isEnded, let open = requests[requestID], open.request.allows(decision),
              let step = steps[open.stepIndex],
              let interaction = Decoder.interaction(stepIndex: open.stepIndex, trajectoryID: open.trajectoryID,
                                                    decision: decision, step: step),
              answering.insert(requestID).inserted else { return false }
        do {
            _ = try await rpc.call("HandleCascadeUserInteraction", [
                "cascadeId": conversationID,
                "interaction": interaction,
            ])
        } catch {
            answering.remove(requestID)
            return false
        }
        if requests[requestID] != nil { feed.emit(.requestResolved(id: requestID)) }
        return true
    }

    func stop(reason: String) async {
        streamTask?.cancel()
        streamTask = nil
        requests = [:]
        feed.finish(reason: reason)
    }

    private func receive(_ message: Data) {
        guard !feed.isEnded else { return }
        if early != nil {
            early?.append(message)
            return
        }
        apply(message)
        publishTurnState()
    }

    private func apply(_ message: Data) {
        let update = Decoder.streamUpdate(message)
        if let id = update.trajectoryID, id != trajectoryID {
            // Step indices are local to a trajectory. Never apply an answer
            // from the previous one to a new step at the same index.
            let firstID = trajectoryID == nil
            trajectoryID = id
            for request in feed.snapshot.requests { feed.emit(.requestResolved(id: request.id)) }
            requests.removeAll()
            answering.removeAll()
            if firstID {
                // A history reply can omit the trajectory ID. Rebind its
                // pending steps when the stream supplies the real ID.
                apply(steps.filter { Decoder.isWaiting($0.value) }.map { ($0.key, $0.value) })
            } else {
                steps.removeAll()
                rows.removeAll()
            }
        }
        if let status = update.runStatus { runStatus = status }
        apply(update.steps)
    }

    private func apply(_ changed: [(index: Int, step: Decoder.Step)]) {
        let trajectory = trajectoryID ?? conversationID
        for (index, step) in changed {
            steps[index] = step
            if let row = Decoder.row(step: step, index: index, trajectoryID: trajectory), row != rows[index] {
                let previous = rows[index]
                rows[index] = row
                if let previous,
                   !previous.isComplete, !row.isComplete,
                   row.id == previous.id, row.turnID == previous.turnID, row.kind == previous.kind,
                   row.detail == previous.detail, row.submissionID == previous.submissionID,
                   row.text.hasPrefix(previous.text), row.text.count > previous.text.count {
                    feed.emit(.textDelta(
                        itemID: row.id, turnID: row.turnID, kind: row.kind,
                        delta: String(row.text.dropFirst(previous.text.count))
                    ))
                } else {
                    feed.emit(.item(row))
                }
            }
            let id = Decoder.itemID(trajectoryID: trajectory, index: index)
            if let request = Decoder.request(step: step, index: index, trajectoryID: trajectory) {
                if answering.contains(id) { continue }
                if requests[id]?.request != request, !feed.snapshot.requests.contains(request) {
                    feed.emit(.requestOpened(request))
                }
                requests[id] = (request, index, trajectory)
            } else if requests.removeValue(forKey: id) != nil {
                answering.remove(id)
                if feed.snapshot.requests.contains(where: { $0.id == id }) {
                    feed.emit(.requestResolved(id: id))
                }
            }
        }
    }

    private func publishTurnState() {
        guard !feed.isEnded, let runStatus else { return }
        let state = Decoder.turnState(runStatus: runStatus, steps: steps)
        if state != feed.snapshot.turnState { feed.emit(.turnState(state)) }
    }

    private func removeSubscriber(_ id: UUID) {
        feed.removeSubscriber(id)
    }
}
