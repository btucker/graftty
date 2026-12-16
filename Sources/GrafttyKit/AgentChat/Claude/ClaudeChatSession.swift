import Foundation
import GrafttyProtocol

/// Where a Claude tab's conversation lives.
public struct ClaudeChatTarget: Sendable, Equatable {
    public let sessionID: String
    public let transcriptURL: URL
    /// `~/.claude/sessions`, holding `<pid>.json`.
    public let sessionsDirectory: URL
    public let paneSessionName: String
    public let pid: Int32

    public init(sessionID: String, transcriptURL: URL, sessionsDirectory: URL, paneSessionName: String, pid: Int32) {
        self.sessionID = sessionID
        self.transcriptURL = transcriptURL
        self.sessionsDirectory = sessionsDirectory
        self.paneSessionName = paneSessionName
        self.pid = pid
    }
}

enum ClaudeChatError: Error {
    /// The session file is missing, or names another conversation.
    case notRunning
}

/// Chat attached to a live Claude Code TUI. The terminal stays in charge:
/// Chat reads the transcript and the session file, answers permissions
/// through the hook registry, and types into the pane's input box.
actor ClaudeChatSession: AgentChatBackend {
    static let clearKeys = "\u{05}\u{15}\u{7F}"
    static let clearPasses = 8
    static let confirmAttempts = 30
    /// Reads of the box, 100 ms apart, for a paste to render.
    static let pasteAttempts = 6
    /// Consecutive unreadable session files that end Chat while the pid lives.
    static let missedReadLimit = 3
    /// Claude's own suggestions are broader than "this call", so Chat offers
    /// only these.
    static let decisions: [AgentChatDecision] = [.accept, .decline]

    private let target: ClaudeChatTarget
    private let pane: ClaudePaneIO
    private let registry: ClaudeChatPermissionRegistry
    private let tickInterval: Duration?
    private let sleep: @Sendable (Duration) async -> Void
    private let readStatus: @Sendable () -> ClaudeSessionStatus?
    private let isAlive: @Sendable (Int32) -> Bool

    private var feed: AgentChatBroadcaster
    private var decoder = ClaudeTranscriptDecoder()
    private let tail: ClaudeTranscriptTail
    private var status: ClaudeSessionStatus.Status = .unknown
    /// The submission whose prompt Claude has not recorded yet.
    private var attribution: String?
    private var isSubmitting = false
    private var missedReads = 0
    private var tickTask: Task<Void, Never>?

    init(
        binding: AgentChatBinding, target: ClaudeChatTarget, pane: ClaudePaneIO,
        registry: ClaudeChatPermissionRegistry, tickInterval: Duration? = .seconds(1),
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        readStatus: (@Sendable () -> ClaudeSessionStatus?)? = nil,
        isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }
    ) {
        self.target = target
        self.pane = pane
        self.registry = registry
        self.tickInterval = tickInterval
        self.sleep = sleep
        self.readStatus = readStatus ?? { ClaudeSessionStatus.read(pid: target.pid, in: target.sessionsDirectory) }
        self.isAlive = isAlive
        feed = AgentChatBroadcaster(binding: binding)
        tail = ClaudeTranscriptTail(url: target.transcriptURL)
    }

    var snapshot: AgentChatSnapshot { feed.snapshot }

    func start() async throws {
        guard let current = currentStatus(), current.sessionID == target.sessionID else {
            throw ClaudeChatError.notRunning
        }
        try readTranscript()
        await apply(current)
        guard let tickInterval else { return }
        let sleep = sleep
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                await sleep(tickInterval)
                guard let self else { return }
                await self.tick()
            }
        }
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

    /// One pass: new transcript rows, the session status, requests, and the
    /// mirrored draft.
    func tick() async {
        guard !feed.isEnded else { return }
        try? readTranscript()
        guard let current = currentStatus() else {
            // Claude rewrites its session file in place, so one read can fail.
            missedReads += 1
            if missedReads >= Self.missedReadLimit || !isAlive(target.pid) {
                await stop(reason: AgentChatBackendReason.agentExited)
            }
            return
        }
        missedReads = 0
        guard current.sessionID == target.sessionID else {
            return await stop(reason: AgentChatBackendReason.conversationChanged)
        }
        await apply(current)
        await mirror()
    }

    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        if let earlier = feed.rememberedResult(for: submission.submissionID) { return earlier }
        guard !feed.isEnded else { return .rejected(.ended) }
        guard !isSubmitting else { return .rejected(.busy) }
        isSubmitting = true
        let result = await type(submission)
        isSubmitting = false
        // A rejection typed nothing, so the same submission may be retried.
        if case .rejected = result {} else { feed.remember(result, for: submission.submissionID) }
        return result
    }

    func answer(requestID: String, decision: AgentChatDecision) async -> Bool {
        guard !feed.isEnded,
              feed.snapshot.requests.first(where: { $0.id == requestID })?.allows(decision) == true,
              await registry.decide(requestID: requestID, decision: decision) else { return false }
        if feed.snapshot.requests.contains(where: { $0.id == requestID }) { feed.emit(.requestResolved(id: requestID)) }
        return true
    }

    func stop(reason: String) async {
        tickTask?.cancel()
        tickTask = nil
        feed.finish(reason: reason)
    }

    // MARK: - Sends

    /// AGENT-6.232: clear the box, paste, then Return as its own write.
    private func type(_ submission: AgentChatSubmission) async -> AgentChatSubmissionResult {
        guard currentStatus()?.status == .idle else { return .rejected(.busy) }
        let leading = submission.text.drop { $0.isWhitespace }
        if leading.hasPrefix("/") || leading.hasPrefix("!") { return .rejected(.unavailable) }
        let text = Self.pasteable(submission.text)

        guard let draft = await readDraft() else { return .rejected(.unavailable) }
        guard draft == (submission.expectedDraft ?? "") else {
            if draft != feed.snapshot.terminalDraft { feed.emit(.terminalDraft(draft)) }
            return .rejected(.draftChanged)
        }
        if !draft.isEmpty {
            var cleared = false
            for _ in 0..<Self.clearPasses {
                do { try await pane.send(Self.clearKeys) } catch { return .rejected(.unavailable) }
                await sleep(.milliseconds(100))
                guard currentStatus()?.status == .idle else { return .rejected(.busy) }
                if await readDraft() == "" {
                    cleared = true
                    break
                }
            }
            guard cleared else { return .rejected(.unavailable) }
        }

        attribution = submission.submissionID
        do {
            try await pane.send("\u{1B}[200~" + text + "\u{1B}[201~")
        } catch {
            attribution = nil
            return .uncertain
        }
        await sleep(.milliseconds(150))
        // AGENT-6.238: Return submits the whole box, so it must hold the paste alone.
        guard await pasteLanded(text) else {
            // Chat did not press Return, so a prompt sent later from the terminal is not this one.
            attribution = nil
            return .uncertain
        }
        do { try await pane.send("\r") } catch { return .uncertain }

        for _ in 0..<Self.confirmAttempts {
            await sleep(.milliseconds(100))
            try? readTranscript()
            guard let current = currentStatus(), current.status != .idle else { continue }
            var confirmed = attribution == nil
            if !confirmed { confirmed = await readDraft() == "" }
            if confirmed {
                if !feed.isEnded, feed.snapshot.turnState == .idle { feed.emit(.turnState(.active)) }
                // Mirroring pauses until the turn ends; the box Claude submitted is empty.
                if !feed.isEnded, feed.snapshot.terminalDraft != "" { feed.emit(.terminalDraft("")) }
                return .accepted
            }
        }
        return .uncertain
    }

    /// Waits for the box to show `text`, or Claude's token for a long paste.
    /// Anything else means someone else's keys are in the box too. Claude
    /// re-wraps lines, breaks long tokens and draws tabs as spaces, so the
    /// comparison ignores whitespace.
    private func pasteLanded(_ text: String) async -> Bool {
        let text = Self.ignoringWhitespace(text)
        for attempt in 0..<Self.pasteAttempts {
            if attempt > 0 { await sleep(.milliseconds(100)) }
            guard let vt = try? await pane.readScreen() else { return false }
            switch ClaudeInputBoxParser.parse(vt: vt) {
            case .opaque(let shown): return ClaudeInputBoxParser.isPastedTextToken(shown)
            case .draft(let shown):
                let shown = Self.ignoringWhitespace(shown)
                if shown == text { return true }
                // Still rendering; anything else is someone else's keys.
                guard text.hasPrefix(shown) else { return false }
            case .empty, .unreadable: continue
            }
        }
        return false
    }

    static func ignoringWhitespace(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !$0.properties.isWhitespace }))
    }

    /// The box's text, "" when empty, or nil when Chat cannot read or
    /// reproduce it.
    private func readDraft() async -> String? {
        guard let vt = try? await pane.readScreen() else { return nil }
        return Self.mirrored(ClaudeInputBoxParser.parse(vt: vt))
    }

    /// Drops ESC and other C0 controls except newline and tab, so the text
    /// cannot end the bracketed paste early.
    static func pasteable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || ($0.value >= 0x20 && $0.value != 0x7F)
        }))
    }

    static func mirrored(_ box: ClaudeInputBox) -> String? {
        switch box {
        case .empty: ""
        case .draft(let text): text
        case .unreadable, .opaque: nil
        }
    }

    // MARK: - State

    private func currentStatus() -> ClaudeSessionStatus? {
        readStatus().flatMap { isAlive($0.pid) ? $0 : nil }
    }

    private func readTranscript() throws {
        for line in try tail.readAvailable() {
            for event in decoder.decode(line: line) { emit(event) }
        }
    }

    /// The first new prompt after a paste is the submission's.
    private func emit(_ event: AgentChatEvent) {
        if case .item(let item) = event, item.kind == .user, let submissionID = attribution,
           !feed.snapshot.items.contains(where: { $0.id == item.id }) {
            attribution = nil
            // Return submitted the box with the paste, so it is empty now.
            if feed.snapshot.terminalDraft != "" { feed.emit(.terminalDraft("")) }
            feed.emit(.item(AgentChatItem(
                id: item.id, turnID: item.turnID, kind: item.kind, text: item.text, detail: item.detail,
                submissionID: submissionID, isComplete: item.isComplete
            )))
            return
        }
        feed.emit(event)
    }

    private func apply(_ current: ClaudeSessionStatus) async {
        status = current.status
        var desired: [AgentChatPendingRequest] = []
        if current.status == .waiting {
            desired = await registry.pending(sessionID: target.sessionID).filter(isFromThisPane)
                .map(Self.request(for:))
            // Claude keeps its dialog open until the hook collects Chat's answer.
            if desired.isEmpty, let open = decoder.openToolUses.last,
               await registry.answered(sessionID: target.sessionID).filter(isFromThisPane).isEmpty {
                desired = [Self.terminalRequest(for: open)]
            }
        }
        guard !feed.isEnded else { return }
        if current.turnState != feed.snapshot.turnState { feed.emit(.turnState(current.turnState)) }
        for request in feed.snapshot.requests where !desired.contains(where: { $0.id == request.id }) {
            feed.emit(.requestResolved(id: request.id))
        }
        for request in desired where !feed.snapshot.requests.contains(request) {
            feed.emit(.requestOpened(request))
        }
    }

    /// AGENT-6.231
    private func mirror() async {
        guard feed.hasDraftSubscribers, status == .idle, !isSubmitting else { return }
        guard let vt = try? await pane.readScreen() else { return }
        guard !feed.isEnded, status == .idle, !isSubmitting else { return }
        let value = Self.mirrored(ClaudeInputBoxParser.parse(vt: vt))
        if value != feed.snapshot.terminalDraft { feed.emit(.terminalDraft(value)) }
    }

    /// A resumed conversation can run in two panes under one session ID; a
    /// request belongs to this tab only when its hook ran in this pane.
    private nonisolated func isFromThisPane(_ request: ChatPermissionRequest) -> Bool {
        request.paneSessionName.map { $0 == target.paneSessionName } ?? true
    }

    static func request(for registered: ChatPermissionRequest) -> AgentChatPendingRequest {
        if registered.toolName == "AskUserQuestion", let questions = registered.questions {
            return AgentChatPendingRequest(id: registered.requestID, questions: questions)
        }
        let (kind, summary) = describe(name: registered.toolName, input: registered.toolInput)
        return AgentChatPendingRequest(id: registered.requestID, kind: kind, summary: summary,
                                       canAnswerInChat: true, decisions: decisions)
    }

    /// Something only the terminal can answer: an older hookless session,
    /// a question, or a plan review.
    static func terminalRequest(for open: ClaudeTranscriptDecoder.ToolUse) -> AgentChatPendingRequest {
        let kind: AgentChatPendingRequest.Kind = switch open.name {
        case "Bash": .commandApproval
        case "Edit", "Write", "NotebookEdit", "MultiEdit": .fileChangeApproval
        default: .other
        }
        return AgentChatPendingRequest(id: open.id, kind: kind, summary: open.summary, canAnswerInChat: false)
    }

    private static func describe(name: String, input: [String: String]) -> (AgentChatPendingRequest.Kind, String) {
        let (row, text) = ClaudeTranscriptDecoder.describe(name: name, input: input)
        switch row {
        case .command: return (.commandApproval, text.isEmpty ? "Run a command" : text)
        case .fileChange: return (.fileChangeApproval, text)
        default: return (.other, text)
        }
    }

    private func removeSubscriber(_ id: UUID) {
        feed.removeSubscriber(id)
    }
}
