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

/// What the session finds out, in order, for the new Chat.
enum ClaudeChatSight: Sendable {
    /// `submissionID` is set when Chat typed the message in this row.
    case row(Data, submissionID: String?)
    /// Claude replaced the transcript, and its rows come again from the first.
    case startedOver
    /// Every row that was there at this status came before it. About one a second is timed, whatever else happens.
    case looked(ClaudeSessionStatus, isTimed: Bool)
    case queued(submissionID: String)
    case delivered(submissionID: String, AgentChatSubmissionResult)
    case ended(reason: String)
    /// Runs once everything before it was handled.
    case reached(@Sendable () -> Void)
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

    private let sights: AsyncStream<ClaudeChatSight>.Continuation?
    private var latestStatus: ClaudeSessionStatus?
    private var recordedSubmissionID: String?

    private var feed: AgentChatBroadcaster
    private var decoder = ClaudeTranscriptDecoder()
    private let tail: ClaudeTranscriptTail
    private var status: ClaudeSessionStatus.Status = .unknown
    /// Prompts sent with Return that Claude has not recorded yet.
    private var awaitingEcho: [(id: String, text: String)] = []
    private var submittingID: String?
    /// Whether Claude's input box can have text of the current submission.
    private var hasTyped = false
    private var isInterrupting = false
    private var isSubmitting: Bool { submittingID != nil || isInterrupting }
    private var missedReads = 0
    private var tickTask: Task<Void, Never>?

    #if canImport(Darwin)
    private var watches: [URL: ClaudeChatFileWatch] = [:]
    private var fileEvents: AsyncStream<Void>.Continuation?
    private var watchTask: Task<Void, Never>?
    static let recoveryInterval: Duration = .seconds(5)
    #else
    static let recoveryInterval: Duration = .seconds(1)
    #endif

    init(
        binding: AgentChatBinding, target: ClaudeChatTarget, pane: ClaudePaneIO,
        registry: ClaudeChatPermissionRegistry, sights: AsyncStream<ClaudeChatSight>.Continuation? = nil,
        tickInterval: Duration? = ClaudeChatSession.recoveryInterval,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        readStatus: (@Sendable () -> ClaudeSessionStatus?)? = nil,
        isAlive: @escaping @Sendable (Int32) -> Bool = { TeamPresenceMonitor.kernelIsAlive($0) }
    ) {
        self.target = target
        self.pane = pane
        self.registry = registry
        self.sights = sights
        self.tickInterval = tickInterval
        self.sleep = sleep
        self.readStatus = readStatus ?? { ClaudeSessionStatus.read(pid: target.pid, in: target.sessionsDirectory) }
        self.isAlive = isAlive
        feed = AgentChatBroadcaster(binding: binding)
        tail = ClaudeTranscriptTail(url: target.transcriptURL)
    }

    var snapshot: AgentChatSnapshot { feed.snapshot }

