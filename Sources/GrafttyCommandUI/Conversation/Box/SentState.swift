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
        var outcome: Outcome
    }

    enum Setting: Hashable { case model, effort, mode }

    private enum Stop {
        case none
        case asked(at: Date, requestID: String?)
        case forcing(at: Date, requestID: String?)
    }

    private(set) var unsettled: [Message] = []
    private(set) var refusal: String?
    /// What the user picked, until the agent reports its settings again.
    private(set) var choices: [Setting: String] = [:]
    var preparation = WorktreePromptPreparation()
    private var stop = Stop.none
    @ObservationIgnored private var choosing: [Setting: UUID] = [:]
    @ObservationIgnored private var lastDelivery: Task<Void, Never>?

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
        send(draft, in: model, afterThisTurn: afterThisTurn)
    }

    func send(_ draft: ConversationDraft, in model: ConversationModel, afterThisTurn: Bool = false) {
        model.follow = .latest
        refusal = nil
        let isWatching = unsettled.contains { $0.outcome == .waitingForConnection }
        // Claude writes the IDs of its messages in lower case.
        unsettled.append(.init(id: UUID().uuidString.lowercased(), draft: draft, startsNextTurn: afterThisTurn, outcome: .waitingForConnection))
        if model.connection == .live { deliverWaiting(in: model) } else if !isWatching { deliverWhenConnected(model) }
    }

    func takeBack(_ id: String, in model: ConversationModel) {
        guard let message = unsettled.first(where: { $0.id == id }), message.outcome == .waitingForConnection else { return }
        settle(id, nil)
        model.draft = message.draft.followed(by: model.draft)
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
            deliver(unsettled[index], in: model, orElse: .waitingForConnection)
        }
    }

    func sendAgain(_ id: String, in model: ConversationModel) {
        guard let index = unsettled.firstIndex(where: { $0.id == id }), unsettled[index].outcome == .uncertain else { return }
        unsettled[index].outcome = .sending(isSlow: false)
        deliver(unsettled[index], in: model, orElse: .uncertain)
    }

    /// `unsent` is what it is again when the connection is gone before its turn comes.
    private func deliver(_ message: Message, in model: ConversationModel, orElse unsent: Message.Outcome) {
        let slowly = Task {
            try await Task.sleep(for: Self.slow)
            settle(message.id, .sending(isSlow: true))
        }
        let previous = lastDelivery
        lastDelivery = Task {
            await previous?.value
            guard model.connection == .live else {
                slowly.cancel()
                settle(message.id, unsent)
                deliverWhenConnected(model)
                return
            }
            let draft = message.draft
            let outcome = await model.perform(.send(id: message.id, text: draft.text, files: draft.files, images: draft.images, afterThisTurn: message.startsNextTurn))
            slowly.cancel()
            switch outcome {
            case .accepted, .alreadyAnswered: settle(message.id, nil)
            case .uncertain, .unknown: settle(message.id, .uncertain)
            case .refused(let reason):
                settle(message.id, nil)
                model.draft = draft.followed(by: model.draft)
                refusal = reason
            }
        }
    }

    private func settle(_ id: String, _ outcome: Message.Outcome?) {
        guard let index = unsettled.firstIndex(where: { $0.id == id }) else { return }
        if let outcome { unsettled[index].outcome = outcome } else { unsettled.remove(at: index) }
    }

    /// Those that the conversation does not show, and so says nothing about.
    func missing(from view: ConversationView) -> [Message] {
        unsettled.filter { !view.shows($0.id) }
    }

    // MARK: Stopping

    var isForcing: Bool { if case .forcing = stop { true } else { false } }

    /// Nil when that was another request.
    func stopRequestedAt(in view: ConversationView) -> Date? {
        switch stop {
        case .asked(let at, let requestID), .forcing(let at, let requestID): requestID == view.startedRequestID ? at : nil
        case .none: nil
        }
    }

    func stop(_ model: ConversationModel, at date: Date = Date()) {
        guard stopRequestedAt(in: model.view) == nil else { return }
        let requestID = model.view.startedRequestID
        stop = .asked(at: date, requestID: requestID)
        refusal = nil
        Task { if let reason = Self.refusal(await model.perform(.stop)) { stopFailed(reason) } }
    }

    func forceStop(_ model: ConversationModel) {
        guard case .asked(let at, let requestID) = stop else { return }
        stop = .forcing(at: at, requestID: requestID)
        Task {
            if let reason = Self.refusal(await model.perform(.forceStop)) { stopFailed(reason) } else if isForcing { stop = .asked(at: at, requestID: requestID) }
        }
    }

    func workEnded() { stop = .none }

    private func stopFailed(_ reason: String) {
        if case .none = stop { return }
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
            switch outcome {
            case .accepted: if model.view.settings.value(of: setting) == value { choices[setting] = nil }
            case .refused(let reason):
                choices[setting] = nil
                refusal = reason
            case .uncertain, .alreadyAnswered, .unknown:
                choices[setting] = nil
                refusal = "It’s not known whether that worked."
            }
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
    /// A message sent after Stop waits behind the request that is stopping.
    var startedRequestID: String? { requests.last { $0.state != .waitingToStart }?.id }

    func shows(_ messageID: String) -> Bool {
        requests.reversed().contains { request in
            request.rows.contains { row in
                guard case .message(let record) = row.content, case .message(let message) = record.body else { return false }
                return record.id == messageID || message.submissionID == messageID
            }
        }
    }
}
