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
    var draftImages: [Data] = [] {
        didSet {
            if let pendingSend, !draftImages.starts(with: pendingSend.images) {
                self.pendingSend?.retainsSentImages = false
            }
        }
    }
    var draftDocuments: [AgentChatDocument] = [] {
        didSet {
            if let pendingSend, !draftDocuments.starts(with: pendingSend.documents) {
                self.pendingSend?.retainsSentDocuments = false
            }
        }
    }
    var hasAttachments: Bool { !draftDocuments.isEmpty || !draftImages.isEmpty }
    var attachmentPreparation = WorktreePromptPreparation()
    /// What closing this Chat would lose.
    var hasUnsentWork: Bool { !draft.isEmpty || hasAttachments || attachmentPreparation.isLoading || isSending }
    public var draft = "" {
        didSet {
            if !isFollowingTerminal, !draft.utf8.elementsEqual(oldValue.utf8) {
                pendingSend?.draftWasEdited = true
                notice = nil
            }
        }
    }
    /// Incremented whenever the viewer submits a message so the transcript
    /// re-pins and scrolls to the latest message.
    public private(set) var scrollToBottomTrigger = 0
    /// The draft fills the view for a long message. Kept with the draft, so
    /// it is still expanded when the viewer switches back from Terminal.
    public var isDraftExpanded = false
    /// The agent's command list is open in place of the keyboard.
    public var isBrowsingCommands = false
    /// The keyboard should move to the composer once it is on screen. Used on
    /// iPad, where showing a Chat does not take the keyboard by itself.
    public var wantsKeyboard = false

    /// The connection the current feed came from. Sends and answers go to
    /// it, so they reach the channel this viewer attached through.
    private var connection: AgentChatConnection?
    private static let uncertainNotice = "The agent may have received this message. Check the conversation before sending it again."

    /// Keep the confirmation across a dropped feed, even if submit is still awaiting its result.
    private struct PendingSend {
        let binding: AgentChatBinding
        let submissionID: String
        let images: [Data]
        let documents: [AgentChatDocument]
        var retainsSentDocuments = true
        var retainsSentImages = true
        var draftWasEdited = false
        var confirmed = false
    }
    private var pendingSend: PendingSend?

    /// The mirrored terminal draft the composer started from. A send carries
    /// it, so the host can refuse if the terminal's box changed since.
    private var mirroredBase: String?
    /// The host can acknowledge a send before broadcasting the emptied terminal box.
    private var awaitingTerminalClear = false
    /// The conversation lives in a terminal whose input box Chat mirrors.
    private var mirrorsTerminal = false
    private var isFollowingTerminal = false

    @ObservationIgnored private var presented: AgentChatPresentation.Transcript?
    @ObservationIgnored lazy var explanations = FiveWhysHistory { [weak self] question in
        // The CLI can answer before the provider finishes the preceding
        // turn. Let it settle without interrupting work or sending a draft.
        for _ in 0..<60 {
            guard let self, let snapshot = self.snapshot, snapshot.binding == question.binding,
                  snapshot.endedReason == nil, let connection = self.connection else { return .unavailable }
            if snapshot.canStartTurn && !self.isSending {
                return await connection.explain(question)
            }
            guard snapshot.requests.isEmpty, snapshot.turnState != .waitingOnRequest else { return .busy }
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return .unavailable }
        }
        return .busy
    }
    let markdown = AgentChatMarkdown.Cache()

    func presentation(worktreePath: String?) -> AgentChatPresentation.Transcript? {
        guard let snapshot else { return nil }
        if let presented, presented.worktreePath == worktreePath, presented.sequence == snapshot.sequence {
            return presented
        }
        let result = AgentChatPresentation.Transcript(snapshot, worktreePath: worktreePath)
        presented = result
        return result
    }

    private let retryDelays: [Duration]
    private(set) var isReconnecting = false

    /// Cloud sessions accept active-turn messages without a shared queue.
    private let allowsSteering: Bool

    public init(
        allowsSteering: Bool = false,
        retryDelays: [Duration] = [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4), .seconds(8)]
    ) {
        self.allowsSteering = allowsSteering
        self.retryDelays = retryDelays
    }

    /// AGENT-6.233: the user edited the composer and the terminal's draft
    /// has since moved away from the text the edit started from.
    public var terminalDraftDiverged: Bool {
        guard let mirrored = snapshot?.terminalDraft else { return false }
        return mirrored != (mirroredBase ?? "")
    }

    public var slashMatches: [AgentChatCommand] {
        AgentChatSlashQuery(draft: draft, commands: snapshot?.commands ?? [])?.matches ?? []
    }

    private var hasSendableDraft: Bool {
        guard let snapshot, snapshot.endedReason == nil, !isSending else { return false }
        guard connection != nil, !attachmentPreparation.isLoading,
              draftImages.isEmpty || snapshot.supportsImages == true,
              draftDocuments.isEmpty || snapshot.supportsDocuments == true else { return false }
        return hasAttachments || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canSend: Bool {
        guard let snapshot, hasSendableDraft else { return false }
        return snapshot.canStartTurn ||
            (isTurnActive && snapshot.requests.isEmpty && (allowsSteering || supportsSteering))
    }
    var canQueue: Bool { hasSendableDraft && supportsSteering }
    public var isTurnActive: Bool { snapshot?.turnState == .active }
    public var supportsSteering: Bool { snapshot?.queuedMessages != nil }
    public var queuedMessages: [AgentChatQueuedMessage] { snapshot?.queuedMessages ?? [] }
    var canEditQueued: Bool { connection != nil && !isSending && !editingQueue }
    var canRecallQueued: Bool { draft.isEmpty && !hasAttachments && canEditQueued }

    func reviewTeamInbox(_ request: CloudTeamRequest) async -> CloudTeamResponse {
        await connection?.teamInbox(request) ?? .unavailable
    }

    public func preparePreview(itemID: String) async throws -> [RemoteOpenOffer] {
        switch await connection?.preview(.prepare(itemID: itemID)) {
        case .offers(let offers) where !offers.isEmpty: return offers
        case .failure(let message): throw PreviewError(message: message)
        default: throw PreviewError(message: "The preview is unavailable. Reopen this cloud chat and try again.")
        }
    }

    public func readPreview(id: UUID, offset: Int) async throws -> Data {
        guard case .chunk(let data) = await connection?.preview(.read(id: id, offset: offset)) else {
            throw PreviewError(message: "The preview download was interrupted. Try again.")
        }
        return data
    }

    private struct PreviewError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Attaches and follows the conversation until the view goes away or the
    /// conversation ends. Re-entering Chat after switching to Terminal sends
    /// `sinceSequence` + `binding` so the host replays only missed updates.
    public func run(_ connection: AgentChatConnection) async {
        await run(connection, onAttach: nil)
    }

    func run(_ connection: AgentChatConnection, onAttach: ((AgentChatSnapshot) -> Void)?) async {
        var retries = retryDelays[...]
        while !Task.isCancelled {
            self.connection = nil
            unavailable = nil
            isReconnecting = snapshot != nil
            let started = ContinuousClock.now
            await attach(connection, onAttach: onAttach)
            guard !Task.isCancelled else { return }
            // A finished cloud feed still serves snapshots and inbox
            // reviews. The ended state continues to block new turns.
            if let snapshot, snapshot.endedReason != nil,
               snapshot.binding.agentID.hasPrefix(CloudSessionInfo.prefix) {
                isReconnecting = false
                return
            }
            self.connection = nil
            guard let snapshot, snapshot.endedReason == nil else {
                isReconnecting = false
                return
            }
            // Bound repeated failures, but give a stable session a fresh retry budget.
            if !isReconnecting, started.duration(to: .now) > .seconds(30) { retries = retryDelays[...] }
            guard let delay = retries.popFirst() else {
                isReconnecting = false
                unavailable = unavailable ?? "Chat lost its connection to the agent."
                return
            }
            isReconnecting = true
            unavailable = nil
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    private func attach(_ connection: AgentChatConnection, onAttach: ((AgentChatSnapshot) -> Void)?) async {
        let priorSnapshot = snapshot
        let cursor: AgentChatResumeCursor? = if let priorSnapshot, let token = priorSnapshot.sessionToken {
            AgentChatResumeCursor(
                binding: priorSnapshot.binding,
                sinceSequence: priorSnapshot.sequence,
                sessionToken: token,
                supportsSteering: priorSnapshot.queuedMessages != nil, supportsImages: priorSnapshot.supportsImages,
                supportsDocuments: priorSnapshot.supportsDocuments, supportsWhy: priorSnapshot.supportsWhy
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
            unavailable = reason
        case .attached(let initial, let updates):
            unavailable = nil
            var transcript = AgentChatTranscript(snapshot: initial)
            markdown.reset()
            presented = nil
            snapshot = initial
            self.connection = connection
            isReconnecting = false
            if let pendingSend, pendingSend.binding != initial.binding {
                self.pendingSend = nil
                if notice == Self.uncertainNotice { notice = nil }
            }
            observeConfirmation(in: initial)
            followTerminalDraft()
            onAttach?(transcript.snapshot)
            await consume(updates, into: &transcript)
        case .resumed(let binding, let resumedSequence, let missed, let updates, let token):
            guard var base = priorSnapshot,
                  base.binding == binding,
                  let priorToken = base.sessionToken,
                  priorToken == token else {
                unavailable = "Chat could not resume this conversation."
                return
            }
            base.sessionToken = token
            unavailable = nil
            var transcript = AgentChatTranscript(snapshot: base)
            for update in missed {
                if transcript.apply(update) { observeConfirmation(in: update.event) }
            }
            transcript.advanceSequence(to: resumedSequence)
            markdown.reset()
            presented = nil
            snapshot = transcript.snapshot
            self.connection = connection
            isReconnecting = false
            followTerminalDraft()
            onAttach?(transcript.snapshot)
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
                markdown.observe(update.event)
                presented = presented?.updating(update, snapshot: transcript.snapshot)
                snapshot = transcript.snapshot
                if case .terminalDraft = update.event { followTerminalDraft() }
                observeConfirmation(in: update.event)
            }
        }
    }

    /// Puts the command in the draft. Nothing is sent until the user sends it.
    public func choose(_ command: AgentChatCommand) {
        draft = AgentChatSlashQuery.draft(choosing: command)
        isBrowsingCommands = false
    }

    public func send(mode: AgentChatSubmissionMode? = nil) async {
        guard mode == .queue ? canQueue : canSend, let connection, let binding = snapshot?.binding else { return }
        let text = draft
        isSending = true
        notice = nil
        scrollToBottomTrigger &+= 1
        replaceDraft("")
        let submission = AgentChatSubmission(
            binding: binding, submissionID: UUID().uuidString, text: text,
            expectedDraft: mirroredBase, mode: supportsSteering ? mode ?? .steer : nil, images: draftImages,
            documents: draftDocuments
        )
        pendingSend = PendingSend(binding: binding, submissionID: submission.submissionID,
                                  images: draftImages, documents: draftDocuments)
        let result = await connection.submit(submission)
        isSending = false
        guard let pendingSend, pendingSend.submissionID == submission.submissionID else { return }
        switch result {
        case .accepted:
            finishConfirmedSend(pendingSend)
        case .uncertain:
            if pendingSend.confirmed {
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
                if !pendingSend.draftWasEdited, text.utf8.elementsEqual((mirroredBase ?? "").utf8) {
                    followTerminalDraft()
                } else {
                    // Keep the viewer's edits against the draft shown in the notice.
                    mirroredBase = snapshot?.terminalDraft
                }
            }
        }
    }

    public func queue() async {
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
        guard !isSending else { return }
        if awaitingTerminalClear, mirrored != mirroredBase {
            awaitingTerminalClear = false
            if mirrored.isEmpty { mirroredBase = "" }
        }
        guard !hasAttachments, draft == (mirroredBase ?? "") else { return }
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

    private func observeConfirmation(in snapshot: AgentChatSnapshot) {
        guard let send = pendingSend, send.binding == snapshot.binding else { return }
        if snapshot.queuedMessages?.contains(where: { $0.id == send.submissionID }) == true ||
            snapshot.items.contains(where: { $0.kind == .user && $0.submissionID == send.submissionID }) {
            confirmPendingSend()
        }
    }

    private func observeConfirmation(in event: AgentChatEvent) {
        guard let send = pendingSend else { return }
        switch event {
        case .item(let item) where item.kind == .user && item.submissionID == send.submissionID:
            confirmPendingSend()
        case .queuedMessages(let messages) where messages.contains(where: { $0.id == send.submissionID }):
            confirmPendingSend()
        default:
            break
        }
    }

    private func confirmPendingSend() {
        guard let send = pendingSend else { return }
        if isSending {
            pendingSend?.confirmed = true
        } else {
            finishConfirmedSend(send)
        }
    }

    private func finishConfirmedSend(_ send: PendingSend) {
        pendingSend = nil
        // Clearing a confirmed draft must not dismiss a newer answer error.
        let remainingNotice = notice == Self.uncertainNotice ? nil : notice
        if !send.draftWasEdited {
            replaceDraft("")
        }
        if send.retainsSentDocuments, !send.documents.isEmpty {
            draftDocuments.removeFirst(send.documents.count)
        }
        if send.retainsSentImages, !send.images.isEmpty {
            draftImages.removeFirst(send.images.count)
        }
        if draft.isEmpty && !hasAttachments { isDraftExpanded = false }
        notice = remainingNotice
        // Queuing can leave the terminal draft in place. Keep the known base
        // until the mirror confirms that an actual send has emptied the box.
        awaitingTerminalClear = mirroredBase?.isEmpty == false && snapshot?.terminalDraft == mirroredBase
        if !awaitingTerminalClear {
            mirroredBase = nil
            followTerminalDraft()
        }
    }

    func answer(_ form: AgentQuestionForm) async {
        guard let snapshot, let connection, snapshot.endedReason == nil,
              snapshot.requests.contains(form.request), form.matches(form.request, in: snapshot) else { return }
        await form.send { decision in
            await connection.answer(snapshot.binding, form.request.id, decision)
        }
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