    func start() async throws {
        #if canImport(Darwin)
        var pendingEvents: AsyncStream<Void>?
        if tickInterval != nil {
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            pendingEvents = events
            fileEvents = continuation
            refreshWatches()
        }
        #endif
        guard let current = currentStatus(), current.sessionID == target.sessionID else {
            throw ClaudeChatError.notRunning
        }
        try readTranscript()
        await apply(current)
        guard !feed.isEnded else { throw ClaudeChatError.notRunning }
        latestStatus = current
        sights?.yield(.looked(current, isTimed: false))
        #if canImport(Darwin)
        if let events = pendingEvents {
            watchTask = Task { [weak self] in
                for await _ in events {
                    guard let self, !Task.isCancelled else { return }
                    await self.refresh(.file)
                }
            }
        }
        #endif
        guard let tickInterval else { return }
        let sleep = sleep
        tickTask = Task { [weak self] in
            var recovery = ContinuousClock.now + tickInterval
            while !Task.isCancelled {
                await sleep(min(tickInterval, .seconds(1)))
                guard let self, !Task.isCancelled else { return }
                if ContinuousClock.now >= recovery {
                    recovery = ContinuousClock.now + tickInterval
                    await self.tick()
                } else {
                    await self.refreshViewerIfNeeded()
                }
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
    #if canImport(Darwin)
    private func refreshWatches() {
        guard let fileEvents else { return }
        for url in [target.transcriptURL, target.sessionsDirectory.appendingPathComponent("\(target.pid).json")] {
            if watches[url]?.follows(url) != true {
                watches[url] = ClaudeChatFileWatch(url: url) { fileEvents.yield(()) }
            }
        }
    }

    #endif

    private struct Refresh: OptionSet {
        let rawValue: UInt8
        static let file = Self(rawValue: 1)
        static let recovery = Self(rawValue: 2)
        static let viewer = Self(rawValue: 4)
    }
    private var refreshing = false
    private var pendingRefresh: Refresh = []

    private func refreshViewerIfNeeded() async {
        if sights != nil { return await refresh([.file, .viewer]) }
        if (feed.hasDraftSubscribers && status == .idle) || status == .waiting {
            await refresh(.viewer)
        }
    }

    func tick() async { await refresh([.file, .recovery, .viewer]) }

    /// Registry and pane reads suspend the actor. Coalesce new requests and finish
    /// one refresh before publishing the next status.
    private func refresh(_ request: Refresh) async {
        pendingRefresh.formUnion(request)
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        while !pendingRefresh.isEmpty && !feed.isEnded {
            let work = pendingRefresh
            pendingRefresh = []
            if work.contains(.file) {
                #if canImport(Darwin)
                refreshWatches()
                #endif
                try? readTranscript()
                await refreshStatus(countMissing: work.contains(.recovery))
                // Claude writes the last rows of a turn before it says that it is idle.
                if sights != nil, !feed.isEnded { try? readTranscript() }
            } else if status == .waiting {
                // The permission hook can register after Claude writes its waiting status.
                await apply(ClaudeSessionStatus(pid: target.pid, sessionID: target.sessionID, status: .waiting))
            }
            if work.contains(.viewer) { await mirror() }
            if let latestStatus, !feed.isEnded { sights?.yield(.looked(latestStatus, isTimed: work.contains(.viewer))) }
        }
    }

    private func refreshStatus(countMissing: Bool) async {
        latestStatus = currentStatus()
        guard let current = latestStatus else {
            // Claude rewrites its session file in place, so one read can fail.
            status = .unknown
            if countMissing { missedReads += 1 }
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
        // The message began a turn, so Claude isn't idle any more.
        if await drainQueue() { latestStatus = currentStatus().flatMap { $0.sessionID == target.sessionID ? $0 : nil } }
    }

    func submit(_ submission: AgentChatSubmission, features: AgentChatFeatures) async -> AgentChatSubmissionResult {
        let id = submission.submissionID
        if let earlier = feed.rememberedResult(for: id) { return earlier }
        guard submittingID != id else { return .rejected(.busy) }
        guard !feed.isEnded else { return .rejected(.ended) }
        guard Self.acceptsPrompt(submission.text) else { return .rejected(.unavailable) }
        guard let current = liveStatus() else { return .rejected(.busy) }
        if (submission.mode == .queue && (current != .idle || !feed.queuedMessages.isEmpty))
            || (submission.mode != nil && (isSubmitting || current == .waiting
                || !feed.snapshot.requests.isEmpty)) {
            return enqueue(submission)
        }
        let result = await send(submission, from: current, fromQueue: false)
        if case .rejected = result {} else { feed.remember(result, for: id) }
        scheduleDrain()
        return result
    }

    private func enqueue(_ submission: AgentChatSubmission) -> AgentChatSubmissionResult {
        guard !feed.isEnded else { return .rejected(.ended) }
        feed.enqueue(submissionID: submission.submissionID, text: submission.text)
        sights?.yield(.queued(submissionID: submission.submissionID))
        return .accepted
    }

    private func send(
        _ submission: AgentChatSubmission, from current: ClaudeSessionStatus.Status?, fromQueue: Bool
    ) async -> AgentChatSubmissionResult {
        guard !feed.isEnded else { return .rejected(.ended) }
        guard !isSubmitting else { return .rejected(.busy) }
        let steering = submission.mode == .steer && current == .busy
        guard current == .idle || steering else { return .rejected(.busy) }
        let inputStatus: ClaudeSessionStatus.Status = steering ? .busy : .idle
        submittingID = submission.submissionID
        defer {
            submittingID = nil
            hasTyped = false
        }
        let draft = await readDraft()
        guard let latest = liveStatus() else { return .rejected(.busy) }
        guard let draft else {
            if fromQueue { return .rejected(.busy) }
            return steering ? enqueue(submission) : .rejected(.unavailable)
        }
        guard latest == inputStatus else {
            if steering && !fromQueue { return enqueue(submission) }
            return .rejected(.busy)
        }
        return await type(submission, draft: draft, inputStatus: inputStatus)
    }

    func cancelQueued(submissionID: String) async -> Bool {
        guard feed.cancelQueued(submissionID: submissionID) else { return false }
        scheduleDrain()
        return true
    }

    func editQueued(submissionID: String, text: String) async -> Bool {
        guard Self.acceptsPrompt(text), feed.editQueued(submissionID: submissionID, text: text) else { return false }
        scheduleDrain()
        return true
    }

    func promoteQueued(submissionID: String, features: AgentChatFeatures) async -> Bool {
        guard !isSubmitting, feed.snapshot.requests.isEmpty,
              let message = feed.claimQueued(submissionID: submissionID) else { return false }
        let result = await deliverQueued(message, steer: true)
        return result == .accepted || result == .uncertain
    }

    func interrupt() async -> Bool {
        guard !isSubmitting, !feed.isEnded, liveStatus() == .busy else { return false }
        isInterrupting = true
        defer {
            isInterrupting = false
            scheduleDrain()
        }
        do {
            // AGENT-6.356: the first Escape only leaves vim's insert mode. An unreadable screen must not block Stop.
            if let screen = try? await pane.readScreen(), ClaudeInputBoxParser.escapeLeavesVimMode(vt: screen) {
                try await pane.send("\u{1B}")
                guard await leftVimMode() else { return false }
            }
            // Meanwhile the turn can end or a dialog can open, and Escape does something else there.
            let current = liveStatus()
            guard current == .busy else { return current == .idle }
            try await pane.send("\u{1B}")
            return true
        } catch {
            return false
        }
    }

    private func leftVimMode() async -> Bool {
        for _ in 0..<Self.pasteAttempts {
            await sleep(.milliseconds(100))
            if let screen = try? await pane.readScreen(), !ClaudeInputBoxParser.escapeLeavesVimMode(vt: screen) { return true }
        }
        return false
    }

    private func scheduleDrain() {
        guard !isSubmitting, feed.canDrainQueue else { return }
        Task { [weak self] in await self?.drainQueue() }
    }

    /// Whether it tried to give Claude a message.
    @discardableResult
    private func drainQueue() async -> Bool {
        guard !isSubmitting, !feed.queuedMessages.isEmpty, status == .idle,
              let message = feed.claimQueued() else { return false }
        _ = await deliverQueued(message, steer: false)
        return true
    }

    private func deliverQueued(_ message: AgentChatQueuedMessage, steer: Bool) async -> AgentChatSubmissionResult {
        let submission = AgentChatSubmission(
            binding: feed.snapshot.binding, submissionID: message.id, text: message.text,
            mode: steer ? .steer : nil
        )
        let result = await send(submission, from: liveStatus(), fromQueue: true)
        feed.releaseQueued(message.id, result: result)
        sights?.yield(.delivered(submissionID: message.id, result))
        if result == .accepted || result == .uncertain || steer { scheduleDrain() }
        return result
    }

    static func acceptsPrompt(_ text: String) -> Bool {
        let leading = pasteable(text).drop(while: \.isWhitespace)
        return !leading.isEmpty && !leading.hasPrefix("/") && !leading.hasPrefix("!")
    }

    private func liveStatus() -> ClaudeSessionStatus.Status? {
        guard !feed.isEnded, let current = currentStatus(), current.sessionID == target.sessionID else { return nil }
        return current.status
    }

    func answer(requestID: String, decision: AgentChatDecision) async -> Bool {
        guard !feed.isEnded,
              let request = feed.snapshot.requests.first(where: { $0.id == requestID }), request.canAnswerInChat,
              await registry.decide(requestID: requestID, decision: decision) else { return false }
        // Claude records the decline only after the hook collects it.
        if decision == .decline || decision == .cancel,
           var item = feed.snapshot.items.last(where: { $0.id == request.itemID }), !item.isComplete {
            item.outcome = .declined
            feed.emit(.item(item))
        }
        if feed.snapshot.requests.contains(where: { $0.id == requestID }) { feed.emit(.requestResolved(id: requestID)) }
        return true
    }

    func stop(reason: String) async {
        tickTask?.cancel()
        tickTask = nil
        #if canImport(Darwin)
        fileEvents?.finish()
        fileEvents = nil
        watchTask?.cancel()
        watchTask = nil
        watches.removeAll()
        #endif
        if !feed.isEnded {
            // Its own report would come too late.
            if let submittingID, hasTyped, feed.queuedMessages.contains(where: { $0.id == submittingID }) {
                sights?.yield(.delivered(submissionID: submittingID, .uncertain))
            }
            sights?.yield(.ended(reason: reason))
        }
        sights?.finish()
        feed.finish(reason: reason)
    }

    // MARK: - Sends

    /// AGENT-6.232, AGENT-6.353: clear the box, paste, then Return as its own write.
    private func type(
        _ submission: AgentChatSubmission, draft: String, inputStatus: ClaudeSessionStatus.Status
    ) async -> AgentChatSubmissionResult {
        let text = Self.pasteable(submission.text)
        guard draft == (submission.expectedDraft ?? "") else {
            if draft != feed.snapshot.terminalDraft { feed.emit(.terminalDraft(draft)) }
            return .rejected(.draftChanged)
        }
        if !draft.isEmpty {
            var cleared = false
            for _ in 0..<Self.clearPasses {
                do { try await pane.send(Self.clearKeys) } catch { return .rejected(.unavailable) }
                await sleep(.milliseconds(100))
                guard let currentDraft = await readDraft() else { return .rejected(.unavailable) }
                guard liveStatus() == inputStatus else { return .rejected(.busy) }
                if currentDraft.isEmpty {
                    cleared = true
                    break
                }
            }
            guard cleared else { return .rejected(.unavailable) }
        }

        hasTyped = true
        do {
            try await pane.send(ClaudePaste.framed(text))
        } catch {
            return .uncertain
        }
        await sleep(.milliseconds(150))
        // AGENT-6.238: Return submits the whole box, so it must hold the paste alone.
        guard await pasteLanded(text), liveStatus() == inputStatus else { return .uncertain }
        let id = submission.submissionID
        if inputStatus == .busy { feed.markSteered(id) }
        awaitingEcho.append((id, Self.comparable(text)))
        do { try await pane.send("\r") } catch { return .uncertain }

        for _ in 0..<Self.confirmAttempts {
            await sleep(.milliseconds(100))
            try? readTranscript()
            var confirmed = !awaitingEcho.contains { $0.id == id }
            if !confirmed, liveStatus() == .busy { confirmed = await readDraft() == "" }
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
    /// Anything else means someone else's keys are in the box too.
    private func pasteLanded(_ text: String) async -> Bool {
        let text = Self.asDrawn(text)
        for attempt in 0..<Self.pasteAttempts {
            if attempt > 0 { await sleep(.milliseconds(100)) }
            guard let vt = try? await pane.readScreen() else { return false }
            switch ClaudeInputBoxParser.parse(vt: vt) {
            case .opaque(let shown) where ClaudeInputBoxParser.isPastedTextToken(shown): return true
            // The message can quote one of Claude's tokens, which makes its box opaque.
            case .draft(let shown), .opaque(let shown):
                let shown = Self.asDrawn(shown)
                if shown == text { return true }
                // Still rendering; anything else is someone else's keys.
                guard text.hasPrefix(shown) else { return false }
            case .clipped(let shown):
                // The box was empty before the paste, so its end stands for the rest.
                let shown = Self.asDrawn(shown.hasPrefix("❯") ? String(shown.dropFirst()) : shown)
                if !shown.isEmpty, text.hasSuffix(shown) { return true }
            case .empty, .unreadable: continue
            }
        }
        return false
    }

    /// `text` without what the box shows differently: Claude re-wraps lines, breaks long tokens and
    /// draws tabs as spaces, and the screen keeps only part of an emoji made of several characters.
    private static func asDrawn(_ text: String) -> String {
        String(String.UnicodeScalarView(comparable(text).unicodeScalars.filter { $0.isASCII || !$0.properties.isEmoji }))
    }

    /// `text` without whitespace, or the invisible characters that Claude drops from a prompt.
    static func comparable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !$0.properties.isWhitespace && !$0.properties.isDefaultIgnorableCodePoint
        }))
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
        case .unreadable, .opaque, .clipped: nil
        }
    }

    // MARK: - State

    private func currentStatus() -> ClaudeSessionStatus? {
        readStatus().flatMap { isAlive($0.pid) ? $0 : nil }
    }

    private func readTranscript() throws {
        let lines = try tail.readAvailable()
        if tail.hasStartedOver { sights?.yield(.startedOver) }
        for line in lines {
            recordedSubmissionID = nil
            for event in decoder.decode(line: line) { emit(event) }
            sights?.yield(.row(line, submissionID: recordedSubmissionID))
        }
    }

    private func emit(_ event: AgentChatEvent) {
        if case .item(let item) = event, item.kind == .user,
           let index = awaitingEcho.firstIndex(where: { $0.text == Self.comparable(item.text) }),
           !feed.snapshot.items.contains(where: { $0.id == item.id }) {
            let submissionID = awaitingEcho.remove(at: index).id
            recordedSubmissionID = submissionID
            // Return submitted the box with the paste, so it is empty now.
            if feed.snapshot.terminalDraft != "" { feed.emit(.terminalDraft("")) }
            feed.emit(.item(AgentChatItem(
                id: item.id, turnID: item.turnID, kind: item.kind, text: item.text, detail: item.detail,
                submissionID: submissionID, isComplete: item.isComplete, isSteer: item.isSteer
            )))
            return
        }
        if case .item(var item) = event, item.outcome == .interrupted,
           feed.snapshot.requests.contains(where: { $0.itemID == item.id }) {
            // Claude records a decline in its terminal as an interruption.
            // The call was still waiting for permission, so it never ran.
            item.outcome = .declined
            return feed.emit(.item(item))
        }
        feed.emit(event)
    }

    private func apply(_ current: ClaudeSessionStatus) async {
        status = current.status
        var desired: [AgentChatPendingRequest] = []
        if current.status == .waiting {
            var open = decoder.openToolUses
            desired = await registry.pending(sessionID: target.sessionID).filter(isFromThisPane).map { registered in
                var request = Self.request(for: registered)
                if let index = Self.toolUse(askedBy: registered, in: open) {
                    request.itemID = open.remove(at: index).itemID
                }
                return request
            }
            // Claude keeps its dialog open until the hook collects Chat's answer.
            let unanswered = decoder.openToolUses
            if desired.isEmpty, let last = unanswered.last,
               await registry.answered(sessionID: target.sessionID).filter(isFromThisPane).isEmpty {
                desired = [Self.terminalRequest(for: last, isOnlyCall: unanswered.count == 1)]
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
        guard !feed.isEnded, feed.hasDraftSubscribers, status == .idle, !isSubmitting else { return }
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

    /// The transcript call a permission request is about. Concurrent calls with
    /// the same input are asked in order, so each request takes the oldest one left.
    private static func toolUse(
        askedBy request: ChatPermissionRequest, in open: [ClaudeTranscriptDecoder.ToolUse]
    ) -> Int? {
        guard request.questions == nil, request.subagentID == nil else { return nil }
        if let key = request.toolCallKey, let index = open.firstIndex(where: { $0.callKey == key }) { return index }
        // Claude can adjust the input before it asks. Only one candidate is certain.
        let named = open.indices.filter { open[$0].name == request.toolName }
        return named.count == 1 ? named[0] : nil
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
    static func terminalRequest(
        for open: ClaudeTranscriptDecoder.ToolUse, isOnlyCall: Bool
    ) -> AgentChatPendingRequest {
        let kind: AgentChatPendingRequest.Kind = switch open.name {
        case "Bash": .commandApproval
        case "Edit", "Write", "NotebookEdit", "MultiEdit": .fileChangeApproval
        default: .other
        }
        // A question or a plan waits for an answer, not for permission to run. While a
        // subagent works, the dialog can be about its call, which is not in this transcript.
        let isAsked = isOnlyCall && !["AskUserQuestion", "ExitPlanMode", "Agent", "Task"].contains(open.name)
        return AgentChatPendingRequest(id: open.id, kind: kind, summary: open.summary, canAnswerInChat: false,
                                       itemID: isAsked ? open.itemID : nil)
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
