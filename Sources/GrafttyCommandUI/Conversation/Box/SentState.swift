import Foundation
import GrafttyProtocol
import Observation

/// What the message box asked of the agent and has no final answer to. The owner keeps it
/// with the conversation's model, so that it is still here after looking at another agent.
@MainActor @Observable
public final class SentState {
    struct Message: Identifiable, Equatable {
        enum Outcome: Equatable {
            case waitingForConnection
            case sending(isSlow: Bool)
            case uncertain
        }

        let id: String
        let draft: ConversationDraft
        let startsNextTurn: Bool
        /// False for a command from a menu, whose words the user did not write.
        let isFromBox: Bool
        var outcome: Outcome
    }

    enum Setting: Hashable { case model, effort, mode }

    private enum Stop {
        case none
        case asked(at: Date, requestID: String?)
        case forcing(at: Date, requestID: String?)
    }

    private struct FailedPlan {
        let requestID: String?
        let isPlanned: Bool
        let reason: String
    }

    private(set) var unsettled: [Message] = []
    private(set) var refusal: String?
    /// What the user picked, until the agent reports its settings again.
    private(set) var choices: [Setting: String] = [:]
    var preparation = WorktreePromptPreparation()
    private var stop = Stop.none
    private var failedPlan: FailedPlan?
    @ObservationIgnored private var planning: UUID?
    @ObservationIgnored private var choosing: [Setting: UUID] = [:]
    @ObservationIgnored private var lastDelivery: Task<Void, Never>?
    /// What refusals have put at the beginning of the draft, so that the next one goes after it.
    @ObservationIgnored private var putBack = ConversationDraft()

    private static let slow = Duration.milliseconds(500)

    public init() {}

    // MARK: Messages

    func canSend(_ model: ConversationModel) -> Bool {
        model.connection != .olderHost && model.draft.hasContent && !preparation.isLoading
    }

    func send(in model: ConversationModel, afterThisTurn: Bool = false) {
        guard canSend(model) else { return }
        let draft = model.draft
        model.draft = .init()
        putBack = .init()
        preparation = .init()
        send(draft, in: model, afterThisTurn: afterThisTurn, isFromBox: true)
    }

    func send(_ command: AgentChatCommand, in model: ConversationModel) {
        send(.init(text: command.invocation), in: model, afterThisTurn: false, isFromBox: false)
    }

    private func send(_ draft: ConversationDraft, in model: ConversationModel, afterThisTurn: Bool, isFromBox: Bool) {
        model.follow = .latest
        refusal = nil
        let isWatching = unsettled.contains { $0.outcome == .waitingForConnection }
        unsettled.append(.init(id: Self.newID(), draft: draft, startsNextTurn: afterThisTurn, isFromBox: isFromBox, outcome: .waitingForConnection))
        if model.connection == .live { deliverWaiting(in: model) } else if !isWatching { deliverWhenConnected(model) }
    }

    /// Claude writes the IDs of its messages in lower case.
    private static func newID() -> String { UUID().uuidString.lowercased() }

    func takeBack(_ id: String, in model: ConversationModel) {
        guard let message = unsettled.first(where: { $0.id == id }), message.outcome == .waitingForConnection else { return }
        settle(id, nil)
        if message.isFromBox { model.draft = message.draft.followed(by: model.draft) }
    }

    /// The user has seen that it may not have arrived.
    func dismiss(_ id: String) {
        guard unsettled.first(where: { $0.id == id })?.outcome == .uncertain else { return }
        settle(id, nil)
    }

    /// Without a view, because the user may look at another agent when the connection comes back.
    private func deliverWhenConnected(_ model: ConversationModel) {
        guard unsettled.contains(where: { $0.outcome == .waitingForConnection }) else { return }
        let connection = withObservationTracking { model.connection } onChange: { [weak self, weak model] in
            Task { @MainActor in if let self, let model { self.deliverWhenConnected(model) } }
        }
        if connection == .live { deliverWaiting(in: model) }
    }

    private func deliverWaiting(in model: ConversationModel) {
        for index in unsettled.indices where unsettled[index].outcome == .waitingForConnection {
            unsettled[index].outcome = .sending(isSlow: false)
            deliver(unsettled[index], in: model)
        }
    }

    /// The host never delivers an ID that it knows, so this is a new message, which can arrive twice.
    func sendAgain(_ id: String, in model: ConversationModel) {
        guard let index = unsettled.firstIndex(where: { $0.id == id }), unsettled[index].outcome == .uncertain else { return }
        let old = unsettled[index]
        unsettled[index] = .init(id: Self.newID(), draft: old.draft, startsNextTurn: old.startsNextTurn, isFromBox: old.isFromBox, outcome: .waitingForConnection)
        deliverWhenConnected(model)
    }

    private func deliver(_ message: Message, in model: ConversationModel) {
        let slowly = Task {
            try await Task.sleep(for: Self.slow)
            // The answer can come between the end of the sleep and this line.
            try Task.checkCancellation()
            settle(message.id, .sending(isSlow: true))
        }
        let previous = lastDelivery
        lastDelivery = Task {
            await previous?.value
            guard model.connection == .live else {
                slowly.cancel()
                settle(message.id, .waitingForConnection)
                deliverWhenConnected(model)
                return
            }
            let draft = message.draft
            let outcome = await model.perform(.send(id: message.id, text: draft.text, files: draft.files, images: draft.images, afterThisTurn: message.startsNextTurn))
            slowly.cancel()
            switch outcome {
            case .accepted, .alreadyAnswered: settle(message.id, nil)
            case .uncertain, .unknown: settle(message.id, model.view.shows(message.id) ? nil : .uncertain)
            case .refused(let reason):
                settle(message.id, nil)
                if message.isFromBox { putBack(draft, in: model) }
                refusal = reason
            }
        }
    }

