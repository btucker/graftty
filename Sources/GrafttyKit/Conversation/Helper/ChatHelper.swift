#if os(macOS)
import Foundation
import GrafttyProtocol

enum ChatHelperError: Error { case alreadyRunning }

public struct ChatHelperConfiguration: Sendable {
    struct Patience: Sendable {
        var toEnd = Duration.seconds(2)
        /// After the machine slept, for an answer to a request, and for anything that Claude does by itself.
        var forAnswer = Duration.seconds(20)
        var forWork = Duration.seconds(60)
        /// A Claude that ends sooner isn't started again until there is something to send.
        var forResuming = Duration.seconds(10)
    }

    struct Clock: Sendable {
        var now: @Sendable () -> Date = { Date() }
        var sleep: @Sendable (Date) async -> Void = { try? await Task.sleep(for: .seconds($0.timeIntervalSinceNow), clock: .continuous) }
    }

    public var sessionID: String
    public var claude: URL
    public var directory: String
    public var environment: [String: String]
    /// The Graftty app that the helper belongs to.
    public var helperBundle: URL
    public var build: String
    public var stateDirectory: URL
    public var model: String?
    public var effort: String?
    public var mode: String?
    public var prompt: String?
    public var promptIsFromUser = true
    var patience = Patience()
    var clock = Clock()

    public init(sessionID: String, claude: URL, directory: String, environment: [String: String], helperBundle: URL, build: String,
                stateDirectory: URL = AppState.defaultDirectory) {
        self.sessionID = sessionID
        self.claude = claude
        self.directory = directory
        self.environment = environment
        self.helperBundle = helperBundle
        self.build = build
        self.stateDirectory = stateDirectory
    }
}

