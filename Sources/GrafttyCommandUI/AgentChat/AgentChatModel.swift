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
    public private(set) var isInterrupting = false
    private var editingQueue = false
    public var draft = "" {
        didSet {
            if !isFollowingTerminal, !draft.utf8.elementsEqual(oldValue.utf8) {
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

    /// The mirrored terminal draft the composer started from. A send carries
    /// it, so the host can refuse if the terminal's box changed since.
    private var mirroredBase: String?
    /// The conversation lives in a terminal whose input box Chat mirrors.
    private var mirrorsTerminal = false
    /// Retained across Chat ↔ Terminal switches and brief disconnects so
    /// re-entering Chat can request delta resume via `sinceSequence` + `binding`.
    private var resumeSnapshot: AgentChatSnapshot?
    private var isFollowingTerminal = false

    public init() {}

    /// AGENT-6.233: the user edited the composer and the terminal's draft
    /// has since moved away from the text the edit started from.
    public var terminalDraftDiverged: Bool {
        guard let mirrored = snapshot?.terminalDraft else { return false }
        return mirrored != (mirroredBase ?? "")
    }

    public var slashMatches: [AgentChatCommand] {
        AgentChatSlashQuery(draft: draft, commands: snapshot?.commands ?? [])?.matches ?? []
    }

    public var canSend: Bool {
        guard let snapshot, snapshot.endedReason == nil, !isSending else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var isTurnActive: Bool { snapshot?.turnState == .active }
    public var supportsSteering: Bool { snapshot?.queuedMessages != nil }
    public var queuedMessages: [AgentChatQueuedMessage] { snapshot?.queuedMessages ?? [] }
    var canEditQueued: Bool { !isSending && !editingQueue }
    var canRecallQueued: Bool { draft.isEmpty && canEditQueued }

    /// Attaches and follows the conversation until the view goes away or the
    /// conversation ends. Re-entering Chat after switching to Terminal sends
    /// `sinceSequence` + `binding` so the host replays only missed updates.
    public func run(_ connection: AgentChatConnection) async {
        self.connection = connection
        let priorSnapshot = snapshot ?? resumeSnapshot
        let cursor: AgentChatResumeCursor? = if let priorSnapshot, let token = priorSnapshot.sessionToken {
            AgentChatResumeCursor(
                binding: priorSnapshot.binding,
                sinceSequence: priorSnapshot.sequence,
                sessionToken: token,
                supportsSteering: priorSnapshot.queuedMessages != nil
            )
        } else {
            nil
        }
        var feed = await connection.openResuming(cursor)
        // The view left while Chat was attaching. This answer is not for it.
        guard !Task.isCancelled else { return }
        // Defensive fallback if host resumed without a matching local base/session.
        if case .resumed(let binding, _, _, _, let token) = feed,
           priorSnapshot?.binding != binding || priorSnapshot?.sessionToken == nil || priorSnapshot?.sessionToken != token {
            feed = await connection.openResuming(nil)
            guard !Task.isCancelled else { return }
        }
        switch feed {
        case .unavailable(let reason):
            snapshot = nil
            unavailable = reason
        case .attached(let initial, let updates):
            unavailable = nil
            var transcript = AgentChatTranscript(snapshot: initial)
            snapshot = initial
            resumeSnapshot = initial
            if let pendingSend, pendingSend.binding != initial.binding {
                self.pendingSend = nil
                if notice == Self.uncertainNotice { notice = nil }
            }
            observeUserRows(in: initial)
            followTerminalDraft()
            await consume(updates, into: &transcript)
        case .resumed(let binding, let resumedSequence, let missed, let updates, let token):
            guard var base = priorSnapshot,
                  base.binding == binding,
                  let priorToken = base.sessionToken,
                  priorToken == token else {
                snapshot = nil
                unavailable = "Chat could not resume this conversation."
                return
            }
            base.sessionToken = token
            unavailable = nil
            var transcript = AgentChatTranscript(snapshot: base)
            for update in missed {
                _ = transcript.apply(update)
            }
            transcript.advanceSequence(to: resumedSequence)
            snapshot = transcript.snapshot
            resumeSnapshot = transcript.snapshot
            observeUserRows(in: transcript.snapshot)
            followTerminalDraft()
            await consume(updates, into: &transcript)
        }
    }

    private func consume(
        _ updates: AsyncStream<AgentChatUpdate>,
        into transcript: inout AgentChatTranscript
    ) async {
        for await update in updates {
            if Task.isCancelled { return }
            if transcript.apply(update) {
                snapshot = transcript.snapshot
                resumeSnapshot = transcript.snapshot
                if case .terminalDraft = update.event { followTerminalDraft() }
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

    /// Puts the command in the draft. Nothing is sent until the user sends it.
    public func choose(_ command: AgentChatCommand) {
        draft = AgentChatSlashQuery.draft(choosing: command)
        isBrowsingCommands = false
    }

    public func send(mode: AgentChatSubmissionMode? = nil) async {
        guard canSend, let connection, let binding = snapshot?.binding else { return }
        let text = draft
        isSending = true
        notice = nil
        replaceDraft("")
        let submission = AgentChatSubmission(
            binding: binding, submissionID: UUID().uuidString, text: text,
            expectedDraft: mirroredBase, mode: mode ?? .steer
        )
        pendingSend = PendingSend(binding: binding, submissionID: submission.submissionID)
        let result = await connection.submit(submission)
        isSending = false
        guard let pendingSend, pendingSend.submissionID == submission.submissionID else { return }
        switch result {
        case .accepted:
            self.pendingSend = nil
            if draft.isEmpty { isDraftExpanded = false }
            // An accepted queue entry may leave the terminal draft in place.
            if snapshot?.terminalDraft != submission.expectedDraft || submission.expectedDraft == "" {
                mirroredBase = nil
                followTerminalDraft()
            }
        case .uncertain:
            if pendingSend.sawEcho {
                finishConfirmedSend(pendingSend)
            } else {
                if !pendingSend.draftWasEdited { replaceDraft(text) }
                if notice == nil { notice = Self.uncertainNotice }
            }
        case .rejected(let reason):
            self.pendingSend = nil
            if !pendingSend.draftWasEdited { replaceDraft(text) }
            notice = rejectionMessage(reason, text: text)
            if reason == .draftChanged {
                // The viewer has now been shown the terminal's draft.
                mirroredBase = snapshot?.terminalDraft
            }
        }
    }

    public func queue() async {
        guard supportsSteering else { return }
        await send(mode: .queue)
    }

    public func cancelQueued(_ id: String) async {
        guard let connection, let binding = snapshot?.binding else { return }
        let accepted = await connection.cancelQueued(binding, id)
        if !accepted, snapshot?.binding == binding {
            notice = "This message could not be removed from the queue."
        }
    }

    public func promoteQueued(_ id: String) async {
        guard let connection, let binding = snapshot?.binding else { return }
        let accepted = await connection.promoteQueued(binding, id)
        if !accepted, snapshot?.binding == binding {
            notice = "This message could not be sent now."
        }
    }

    /// Moves a queued message back to this viewer's composer.
    public func editQueued(_ id: String) async {
        guard canEditQueued, let connection, let binding = snapshot?.binding,
              let message = queuedMessages.first(where: { $0.id == id }) else { return }
        editingQueue = true
        defer { editingQueue = false }
        let accepted = await connection.cancelQueued(binding, id)
        guard snapshot?.binding == binding else { return }
        if accepted {
            // Keep any existing draft, including text typed while the host answered.
            draft = draft.isEmpty ? message.text : "\(message.text)\n\n\(draft)"
        } else {
            notice = "This message could not be moved back to your draft."
        }
    }

    public func interrupt() async {
        guard isTurnActive, !isInterrupting, supportsSteering,
              let connection, let binding = snapshot?.binding else { return }
        isInterrupting = true
        defer { isInterrupting = false }
        let accepted = await connection.interrupt(binding)
        if !accepted, snapshot?.binding == binding, isTurnActive {
            notice = "The agent could not stop this turn."
        }
    }

    private func replaceDraft(_ text: String) {
        isFollowingTerminal = true
        draft = text
        isFollowingTerminal = false
    }

    /// An untouched composer takes the terminal's draft; an edited one keeps
    /// the user's text.
    private func followTerminalDraft() {
        guard let mirrored = snapshot?.terminalDraft else { return }
        mirrorsTerminal = true
        guard !isSending, draft == (mirroredBase ?? "") else { return }
        mirroredBase = mirrored
        guard draft != mirrored else { return }
        replaceDraft(mirrored)
    }

    private func rejectionMessage(_ reason: AgentChatRejection, text: String) -> String {
        if reason == .draftChanged, let terminal = snapshot?.terminalDraft, !terminal.isEmpty {
            // A phone cannot hover for the hint, so name what a resend replaces.
            let shown = terminal.count > 60 ? terminal.prefix(60) + "…" : Substring(terminal)
            return "The terminal now holds “\(shown)”. Send again to replace it."
        }
        guard reason == .unavailable, mirrorsTerminal else { return Self.message(for: reason) }
        let leading = text.drop { $0.isWhitespace }
        if leading.hasPrefix("/") || leading.hasPrefix("!") {
            return "Slash commands and shell mode aren't supported from Chat."
        }
        return "Clear the terminal's draft to send from Chat."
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
        // The terminal's box was emptied to send. The mirror may not show
        // that yet, so rebase without following it.
        mirroredBase = nil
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