    private func putBack(_ draft: ConversationDraft, in model: ConversationModel) {
        let written = model.draft.rest(after: putBack)
        putBack = written == nil ? draft : putBack.followed(by: draft)
        model.draft = putBack.followed(by: written ?? model.draft)
    }

    private func settle(_ id: String, _ outcome: Message.Outcome?) {
        guard let index = unsettled.firstIndex(where: { $0.id == id }) else { return }
        if let outcome { unsettled[index].outcome = outcome } else { unsettled.remove(at: index) }
    }

    /// Those that the conversation does not show, and so says nothing about.
    func missing(from view: ConversationView) -> [Message] {
        unsettled.filter { !view.shows($0.id) }
    }

    /// The conversation says what became of them, and may later drop them from a page.
    func settleShown(in view: ConversationView) {
        unsettled.removeAll { $0.outcome == .uncertain && view.shows($0.id) }
    }

    func attachingFailed(_ reason: String) { refusal = reason }

    // MARK: Stopping

    var isForcing: Bool { if case .forcing = stop { true } else { false } }

    /// Nil when that was another request.
    func stopRequestedAt(in view: ConversationView) -> Date? {
        switch stop {
        case .asked(let at, let requestID), .forcing(let at, let requestID): requestID == view.runningRequestID ? at : nil
        case .none: nil
        }
    }

    func stop(_ model: ConversationModel, at date: Date = Date()) {
        guard stopRequestedAt(in: model.view) == nil else { return }
        let requestID = model.view.runningRequestID
        stop = .asked(at: date, requestID: requestID)
        refusal = nil
        Task { if let reason = Self.refusal(await model.perform(.stop)) { stopFailed(reason, of: requestID, in: model.view) } }
    }

    func forceStop(_ model: ConversationModel) {
        guard case .asked(let at, let requestID) = stop else { return }
        stop = .forcing(at: at, requestID: requestID)
        Task {
            if let reason = Self.refusal(await model.perform(.forceStop)) {
                stopFailed(reason, of: requestID, in: model.view)
            } else if case .forcing(_, requestID) = stop {
                stop = .asked(at: at, requestID: requestID)
            }
        }
    }

    func workEnded() { stop = .none }

    /// A refusal that comes after its request has ended is no error.
    private func stopFailed(_ reason: String, of requestID: String?, in view: ConversationView) {
        guard stopRequestedAt(in: view) != nil, requestID == view.runningRequestID else { return }
        stop = .none
        refusal = reason
    }

    private static func refusal(_ outcome: ConversationOutcome) -> String? { if case .refused(let reason) = outcome { reason } else { nil } }

    // MARK: Settings

    func choose(_ setting: Setting, _ value: String, in model: ConversationModel) {
        let attempt = UUID()
        choices[setting] = value
        choosing[setting] = attempt
        refusal = nil
        Task {
            let command: ConversationCommand = switch setting {
            case .model: .setModel(value)
            case .effort: .setEffort(value)
            case .mode: .setMode(value)
            }
            let outcome = await model.perform(command)
            guard choosing[setting] == attempt else { return }
            choosing[setting] = nil
            if let trouble = Self.trouble(outcome) {
                choices[setting] = nil
                refusal = trouble
            } else if model.view.settings.value(of: setting) == value {
                choices[setting] = nil
            }
        }
    }

    func continueAfterLimit(_ isPlanned: Bool, in model: ConversationModel) {
        let attempt = UUID(), requestID = model.view.requests.last?.id
        planning = attempt
        failedPlan = nil
        refusal = nil
        Task {
            let outcome = await model.perform(.continueAfterLimit(isPlanned))
            guard planning == attempt, let reason = Self.trouble(outcome) else { return }
            failedPlan = .init(requestID: requestID, isPlanned: isPlanned, reason: reason)
        }
    }

    /// Nil when the agent reports what was asked for, or when that was about another request.
    func planRefusal(in view: ConversationView) -> String? {
        guard let failedPlan, failedPlan.requestID == view.requests.last?.id, failedPlan.isPlanned != (view.settings.continuesAt != nil) else { return nil }
        return failedPlan.reason
    }

    private static func trouble(_ outcome: ConversationOutcome) -> String? {
        switch outcome {
        case .accepted: nil
        case .refused(let reason): reason
        case .uncertain, .alreadyAnswered, .unknown: "It’s not known whether that worked."
        }
    }

    func settingsChanged() { choices = choices.filter { choosing[$0.key] != nil } }
}

extension ConversationSettings {
    func value(of setting: SentState.Setting) -> String? {
        switch setting {
        case .model: model
        case .effort: effort
        case .mode: mode
        }
    }
}

private extension ConversationView {
    /// Nil when no request shows the running turn.
    var runningRequestID: String? { requests.last { $0.state == .working || $0.state == .needsYou }?.id }

    func shows(_ messageID: String) -> Bool {
        requests.reversed().contains { request in
            request.rows.contains { row in
                guard case .message(let record) = row.content, case .message(let message) = record.body else { return false }
                return record.id == messageID || message.submissionID == messageID
            }
        }
    }
}