/// Runs one Claude for Chat, and keeps it running while Graftty quits or updates.
public actor ChatHelper {
    typealias JSON = [String: Any]
    private typealias Reply = (ConversationOutcome) -> Void

    /// Nothing was started, so Claude can still open in its terminal.
    public static let cannotRun = WorktreeAgentLaunchCommand.chatCannotRun

    private enum Ending {
        case byUser, silent

        var reason: ConversationTurn.Reason { self == .byUser ? .stopped : .cutOff }
        var cause: ConversationFailureCause? { self == .silent ? .notResponding : nil }
    }

    private struct Running {
        let claude: ChatHelperClaude
        let since = SuspendingClock.now
        var isReady = false
        /// Set when the helper ends it.
        var ending: Ending?
        /// Why it won't begin.
        var refusal: String?
        var lastAnswer = SuspendingClock.now
        var lastWork = SuspendingClock.now
    }

    private struct Refusal: Error { let reason: String }

    private enum Placement {
        case chat
        /// It goes to its terminal once it is idle.
        case leavingChat
        case moving(Task<Void, Never>)
        case terminal(ChatHelperTerminal, before: Saved)
    }

    /// What Claude's transcript held when Claude went to its terminal.
    private struct Saved: Sendable { let recordIDs: Set<String>, modes: Int }

    private static let isClosing = ConversationOutcome.refused("Claude is closing.")
    private static let isInTerminal = ConversationOutcome.refused("Claude runs in its terminal. Run it in Chat to do this here.")

    private struct OpenAsk {
        let requestID: String
        let request: JSON
    }

    private let configuration: ChatHelperConfiguration
    private let files: URL
    private var lock: ExclusiveFileLock?
    /// Reading them also writes them, so only the helper with the lock does.
    private var queue: ChatHelperQueue!, log: ChatHelperLog!
    private var decoder = ClaudeStreamDecoder()
    private var running: Running?
    private var placement = Placement.chat
    private var page: ChatHelperPage?
    private var isShuttingDown = false
    private var claudeVersion: String?
    /// What Claude last said about its session. Nil until it says something.
    private var sessionState: String?
    private var model: String?
    private var effort: String?
    private var mode: String?
    private var followers: [UUID: (Data) -> Void] = [:]
    /// The images and files of messages that Claude has not read.
    private var attachments: [String: [JSON]] = [:]
    private var asks: [String: OpenAsk] = [:]
    /// Which answer was used, by ask.
    private var answers: [String: String] = [:]
    private var requests: [String: (Result<JSON, Refusal>) -> Void] = [:]
    private var taskIDs: Set<String> = []
    private var stopped: CheckedContinuation<Int32, Never>?
    private(set) var exitStatus: Int32?
    /// The queue's file says only that these messages are held. A helper that starts again sends nothing by itself.
    private var limit: ConversationLimitWait
    private var limitWatch: Task<Void, Never>?

    public init(configuration: ChatHelperConfiguration) {
        self.configuration = configuration
        files = configuration.stateDirectory.appendingPathComponent("chat/\(configuration.sessionID)")
        model = configuration.model
        effort = configuration.effort
        mode = configuration.mode
        limit = ConversationLimitWait(now: configuration.clock.now)
    }

    // MARK: Running

    /// Without a page, Claude can't move to its terminal.
    func use(_ page: ChatHelperPage) { self.page = page }

    public func run() async -> Int32 {
        let signals = [SIGHUP, SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number)
            source.setEventHandler { @Sendable in Task { await self.stop(with: 128 + number) } }
            source.resume()
            return source
        }
        defer { for source in signals { source.cancel() } }
        let socket = HelperSocket(
            sessionID: configuration.sessionID, helperBundle: configuration.helperBundle, stateDirectory: configuration.stateDirectory
        ) { [weak self] connection in await self?.serve(connection.requests) { connection.send($0) } }
        let page = ChatHelperPage(input: STDIN_FILENO, output: STDOUT_FILENO)
        use(page)
        do {
            try await start { try socket.start() }
        } catch {
            socket.stop()
            FileHandle.standardError.write(Data("Claude can't run in Chat: \(error)\n".utf8))
            return Self.cannotRun
        }
        page.open()
        let sleepWatch = Task { await watchForSleep() }
        let status = await withCheckedContinuation { continuation in
            if let exitStatus { continuation.resume(returning: exitStatus) } else { stopped = continuation }
        }
        sleepWatch.cancel()
        await shutDown()
        socket.stop()
        page.close()
        return status
    }

    private func stop(with status: Int32) {
        exitStatus = status
        stopped?.resume(returning: status)
        stopped = nil
    }

    /// `listen` lets the app connect.
    func start(listen: () throws -> Void = {}) async throws {
        try PrivateFile.ensureDirectory(at: files)
        do {
            lock = try ExclusiveFileLock(url: files.appendingPathComponent("lock"), wait: false)
        } catch let error as POSIXError where error.code == .EWOULDBLOCK {
            throw ChatHelperError.alreadyRunning
        }
        queue = ChatHelperQueue(file: files.appendingPathComponent("queue.json"))
        log = ChatHelperLog(file: files.appendingPathComponent("log.jsonl"))
        if let leftover = try? JSONDecoder().decode(ChatHelperClaude.Identity.self, from: PrivateFile.read(from: claudeRecord)) {
            await ChatHelperClaude.end(leftover, patience: configuration.patience.toEnd)
        }
        // From here to the end nothing waits, so the app finds a helper that is complete.
        try listen()
        if let pane = configuration.environment["ZMX_SESSION"] { register(inPane: pane) }
        catchUp()
        for event in log.endingOpenWork(.cutOff) { emit(event) }
        for message in queue.messages where message.state == .held || message.state == .uncertain { report(message) }
        if var settings = log.settings, settings.continuesAt != nil {
            settings.continuesAt = nil
            emit(.settings(settings))
        }
        if case .usageLimit(let resetsAt)? = log.lastEndedTurn?.failureCause { limit.limitReached(resetsAt: resetsAt) }
        startClaude()
        let promptID = Self.promptID(configuration.sessionID)
        if let prompt = configuration.prompt, !prompt.isEmpty, queue[promptID] == nil {
            send(promptID, prompt, by: configuration.promptIsFromUser ? .user : .graftty) { _ in }
        }
    }

    private func register(inPane pane: String) {
        guard !isShuttingDown, let process = ChatHelperClaude.Identity(pid: getpid()) else { return }
        do {
            try ChatHelperRecord(paneSessionName: pane, process: process)
                .write(to: configuration.stateDirectory, sessionID: configuration.sessionID)
        } catch {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                await self?.register(inPane: pane)
            }
        }
    }

    func shutDown() async {
        isShuttingDown = true
        limitWatch?.cancel()
        limit.end()
        if case .moving(let move) = placement { await move.value }
        if case .terminal(let terminal, _) = placement {
            let isRunning = terminal.identity.isRunning
            await ChatHelperClaude.end(terminal.identity, patience: configuration.patience.toEnd)
            page?.give(to: getpgrp())
            // Closing the page restores what a Claude that was ended left.
            if isRunning { page?.open() }
        }
        if let claude = running?.claude { await claude.end(patience: configuration.patience.toEnd) }
        while running != nil { try? await Task.sleep(for: .milliseconds(10)) }
        if lock != nil { ChatHelperRecord.remove(from: configuration.stateDirectory, sessionID: configuration.sessionID) }
        lock = nil
    }

    /// Claude takes only a UUID, and the same prompt must keep its own.
    private static func promptID(_ sessionID: String) -> String {
        var generator = Data("prompt-\(sessionID)".utf8).reduce(into: UInt64(14_695_981_039_346_656_037)) { $0 = ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        let bytes = (0..<16).map { _ in
            generator = generator &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: generator >> 56)
        }
        return bytes.withUnsafeBytes { NSUUID(uuidBytes: $0.bindMemory(to: UInt8.self).baseAddress).uuidString.lowercased() }
    }

    private var claudeRecord: URL { files.appendingPathComponent("claude.json") }

    private var transcript: URL? {
        let home = configuration.environment["HOME"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
        let claudeDirectory = configuration.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".claude")
        return ClaudeTranscriptLocator.transcript(
            sessionID: configuration.sessionID, worktreePath: configuration.directory, projectsDirectory: claudeDirectory.appendingPathComponent("projects"))
    }

    private func startClaude() {
        guard running == nil, !isShuttingDown, isInChat else { return }
        do {
            let claude = try ChatHelperClaude(
                executable: configuration.claude,
                arguments: ClaudeStream.launchArguments(
                    sessionID: configuration.sessionID, resume: transcript != nil, model: model, effort: effort, mode: mode),
                environment: configuration.environment.merging(ClaudeStream.environment) { $1 }, directory: configuration.directory)
            try? PrivateFile.write(JSONEncoder().encode(claude.identity), to: claudeRecord)
            running = Running(claude: claude)
            Task {
                for await output in claude.output {
                    switch output {
                    case .line(let line): hear(line)
                    case .ended: claudeEnded()
                    }
                }
            }
        } catch {
            return couldNotStart("\(error)")
        }
        ask("initialize") { [self] answer in
            if case .failure(let refusal) = answer {
                guard let claude = running?.claude else { return }
                running?.refusal = refusal.reason
                Task { await claude.end(patience: configuration.patience.toEnd) }
                return
            }
            running?.isReady = true
            refreshSettings()
            deliver()
        }
    }

    private func couldNotStart(_ detail: String) {
        emit(.record(.init(id: UUID().uuidString, actor: .graftty, at: Date(), body: .notice(
            .init(text: "Claude couldn't start.", technicalDetail: detail.isEmpty ? nil : detail)))))
        for message in queue.messages where message.state == .waiting { move(message.id, to: .held) }
    }

    private func claudeEnded() {
        guard let ended = running else { return }
        running = nil
        try? FileManager.default.removeItem(at: claudeRecord)
        for event in log.endingOpenWork(ended.ending?.reason ?? .cutOff, cause: ended.ending?.cause) { emit(event) }
        decoder = ClaudeStreamDecoder()
        sessionState = nil
        asks = [:]
        taskIDs = []
        for message in queue.messages where message.state == .given { move(message.id, to: .uncertain) }
        let open = requests.values
        requests = [:]
        for answer in open { answer(.failure(.init(reason: "Claude stopped."))) }
        if !ended.isReady, ended.ending == nil, !isShuttingDown {
            couldNotStart(ended.refusal ?? ended.claude.complaint)
        } else if ended.ending != nil || ended.since.duration(to: .now) >= configuration.patience.forResuming {
            startClaude()
        } else if !isShuttingDown {
            for message in queue.messages where message.state == .waiting { move(message.id, to: .held) }
        }
        moveIfIdle()
    }

    // MARK: Moving

    private var isInChat: Bool {
        switch placement {
        case .chat, .leavingChat: true
        case .moving, .terminal: false
        }
    }

    private func move(_ move: AgentMove, then reply: @escaping Reply) {
        guard !isShuttingDown else { return reply(Self.isClosing) }
        switch placement {
        case .terminal: return reply(.accepted)
        case .moving: return reply(.refused("Claude is moving. Try again in a moment."))
        case .chat, .leavingChat: break
        }
        guard page?.isTerminal == true else { return reply(.refused("Claude's terminal can't open here.")) }
        guard move == .stopNow || isIdle else {
            placement = .leavingChat
            return reply(.accepted)
        }
        placement = .moving(Task { reply(await openTerminal()) })
    }

    private func moveIfIdle() {
        if case .leavingChat = placement, isIdle { move(.whenIdle) { _ in } }
    }

    private func openTerminal() async -> ConversationOutcome {
        for message in queue.messages where message.state == .waiting { move(message.id, to: .held) }
        await endClaude(.byUser)
        let before = await Task.detached { [transcript, names = queue.names] in
            let saved = transcript.flatMap { try? ClaudeTranscriptImport.session(at: $0, names: names) }
            return Saved(recordIDs: Set(saved?.events.compactMap(\.recordID) ?? []), modes: saved?.modes.count ?? 0)
        }.value
        guard !isShuttingDown, let page else { return Self.isClosing }
        page.close()
        do {
            var environment = configuration.environment
            environment["GRAFTTY_CHAT_DIRECT"] = nil
            let terminal = try ChatHelperTerminal(
                executable: configuration.claude,
                arguments: ClaudeStream.terminalArguments(
                    sessionID: configuration.sessionID, resume: transcript != nil, model: model, effort: effort, mode: mode),
                environment: environment, directory: configuration.directory, pane: page)
            try? PrivateFile.write(JSONEncoder().encode(terminal.identity), to: claudeRecord)
            placement = .terminal(terminal, before: before)
            forgetLimit()
            Task {
                let status = await terminal.exit.value
                if case .terminal(let current, _) = placement, current === terminal, !isShuttingDown { stop(with: status) }
            }
            return .accepted
        } catch {
            page.open()
            placement = .chat
            limitChanged()
            startClaude()
            return .refused("Claude's terminal couldn't open: \(error.localizedDescription)")
        }
    }

    private func moveToChat(then reply: @escaping Reply) {
        guard !isShuttingDown else { return reply(Self.isClosing) }
        switch placement {
        case .moving: return reply(.refused("Claude is moving. Try again in a moment."))
        case .chat, .leavingChat:
            placement = .chat
            return reply(.accepted)
        case .terminal(let terminal, let before):
            placement = .moving(Task {
                await ChatHelperClaude.end(terminal.identity, patience: configuration.patience.toEnd)
                _ = await terminal.exit.value
                try? FileManager.default.removeItem(at: claudeRecord)
                page?.give(to: getpgrp())
                page?.open()
                catchUp(since: before)
                for event in log.endingOpenWork(.cutOff) { emit(event) }
                placement = .chat
                startClaude()
                reply(isShuttingDown ? Self.isClosing : .accepted)
            })
        }
    }

    /// Reports what Claude did while nobody followed it.
    private func catchUp(since before: Saved? = nil) {
        guard let session = transcript.flatMap({ try? ClaudeTranscriptImport.session(at: $0, names: queue.names) }) else { return }
        let saved = session.events
        let uncertain = Set(queue.messages.filter { $0.state == .uncertain }.map(\.id)), unfinished = Set(log.open.map(\.id))
        let known = (before?.recordIDs ?? []).union(log.history().compactMap(\.event.recordID))
        let lastKnown = saved.lastIndex { event in
            guard let id = event.recordID, known.contains(id), !uncertain.contains(id) else { return false }
            return if case .record(let record) = event { record.marksPlace } else { true }
        }
        let firstUncertain = saved.firstIndex { $0.recordID.map(uncertain.contains) ?? false }
        // Graftty reads what is older than the log by itself.
        let news = lastKnown.map { $0 + 1 } ?? firstUncertain ?? (before == nil ? saved.endIndex : saved.startIndex)
        func isNews(_ record: ConversationRecord, at index: Int) -> Bool {
            if uncertain.contains(record.id) { return true }
            if unfinished.contains(record.id) { return !record.isOpen }
            return index >= news && (record.marksPlace || !known.contains(record.id))
        }
        for (index, event) in saved.enumerated() {
            switch event {
            case .record(let record) where isNews(record, at: index): emit(.record(settle(record)))
            case .removed where index >= news: emit(event)
            case .record, .removed, .textDelta, .settings, .ended, .historyLoaded, .unknown: break
            }
        }
        if let before, session.modes.count > before.modes { mode = session.modes.last }
    }

    private func endClaude(_ ending: Ending) async {
        guard let claude = running?.claude else { return }
        running?.ending = ending
        await claude.end(patience: configuration.patience.toEnd)
        while running?.claude === claude { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: Sleep

    private func watchForSleep() async {
        var continuous = ContinuousClock.now, suspending = SuspendingClock.now
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            let asleep = continuous.duration(to: .now) - suspending.duration(to: .now)
            (continuous, suspending) = (.now, .now)
            if asleep > .seconds(5) { machineWoke() }
        }
    }

    /// Sleep can break Claude's connection without Claude noticing.
    func machineWoke() {
        guard let claude = running?.claude, running?.isReady == true else { return }
        let woke = SuspendingClock.now
        ask("get_settings") { _ in }
        after(configuration.patience.forAnswer, while: claude) { [self] in
            if let running, running.lastAnswer < woke { await endClaude(.silent) }
        }
        after(configuration.patience.forWork, while: claude) { [self] in
            let isBusy = log.open.contains { record in
                switch record.body {
                case .step, .ask, .task: true
                case .message, .result, .turn, .notice, .unknown: false
                }
            }
            if let running, running.lastWork < woke, isWorking, !isBusy { await endClaude(.silent) }
        }
    }

    private func after(_ delay: Duration, while claude: ChatHelperClaude, _ act: @escaping () async -> Void) {
        Task {
            try? await Task.sleep(for: delay, clock: .suspending)
            if running?.claude === claude { await act() }
        }
    }

    // MARK: The app

    func serve(_ requests: AsyncStream<Data>, send: @escaping @Sendable (Data) -> Void) async {
        let id = UUID()
        for await line in requests { answer(line, from: id, send) }
        followers[id] = nil
    }

    private func answer(_ line: Data, from follower: UUID, _ send: @escaping @Sendable (Data) -> Void) {
        func reply(_ message: some Encodable) { if let line = try? JSONEncoder().encode(message) { send(line) } }
        if let core = try? JSONDecoder().decode(HelperCoreRequest.self, from: line) {
            return perform(core) { [self] in reply(state) }
        }
        let request = try? JSONDecoder().decode(ChatHelperRequest.self, from: line)
        if let follow = request?.follow {
            let missed = follow.log == log.id ? follow.after.flatMap(log.entries(after:)) : nil
            reply(ChatHelperReply(following: .init(log: log.id, isResumed: missed != nil, names: queue.names)))
            for entry in missed ?? log.history() { reply(ChatHelperReply(event: entry)) }
            reply(ChatHelperReply(isCaughtUp: true))
            followers[follower] = send
        } else if let perform = request?.perform {
            self.perform(perform.command, by: perform.author) { reply(ChatHelperReply(performed: .init(id: perform.id, outcome: $0))) }
        } else {
            reply(ChatHelperReply(isUnsupported: true))
        }
    }

    private func perform(_ request: HelperCoreRequest, then reply: @escaping () -> Void) {
        switch request {
        case .state: reply()
        case .move(let move):
            if case .terminal = placement { moveToChat { _ in reply() } } else { self.move(move) { _ in reply() } }
        case .stop: perform(.stop, by: .user) { _ in reply() }
        case .answer(let askID, let answerID, let decision):
            perform(.answer(askID: askID, answerID: answerID, decision: decision, mode: nil, note: nil), by: .user) { _ in reply() }
        }
    }

    private var state: HelperCoreState {
        let openAsks = log.open.filter { if case .ask = $0.body { true } else { false } }
        let background = log.open.compactMap { if case .task(let task) = $0.body { task.name } else { nil } }
        return .init(sessionID: configuration.sessionID, build: configuration.build, claudeVersion: claudeVersion, isIdle: isInChat && isIdle && limit.wakesAt == nil,
                     background: background, openAsks: openAsks, placement: isInChat ? "chat" : "terminal")
    }

    /// Nothing runs or waits, also not in the background. After a background command ends, only `sessionState` tells that
    /// Claude still has to answer it.
    private var isIdle: Bool {
        [nil, "idle"].contains(sessionState) && !queue.messages.contains { $0.state == .waiting || $0.state == .given } && !log.open.contains { record in
            switch record.body {
            case .turn, .ask, .task: true
            case .message, .step, .result, .notice, .unknown: false
            }
        }
    }

    private var isWorking: Bool { log.open.contains { if case .turn = $0.body { true } else { false } } }

    private func perform(_ command: ConversationCommand, by author: ChatHelperQueue.Author, then reply: @escaping Reply) {
        switch command {
        case .edit, .takeBack, .read, .runInChat, .openInTerminal, .unknown: break
        case .send, .answer, .stop, .forceStop, .stopTask, .setModel, .setEffort, .setMode, .continueAfterLimit:
            guard isInChat else { return reply(Self.isInTerminal) }
        }
        switch command {
        case .send(let id, let text, let files, let images, let afterThisTurn):
            send(id, text, files: files, images: images, afterThisTurn: afterThisTurn, by: author, then: reply)
        case .edit(let id, let text): edit(id, text, then: reply)
        case .takeBack(let id):
            withdraw(id, then: reply) { [self] in
                try queue.change(id) { $0.state = .takenBack }
                attachments[id] = nil
                emit(.removed(id: id))
                limit.takeBack(id)
                limitChanged()
            }
        case .answer(let askID, let answerID, let decision, let mode, let note):
            reply(answer(askID, answerID, decision, mode: mode, note: note))
        case .stop:
            guard running != nil else { return reply(.accepted) }
            ask("interrupt") { reply(Self.outcome($0)) }
        case .forceStop:
            Task {
                await endClaude(.byUser)
                reply(.accepted)
            }
        case .stopTask(let id): stopTask(id, then: reply)
        case .setModel(let model):
            change("set_model", ["model": model], then: reply) { [self] in self.model = model }
        case .setEffort(let effort):
            change("apply_flag_settings", ["settings": ["effortLevel": effort]], then: reply) { [self] in self.effort = effort }
        case .setMode(let mode):
            guard mode != ClaudeStream.forbiddenMode else { return reply(.refused("Graftty doesn't use this mode.")) }
            change("set_permission_mode", ["mode": mode], then: reply) { [self] in self.mode = mode }
        case .continueAfterLimit(let isPlanned):
            let outcome = limit.plan(isPlanned)
            limitChanged()
            reply(outcome)
        case .read: reply(.accepted)
        case .runInChat: moveToChat(then: reply)
        case .openInTerminal(let move): self.move(move, then: reply)
        case .unknown: reply(.refused("This version of Graftty can't do this yet."))
        }
    }

    private static func outcome(_ answer: Result<JSON, Refusal>) -> ConversationOutcome {
        switch answer {
        case .success: .accepted
        case .failure(let refusal): .refused(refusal.reason)
        }
    }

    // MARK: Messages

    private func send(_ id: String, _ text: String, files: [AgentChatDocument] = [], images: [Data] = [], afterThisTurn: Bool = false,
                      by author: ChatHelperQueue.Author, then reply: Reply) {
        let isEmpty = Self.isBlank(text), isWaitingForLimit = limit.waitsUntil(id) != nil
        do {
            if let known = queue[id], known.state != .takenBack || author != .user {
                switch known.state {
                case .held where isWaitingForLimit && author != .user: return reply(.accepted)
                case .held: break
                case .uncertain: return reply(.uncertain)
                case .waiting, .given, .seen, .takenBack: return reply(.accepted)
                }
                if let blocked = blocked(known) { return reply(.refused(blocked)) }
                guard !isEmpty || attachments[id]?.isEmpty == false, files.isEmpty, images.isEmpty, author == .user else { return reply(.refused("Send this as a new message.")) }
                var message = known
                (message.text, message.startsNextTurn, message.state) = (text, afterThisTurn, .waiting)
                try queue.add(message)
                if isWaitingForLimit { limit.sendNow(id) }
            } else {
                if let problem = AgentChatDocument.validationError(files, images: images) { return reply(.refused(problem)) }
                guard !isEmpty || !files.isEmpty || !images.isEmpty else { return reply(.refused("There is nothing to send.")) }
                let blocks = try images.map(Self.block) + files.map(block)
                try queue.add(.init(id: id, text: text, attachments: images.map { _ in "Image" } + files.map(\.name),
                                    startsNextTurn: afterThisTurn, author: author, claudeID: queue[id]?.claudeID))
                attachments[id] = blocks
            }
        } catch {
            return reply(Self.notSaved)
        }
        if !isWaitingForLimit, limit.hold(id) != nil { move(id, to: .held) } else if let message = queue[id] { report(message) }
        limitChanged()
        startClaude()
        deliver()
        reply(.accepted)
    }

    private static let notSaved = ConversationOutcome.refused("Graftty couldn't save this message.")

    private static func isBlank(_ text: String) -> Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func edit(_ id: String, _ text: String, then reply: @escaping Reply) {
        if let message = queue[id], message.state == .held, let blocked = blocked(message) { return reply(.refused(blocked)) }
        guard !Self.isBlank(text) || queue[id]?.attachments.isEmpty == false else { return reply(.refused("There is nothing to send.")) }
        withdraw(id, then: reply) { [self] in
            try queue.change(id) {
                $0.text = text
                if $0.state == .given { $0.state = .waiting }
            }
            if let message = queue[id] { report(message) }
        }
    }

    /// Runs `change` once it is certain that Claude doesn't read the message.
    private func withdraw(_ id: String, then reply: @escaping Reply, _ change: @escaping () throws -> Void) {
        func finish() {
            do { try change() } catch { return reply(Self.notSaved) }
            deliver()
            moveIfIdle()
            reply(.accepted)
        }
        switch queue[id]?.state {
        case .waiting, .held: finish()
        case .given:
            ask("cancel_async_message", ["message_uuid": queue[id]?.claudeID ?? id]) { [self] answer in
                guard queue[id]?.state != .uncertain else { return reply(.uncertain) }
                guard case .success(let answer) = answer, answer["cancelled"] as? Bool == true, queue[id]?.state == .given else {
                    return reply(.refused("Claude is already reading this message."))
                }
                finish()
            }
        case .seen: reply(.refused("Claude is already reading this message."))
        case .uncertain: reply(.uncertain)
        case .takenBack, nil: reply(.refused("This message is no longer there."))
        }
    }

    /// Gives Claude every message whose time has come.
    private func deliver() {
        guard let running, running.isReady, running.ending == nil, !isShuttingDown else { return }
        for message in queue.messages where message.state == .waiting {
            let isFree = !isWorking && !queue.messages.contains { $0.state == .given }
            guard !message.startsNextTurn || isFree else { continue }
            // Once Claude can have it, the file must not say that it still waits.
            let claudeID = message.claudeID == nil ? message.id : UUID().uuidString.lowercased()
            guard (try? queue.change(message.id) { ($0.state, $0.claudeID) = (.given, claudeID) }) != nil else { continue }
            let text: [JSON] = message.text.isEmpty ? [] : [["type": "text", "text": message.text]]
            tell(["type": "user", "uuid": claudeID, "parent_tool_use_id": NSNull(),
                  "message": ["role": "user", "content": text + attachments[message.id, default: []]] as JSON])
        }
    }

    private func move(_ id: String, to state: ChatHelperQueue.State) {
        try? queue.change(id) { $0.state = state }
        let isWaiting = state == .waiting || state == .given || limit.waitsUntil(id) != nil
        if !isWaiting { attachments[id] = nil }
        if let message = queue[id] { report(message) }
    }

    private func report(_ message: ChatHelperQueue.Message) {
        let delivery: ConversationMessage.Delivery
        switch message.state {
        case .waiting, .given: delivery = isWorking || message.startsNextTurn ? .queued : .sending
        case .held: delivery = .held(blocked: blocked(message))
        case .uncertain: delivery = .uncertain
        case .seen, .takenBack: return
        }
        emit(.record(.init(id: message.id, actor: Self.actor(message.author), at: Date(), body: .message(.init(
            text: message.text, submissionID: message.id, delivery: delivery, startsNextTurn: message.startsNextTurn, attachments: message.attachments,
            waitsUntil: message.state == .held ? limit.waitsUntil(message.id) : nil)))))
    }

    private func blocked(_ message: ChatHelperQueue.Message) -> String? {
        attachments[message.id] == nil ? message.blocked : message.othersWords
    }

    // MARK: A usage limit

    private func follow(_ record: ConversationRecord) {
        guard case .turn(.ended(let reason)) = record.body else { return }
        if case .usageLimit(let resetsAt)? = record.failureCause {
            limit.limitReached(resetsAt: resetsAt)
            for message in queue.messages {
                let isWaiting = message.state == .waiting && limit.hold(message.id) != nil
                if isWaiting || limit.waitsUntil(message.id) != nil { move(message.id, to: .held) }
            }
            limitChanged()
        } else if reason == .completed {
            goOn { $0.limitEnded() }
        }
    }

    /// Sends what waited, unless Claude is on its way to its terminal.
    private func goOn(after endWait: (inout ConversationLimitWait) -> ConversationLimitWait.Release?) {
        guard isInChat else { return }
        let release = endWait(&limit)
        switch release {
        case .messages(let ids): for id in ids where queue[id]?.state == .held { move(id, to: .waiting) }
        case .continuation:
            send(UUID().uuidString.lowercased(), ConversationLimitWait.continuation, by: .graftty) { outcome in
                guard case .refused(let reason) = outcome else { return }
                emit(.record(.init(id: UUID().uuidString, actor: .graftty, at: Date(), body: .notice(.init(text: "Claude didn't continue. \(reason)")))))
            }
        case nil: break
        }
        limitChanged()
        guard release != nil else { return }
        startClaude()
        deliver()
    }

    /// The user goes on in the terminal, so nothing goes out at the reset.
    private func forgetLimit() {
        let waiting = queue.messages.filter { limit.waitsUntil($0.id) != nil }
        limit = ConversationLimitWait(now: configuration.clock.now)
        for message in waiting { move(message.id, to: .held) }
        limitChanged()
    }

    /// Shows a changed plan, and wakes when the wait ends.
    private func limitChanged() {
        if let settings = log.settings, settings.continuesAt != limit.continuesAt { emit(.settings(withLimit(settings))) }
        limitWatch?.cancel()
        guard let date = limit.wakesAt else { return }
        limitWatch = Task {
            await configuration.clock.sleep(date)
            if !Task.isCancelled { goOn { $0.release() } }
        }
    }

    private func withLimit(_ settings: ConversationSettings) -> ConversationSettings {
        var settings = settings
        settings.capabilities.insert(ConversationSettings.continueAfterLimit)
        settings.continuesAt = limit.continuesAt
        return settings
    }

    private static func actor(_ author: ChatHelperQueue.Author) -> ConversationActor {
        switch author {
        case .user: .user
        case .graftty: .graftty
        case .agent(let name): .peer(name: name)
        }
    }

    /// What Claude returns or saved, it has read. A typed command comes back as a notice.
    private func settle(_ returned: ConversationRecord) -> ConversationRecord {
        guard let sent = queue[returned.id] else { return returned }
        try? queue.change(returned.id) { $0.state = .seen }
        attachments[returned.id] = nil
        return Self.record(returned, of: sent)
    }

    /// Claude returns a message without its author, and sometimes without its files.
    private static func record(_ returned: ConversationRecord, of sent: ChatHelperQueue.Message) -> ConversationRecord {
        var body = returned.body
        if case .message(var message) = body {
            message.attachments = sent.attachments
            body = .message(message)
        }
        return .init(id: returned.id, turnID: returned.turnID, causeID: returned.causeID, actor: actor(sent.author), at: returned.at, body: body)
    }

    private static func block(_ image: Data) -> JSON {
        let type = switch image.prefix(4) {
        case Data([0xFF, 0xD8, 0xFF]) + image.dropFirst(3).prefix(1): "image/jpeg"
        case Data("GIF8".utf8): "image/gif"
        case Data("RIFF".utf8): "image/webp"
        default: "image/png"
        }
        return ["type": "image", "source": ["type": "base64", "media_type": type, "data": image.base64EncodedString()]]
    }

    private func block(_ file: AgentChatDocument) throws -> JSON {
        let source: JSON
        if file.data.starts(with: Data("%PDF-".utf8)) {
            source = ["type": "base64", "media_type": "application/pdf", "data": file.data.base64EncodedString()]
        } else if let text = String(data: file.data, encoding: .utf8) {
            source = ["type": "text", "media_type": "text/plain", "data": text]
        } else {
            guard AgentChatDocument.validName(file.name) else { throw CocoaError(.fileWriteInvalidFileName) }
            let copy = files.appendingPathComponent("files/\(UUID().uuidString)/\(file.name)")
            try PrivateFile.write(file.data, to: copy)
            source = ["type": "text", "media_type": "text/plain", "data": "The user attached this file. It is saved at:\n\(copy.path)"]
        }
        return ["type": "document", "title": file.name, "source": source]
    }

    // MARK: Answers

    private func answer(_ askID: String, _ answerID: String, _ decision: AgentChatDecision, mode: String?, note: String?) -> ConversationOutcome {
        guard let open = asks[askID], case .ask(let ask) = log.open.first(where: { $0.id == askID })?.body else {
            if answers[askID] == answerID { return .accepted }
            if case .ask(let ask) = log.latest(askID)?.body, case .answered(let summary) = ask.state { return .alreadyAnswered(summary: summary) }
            return .refused("Claude no longer waits for this.")
        }
        do {
            let content = try Self.answer(ask, open.request, decision, mode: mode, note: note)
            let message: JSON = ["type": "control_response", "response": ["subtype": "success", "request_id": open.requestID, "response": content] as JSON]
            tell(message)
            answers[askID] = answerID
            asks[askID] = nil
            for event in decoder.decode(message) { emit(event) }
            return .accepted
        } catch {
            return .refused((error as? Refusal)?.reason ?? "\(error)")
        }
    }

    private static func answer(_ ask: ConversationAsk, _ request: JSON, _ decision: AgentChatDecision, mode: String?, note: String?) throws -> JSON {
        var input = request["input"] as? JSON ?? [:]
        let note = note.flatMap { $0.isEmpty ? nil : $0 }
        var permissions: [JSON] = []
        switch decision {
        case .decline, .cancel:
            let message = ["The user said no.", note.map { "They said: \($0)" }].compactMap { $0 }.joined(separator: " ")
            return ["behavior": "deny", "message": message].merging(decision == .cancel ? ["interrupt": true] : [:]) { $1 }
        case .answers(let answers):
            guard ask.kind == .question else { throw Refusal(reason: "This needs a yes or a no.") }
            input["answers"] = answers.mapValues { $0.joined(separator: ", ") }
            if let note, let question = ask.questions.first { input["annotations"] = [question.id: ["notes": note]] }
        case .accept, .acceptForSession:
            guard ask.kind != .question else { throw Refusal(reason: "This question needs an answer.") }
            guard note == nil else { throw Refusal(reason: "A note can only go with a no.") }
        }
        if decision == .acceptForSession {
            guard ask.sessionRule != nil, let offers = request["permission_suggestions"] as? [JSON],
                  let rule = offers.first(where: { $0["type"] as? String == "addRules" }) else {
                throw Refusal(reason: "Claude didn't offer to allow this for the session.")
            }
            permissions.append(rule.merging(["destination": "session"]) { $1 })
        }
        if let mode {
            guard mode != ClaudeStream.forbiddenMode, ask.modes.contains(mode) else { throw Refusal(reason: "Claude didn't offer this mode.") }
            permissions.append(["type": "setMode", "mode": mode, "destination": "session"])
        }
        return ["behavior": "allow", "updatedInput": input].merging(permissions.isEmpty ? [:] : ["updatedPermissions": permissions]) { $1 }
    }

    // MARK: Claude

    private func tell(_ message: JSON) {
        guard let line = try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        running?.claude.write(line)
    }

    private func ask(_ kind: String, _ content: JSON = [:], then answer: @escaping (Result<JSON, Refusal>) -> Void = { _ in }) {
        guard running != nil else { return answer(.failure(.init(reason: "Claude isn't running."))) }
        let id = UUID().uuidString
        requests[id] = answer
        tell(["type": "control_request", "request_id": id, "request": content.merging(["subtype": kind]) { $1 }])
    }

    private func change(_ kind: String, _ content: JSON, then reply: @escaping Reply, _ remember: @escaping () -> Void) {
        startClaude()
        ask(kind, content) { [self] answer in
            if case .success = answer {
                remember()
                refreshSettings()
            }
            reply(Self.outcome(answer))
        }
    }

    /// The decoder reads the answers.
    private func refreshSettings() {
        ask("get_settings")
        ask("get_context_usage", ["detail": "summary"])
    }

    private func stopTask(_ id: String, then reply: @escaping Reply) {
        let name = String(id.dropFirst("task-".count))
        let task = taskIDs.contains(name) && log.open.contains { $0.id == id } ? name : name.replacing(#/-\d+$/#, with: "")
        guard log.open.contains(where: { $0.id == id }), let known = [task, name].first(where: taskIDs.contains) else {
            return reply(.refused("This no longer runs."))
        }
        ask("stop_task", ["task_id": known]) { reply(Self.outcome($0)) }
    }

    private func hear(_ line: Data) {
        var message = (try? JSONSerialization.jsonObject(with: line)) as? JSON
        let type = message?["type"] as? String
        if type == "user", let id = message?["uuid"] as? String, let name = queue.names[id] { message?["uuid"] = name }
        running?.lastAnswer = .now
        if !["control_response", "keep_alive"].contains(type) { running?.lastWork = .now }
        if let task = message?["task_id"] as? String { taskIDs.insert(task) }
        claudeVersion = message?["claude_code_version"] as? String ?? claudeVersion
        // Approving a plan changes it too.
        if type == "system" { mode = message?["permissionMode"] as? String ?? mode }
        if message?["subtype"] as? String == "session_state_changed" { sessionState = message?["state"] as? String }
        let wasAtLimit = decoder.limit != nil
        for var event in message.map({ decoder.decode($0) }) ?? decoder.decode(line) {
            if case .record(let record) = event {
                event = .record(settle(record))
                if type == "control_request", case .ask = record.body, let id = message?["request_id"] as? String {
                    asks[record.id] = .init(requestID: id, request: message?["request"] as? JSON ?? [:])
                }
            }
            if case .settings(let settings) = event { event = .settings(withLimit(settings)) }
            emit(event)
            if case .record(let record) = event { follow(record) }
        }
        switch type {
        case "control_request": refuseIfUnknown(message ?? [:])
        case "control_response": settle(message?["response"] as? JSON ?? [:])
        case "rate_limit_event": if wasAtLimit, decoder.limit == nil { goOn { $0.limitEnded() } }
        case "result":
            ask("get_context_usage", ["detail": "summary"])
            deliver()
        default: break
        }
        moveIfIdle()
    }

    /// Claude would wait for an answer forever.
    private func refuseIfUnknown(_ message: JSON) {
        guard let id = message["request_id"] as? String, !asks.values.contains(where: { $0.requestID == id }) else { return }
        tell(["type": "control_response", "response": ["subtype": "error", "request_id": id, "error": "Graftty doesn't support this request."]])
    }

    private func settle(_ response: JSON) {
        guard let id = response["request_id"] as? String, let answer = requests.removeValue(forKey: id) else { return }
        if response["subtype"] as? String == "success" {
            answer(.success(response["response"] as? JSON ?? [:]))
        } else {
            answer(.failure(.init(reason: response["error"] as? String ?? "Claude couldn't do this.")))
        }
    }

    private func emit(_ event: ConversationEvent) {
        let entry = log.append(event)
        guard let line = try? JSONEncoder().encode(ChatHelperReply(event: entry)) else { return }
        for send in followers.values { send(line) }
    }
}
#endif
