import Foundation
import Observation
import GrafttyProtocol

/// One viewer's Chat for one agent tab. The owner keeps it while the tab shows
/// Terminal, so the draft is still here when the viewer switches back.
@MainActor @Observable
public final class AgentChatModel {
    public private(set) var snapshot: AgentChatSnapshot?
    public private(set) var unavailable: String?
    /// Why the last send or answer did not go through.
    public private(set) var notice: String?
    public private(set) var isSending = false
    public var draft = "" {
        didSet {
            if !draft.utf8.elementsEqual(oldValue.utf8) {
                pendingSend?.draftWasEdited = true
                notice = nil
            }
        }
    }
    /// The draft fills the view for a long message. Kept with the draft, so
    /// it is still expanded when the viewer switches back from Terminal.
    public var isDraftExpanded = false
    /// The agent's command list is open in place of the keyboard.
    public var isBrowsingCommands = false

    /// The connection the current feed came from. Sends and answers go to
    /// it, so they reach the channel this viewer attached through.
    private var connection: AgentChatConnection?
    private static let uncertainNotice = "The agent may have received this message. Check the conversation before sending it again."

    /// Keep the echo across a dropped feed, even if submit is still awaiting its result.
    private struct PendingSend {
        let binding: AgentChatBinding
        let submissionID: String
        var draftWasEdited = false
        var sawEcho = false
    }
    private var pendingSend: PendingSend?

    public init() {}

    public var slashMatches: [AgentChatCommand] {
        AgentChatSlashQuery(draft: draft, commands: snapshot?.commands ?? [])?.matches ?? []
    }

    public var canSend: Bool {
        guard let snapshot, snapshot.endedReason == nil, snapshot.turnState == .idle, !isSending else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Attaches and follows the conversation until the view goes away or the
    /// conversation ends.
    public func run(_ connection: AgentChatConnection) async {
        self.connection = connection
        let feed = await connection.open()
        // The view left while Chat was attaching. This answer is not for it.
        guard !Task.isCancelled else { return }
        switch feed {
        case .unavailable(let reason):
            snapshot = nil
            unavailable = reason
        case .attached(let initial, let updates):
            unavailable = nil
            var transcript = AgentChatTranscript(snapshot: initial)
            snapshot = initial
            if let pendingSend, pendingSend.binding != initial.binding {
                self.pendingSend = nil
                if notice == Self.uncertainNotice { notice = nil }
            }
            observeUserRows(in: initial)
            for await update in updates {
                if Task.isCancelled { return }
                if transcript.apply(update) {
                    snapshot = transcript.snapshot
                    if case .item(let item) = update.event, item.kind == .user,
                       let id = item.submissionID, id == pendingSend?.submissionID {
                        observeUserRows(in: transcript.snapshot)
                    }
                }
            }
            // The feed stopped while the conversation is still going: the
            // link to the host dropped. A stale transcript would look live.
            if !Task.isCancelled, transcript.snapshot.endedReason == nil {
                snapshot = nil
                unavailable = "Chat lost its connection to the agent."
            }
        }
    }

    /// Puts the command in the draft. Nothing is sent until the user sends it.
    public func choose(_ command: AgentChatCommand) {
        draft = AgentChatSlashQuery.draft(choosing: command)
        isBrowsingCommands = false
    }

    public func send() async {
        guard canSend, let connection, let binding = snapshot?.binding else { return }
        let text = draft
        isSending = true
        notice = nil
        let submission = AgentChatSubmission(binding: binding, submissionID: UUID().uuidString, text: text)
        pendingSend = PendingSend(binding: binding, submissionID: submission.submissionID)
        let result = await connection.submit(submission)
        isSending = false
        guard let pendingSend else { return } // Chat attached to a different conversation.
        switch result {
        case .accepted:
            self.pendingSend = nil
            // Only the text that was sent is cleared; later typing stays.
            if draft.hasPrefix(text) { draft.removeFirst(text.count) }
            if draft.isEmpty { isDraftExpanded = false }
            notice = nil
        case .uncertain:
            if pendingSend.sawEcho {
                finishConfirmedSend(pendingSend)
            } else if notice == nil {
                notice = Self.uncertainNotice
            }
        case .rejected(let reason):
            self.pendingSend = nil
            notice = Self.message(for: reason)
        }
    }

    private func observeUserRows(in snapshot: AgentChatSnapshot) {
        guard let pendingSend, pendingSend.binding == snapshot.binding,
              snapshot.items.contains(where: { $0.kind == .user && $0.submissionID == pendingSend.submissionID })
        else { return }
        if isSending {
            self.pendingSend?.sawEcho = true
        } else {
            finishConfirmedSend(pendingSend)
        }
    }

    private func finishConfirmedSend(_ send: PendingSend) {
        pendingSend = nil
        // Clearing a confirmed draft must not dismiss a newer answer error.
        let remainingNotice = notice == Self.uncertainNotice ? nil : notice
        if !send.draftWasEdited {
            draft = ""
            isDraftExpanded = false
        }
        notice = remainingNotice
    }

    public func answer(_ request: AgentChatPendingRequest, _ decision: AgentChatDecision) async {
        guard let connection, let binding = snapshot?.binding else { return }
        if await connection.answer(binding, request.id, decision) {
            notice = nil
        } else {
            notice = "That request was already answered, or this device is not in control."
        }
    }

    private static func message(for reason: AgentChatRejection) -> String {
        switch reason {
        case .busy: "The agent is working. Send this when the turn finishes."
        case .ended: "This conversation has ended."
        case .staleBinding: "The agent moved to another conversation. Reopen Chat to continue."
        case .notController: "This device does not currently have control to send."
        case .unavailable: "The agent could not be reached. Your message was not sent."
        case .draftChanged: "The terminal draft changed. Review and send again."
        }
    }
}
