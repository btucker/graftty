import Foundation

/// Made-up sessions that stand in for a real agent, in tests and while the
/// parts of the screen are built.
public enum SampleConversation: String, CaseIterable, Sendable {
    case ordinary, working, question, deletion, plan, approval, failure, cutOff, unknownContent, long, huge

    /// The next 3 PM, as the sample's answer says.
    private static let limitResetsAt = Calendar.current.nextDate(after: Date(), matching: .init(hour: 15), matchingPolicy: .nextTime)

    public var events: [ConversationEvent] {
        var script = SampleScript()
        switch self {
        case .ordinary:
            script.fixedTest()
            script.askForDocs()
            script.says("I added a short section on retries to `docs/testing.md`, with an example of a test that waits for its own signal instead of sleeping.\n\nThe spelling check passes.")
            script.ends()
        case .working:
            script.fixedTest()
            script.askForDocs()
            script.records(.task(.init(name: "Full test suite", isRunning: true, canStop: true)))
            script.runs("make docs", "Build the documentation", output: "Reading sources\n", state: .running)
        case .question:
            script.fixedTest()
            script.askToShip()
            script.says("The pull request is ready and every check passed. Merging closes the issue as well.")
            script.asks(.init(
                kind: .question, why: "The fix is ready. Two other branches change the same file, so the order matters.",
                questions: [.init(id: "merge", text: "Merge the pull request now?", header: "Merge", options: [
                    .init(label: "Merge", description: "The other branches rebase afterwards"),
                    .init(label: "Not yet", description: "Keep it open"),
                ])],
                effects: ["Merge": .init(keeps: ["The branch"], limits: ["Starts the release build"], isReversible: false),
                          "Not yet": .init(keeps: ["Everything as it is"], isReversible: true)]))
        case .deletion:
            script.asked("Clean up the old build folders")
            script.runs("du -sh build-*", "Measure the old build folders", output: "4.1G\tbuild-march\n2.7G\tbuild-april\n")
            script.says("Two folders are older than a month. One has a file that is not in Git.")
            script.asks(.init(
                kind: .question, why: "Deleting frees 6.8 GB. It cannot be undone.",
                questions: [.init(id: "delete", text: "Which folders should I delete?", header: "Clean up", options: [
                    .init(label: "Delete both", description: "Frees 6.8 GB"), .init(label: "Keep April", description: "Frees 4.1 GB"),
                    .init(label: "Delete nothing"),
                ])],
                effects: ["Delete both": .init(removes: ["build-march", "build-april, with notes.txt"], keeps: ["The current build"],
                                               unchecked: ["Whether another program uses build-april"], isReversible: false),
                          "Keep April": .init(removes: ["build-march"], keeps: ["build-april", "The current build"], isReversible: false),
                          "Delete nothing": .init(keeps: ["Everything"], isReversible: true)]))
        case .plan:
            script.asked("Make the importer faster")
            script.reads("Sources/Importer.swift")
            script.asks(.init(
                kind: .plan, why: "The importer reads each file twice.",
                plan: "# Read each file once\n\n1. Keep the parsed header after the first read.\n2. Pass it to the second stage.\n3. Measure with 1,000 files.\n\n## Not included\n\nReading files at the same time.",
                modes: ["acceptEdits", "default"]))
        case .approval:
            script.asked("Publish the package")
            script.runs("make package", "Build the package", output: "Built sample-1.2.0.zip\n")
            script.asks(.init(kind: .approval, why: "Uploads the package to the test server", command: "make upload SERVER=test",
                              folder: "/work/sample", sessionRule: "Bash(make upload:*)"))
        case .failure:
            script.fixedTest()
            script.askForDocs()
            script.reads("docs/testing.md")
            script.ends(.failed("You've reached your usage limit. It resets at 3 PM."), cause: .usageLimit(resetsAt: Self.limitResetsAt))
        case .cutOff:
            script.fixedTest()
            script.askForDocs()
            script.reads("docs/testing.md")
            script.records(.message(.init(text: "The section on retries should come after", isComplete: false)))
            script.ends(.cutOff, cause: .notResponding)
        case .unknownContent:
            script.fixedTest()
            script.askForDocs()
            script.records(.unknown(kind: "hologram"))
            script.says("The drawing above shows the order of the tests.")
            script.ends()
        case .long:
            script.long()
        case .huge:
            script.asked("Show me the worst cases")
            script.says(String(repeating: "0123456789", count: 7000))
            script.runs("echo " + String(repeating: "x", count: 70_000), "Print one long line", output: "x\n", bytes: 70_001)
            script.says(SampleScript.table(rows: 100))
            script.says(SampleScript.prose(characters: 20_000))
            script.ends()
        }
        return script.events
    }

    /// A client that serves this sample. With a pace, the newest turn arrives
    /// piece by piece after the page, and then waits for commands.
    public func client(pace: Duration = .zero) -> ConversationClient {
        Self.client(events: events, pace: pace)
    }

    static func client(events: [ConversationEvent], pace: Duration = .zero, now: @escaping @Sendable () -> Date = { Date() },
                       sleep: @escaping @Sendable (Date) async -> Void = { try? await Task.sleep(for: .seconds($0.timeIntervalSinceNow)) }) -> ConversationClient {
        let host = SampleHost(events: events, pace: pace, now: now, sleep: sleep)
        return ConversationClient(
            open: { await host.open(after: $0) },
            perform: { await host.perform($0) },
            detail: { await host.detail($0, offset: $1) })
    }
}

private struct SampleScript {
    private(set) var events: [ConversationEvent] = []
    private var count = 0
    private var turn = 0
    private var changedFiles: [String] = []

    private var turnID: String { "turn-\(turn)" }

    mutating func records(_ body: ConversationBody, actor: ConversationActor = .agent, turnID: String?, cause: ConversationFailureCause? = nil) {
        count += 1
        events.append(.record(.init(id: "sample-\(count)", turnID: turnID, actor: actor,
                                    at: Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(count) * 20), failureCause: cause, body: body)))
    }

    mutating func records(_ body: ConversationBody) { records(body, turnID: turnID) }

    mutating func asked(_ text: String) {
        turn += 1
        records(.message(.init(text: text, delivery: .seen)), actor: .user, turnID: nil)
        records(.turn(.started))
    }

    mutating func says(_ text: String) { records(.message(.init(text: text))) }

    mutating func asks(_ ask: ConversationAsk) { records(.ask(ask)) }

    mutating func reads(_ path: String) { records(.step(.init(tool: "Read", paths: [path], state: .finished))) }

    mutating func edits(_ path: String, added: Int, removed: Int) {
        records(.step(.init(tool: "Edit", paths: [path], added: added, removed: removed, state: .finished)))
    }

    mutating func runs(_ command: String, _ summary: String, output: String, bytes: Int? = nil, exitStatus: Int = 0,
                       state: ConversationStep.State? = nil) {
        let state = state ?? (exitStatus == 0 ? .finished : .failed)
        records(.step(.init(tool: "Bash", summary: summary, command: command, folder: "/work/sample",
                            exitStatus: state == .running ? nil : exitStatus, outputBytes: bytes ?? output.utf8.count,
                            outputTail: output, state: state)))
    }

    mutating func ends(_ reason: ConversationTurn.Reason = .completed, cause: ConversationFailureCause? = nil) {
        records(.turn(.ended(reason)), turnID: turnID, cause: cause)
    }

    mutating func fixedTest() {
        events.append(.settings(.init(
            model: "sample-large", effort: "high", mode: "default",
            models: [.init(id: "sample-large", label: "Large", about: "For complex work", efforts: ["low", "high"]),
                     .init(id: "sample-small", label: "Small")],
            modes: [.init(id: "default", label: "Ask first"), .init(id: "acceptEdits", label: "Accept edits")], contextUsed: 0.62,
            commands: [.init(name: "review", description: "Review the changes")],
            terminalOnlyCommands: [.init(name: "login", description: "Sign in")],
            capabilities: ["stop", "stopTask", "setModel", "setEffort", "setMode", ConversationSettings.continueAfterLimit])))
        asked("Fix the flaky test in the importer")
        runs("make test FILTER=Importer", "Run the importer tests", output: "1 test failed: importsTwice\n", exitStatus: 1)
        says("The test fails one time in five.")
        reads("Tests/ImporterTests.swift")
        edits("Tests/ImporterTests.swift", added: 12, removed: 5)
        edits("Sources/Importer.swift", added: 6, removed: 1)
        says("Running it fifty times now.")
        runs("make test FILTER=Importer REPEAT=50", "Run the importer tests 50 times", output: "50 passed\n")
        says("Fixed. The test started before the importer had finished its first read. It now waits for the importer's own signal, and it passed 50 times in a row.\n\n| Run | Before | After |\n|---|---|---|\n| 50 times | 11 failed | 0 failed |")
        records(.result(.init(kind: .files, title: "2 files", target: "Tests/ImporterTests.swift\nSources/Importer.swift", added: 18, removed: 6)))
        records(.result(.init(kind: .pullRequest, title: "Wait for the importer's signal", target: "https://example.com/sample/pull/12", state: "open")))
        ends()
    }

    mutating func askForDocs() {
        asked("Write down how to avoid this in the testing guide")
        says("Looking at the guide first.")
        reads("docs/testing.md")
        edits("docs/testing.md", added: 14, removed: 0)
    }

    mutating func askToShip() {
        asked("Ship it")
        runs("make checks", "Wait for the checks", output: "All checks passed\n")
    }

    /// 10,000 entries: 600 messages, 400 images and 9,000 steps.
    mutating func long() {
        let smallRequests = 249, bigSteps = 2000, notes = 100
        for index in 0..<smallRequests {
            if index == smallRequests - 1 { longRequest(steps: bigSteps, notes: notes) }
            asked("Request \(index + 1): check part \(index + 1) of the sample")
            for step in 0..<(index == 0 ? 56 : 28) {
                if index == 1, step == 0 {
                    runs("make everything", "Build everything", output: "Built\n", bytes: 150_000)
                } else {
                    runs("make part-\(index) STEP=\(step)", "Check step \(step + 1)", output: "ok\n")
                }
            }
            for image in 0..<(index < 151 ? 2 : 1) {
                records(.result(.init(kind: .preview, title: "Screenshot \(image + 1)", target: "screenshots/\(index)-\(image).png")))
            }
            let isLast = index == smallRequests - 1
            says(isLast ? Self.table(rows: 100) + "\n\n" + Self.prose(characters: 20_000) : "Part \(index + 1) works. I checked every step and took a screenshot.")
            ends()
        }
    }

    private mutating func longRequest(steps: Int, notes: Int) {
        asked("Go through the whole sample")
        for step in 0..<steps {
            runs("make whole STEP=\(step)", "Check step \(step + 1)", output: "ok\n")
            if step % (steps / notes) == 0 { says("Step \(step + 1) looks fine.") }
        }
        says("The whole sample works.")
        ends()
    }

    static func prose(characters: Int) -> String {
        let paragraph = "This sentence is here to fill the page. Another one follows it, a little longer than the first. The last one ends the paragraph.\n\n"
        return String(String(repeating: paragraph, count: characters / paragraph.count + 1).prefix(characters - 1)) + "."
    }

    static func table(rows: Int) -> String {
        func line(_ cell: (Int) -> String) -> String { "| " + (1...8).map(cell).joined(separator: " | ") + " |" }
        return ([line { "Column \($0)" }, line { _ in "---" }] + (1...rows).map { row in line { "\(row).\($0)" } }).joined(separator: "\n")
    }
}

/// Plays a sample the way a host serves a conversation.
private actor SampleHost {
    private static let detailPartBytes = 65_536
    private static let image = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")

    private static let alreadySeen = ConversationOutcome.refused("The agent has already seen this message.")

    private let pace: Duration
    private let token = UUID().uuidString
    private var deriver = ConversationDeriver()
    private var records: [String: ConversationRecord] = [:]
    private var unplayed: ArraySlice<ConversationEvent>
    /// Every update so far. An update's sequence is its position, counted from 1.
    private var history: [ConversationUpdate] = []
    private var viewers: [UUID: AsyncStream<ConversationUpdate>.Continuation] = [:]

    private let sleep: @Sendable (Date) async -> Void
    private var wait: ConversationLimitWait
    private var waking: Task<Void, Never>?

    init(events: [ConversationEvent], pace: Duration, now: @escaping @Sendable () -> Date, sleep: @escaping @Sendable (Date) async -> Void) {
        self.pace = pace
        self.sleep = sleep
        wait = ConversationLimitWait(now: now)
        let newestTurn = pace == .zero ? nil : events.lastIndex { $0.startsTurn }
        let shown = events[..<(newestTurn ?? events.endIndex)]
        unplayed = events[shown.endIndex...]
        for case .record(let record) in events { records[record.id] = record }
        _ = deriver.apply(Array(shown))
        for case .record(let record) in shown { wait.follow(record) }
    }

    func open(after cursor: ConversationCursor?) -> ConversationFeed {
        let (updates, continuation) = AsyncStream<ConversationUpdate>.makeStream()
        let id = UUID()
        viewers[id] = continuation
        continuation.onTermination = { [weak self] _ in Task { await self?.leave(id) } }
        play()
        if let cursor, cursor.token == token, cursor.sequence <= history.count {
            history[cursor.sequence...].forEach { continuation.yield($0) }
            return .resumed(updates)
        }
        let binding = AgentChatBinding(agentID: "sample", assignmentID: "sample", conversationID: "sample")
        return .attached(.init(view: deriver.view, cursor: .init(binding: binding, sequence: history.count, token: token)), updates)
    }

    private func leave(_ id: UUID) { viewers[id] = nil }

    private func play() {
        let events = unplayed
        guard !events.isEmpty else { return }
        unplayed = []
        Task {
            for event in events.flatMap(\.inPieces) {
                try? await Task.sleep(for: pace)
                publish([event])
            }
        }
    }

    private func publish(_ events: [ConversationEvent]) {
        for event in events {
            switch event {
            case .record(let record):
                records[record.id] = record
                wait.follow(record)
            case .removed(let id): records[id] = nil
            case .textDelta, .settings, .ended, .historyLoaded, .unknown: break
            }
        }
        let change = deriver.apply(events)
        guard change != ConversationChange() else { return }
        let update = ConversationUpdate(sequence: history.count + 1, change: change)
        history.append(update)
        for viewer in viewers.values { viewer.yield(update) }
    }

    /// Shows a changed wait to every device, and wakes when it ends.
    private func waitChanged() {
        if deriver.view.settings.continuesAt != wait.continuesAt { change { $0.continuesAt = wait.continuesAt } }
        waking?.cancel()
        guard let date = wait.wakesAt else { return }
        waking = Task {
            await sleep(date)
            if !Task.isCancelled { wake() }
        }
    }

    private func wake() {
        switch wait.release() {
        case .messages(let ids):
            for id in ids {
                guard let record = records[id], var message = Self.message(of: record) else { continue }
                message.delivery = .seen
                message.waitsUntil = nil
                publish(record, .message(message))
            }
        case .continuation:
            let turn = "continued-\(history.count)"
            publish([.record(.init(id: turn, actor: .graftty, body: .message(.init(text: ConversationLimitWait.continuation, delivery: .seen)))),
                     .record(.init(id: turn + "-started", turnID: turn, actor: .agent, body: .turn(.started))),
                     .record(.init(id: turn + "-answer", turnID: turn, actor: .agent, body: .message(.init(text: "The section on retries is ready.")))),
                     .record(.init(id: turn + "-ended", turnID: turn, actor: .agent, body: .turn(.ended(.completed))))])
        case nil: break
        }
        waitChanged()
    }

    private static func message(of record: ConversationRecord) -> ConversationMessage? {
        if case .message(let message) = record.body { message } else { nil }
    }

    private static func isWaiting(_ message: ConversationMessage) -> Bool {
        if case .held = message.delivery { true } else { message.startsNextTurn }
    }

    private func publish(_ record: ConversationRecord, _ body: ConversationBody) {
        var record = record
        record.body = body
        publish([.record(record)])
    }

    func perform(_ command: ConversationCommand) -> ConversationOutcome {
        switch command {
        case .send(let id, let text, let files, let images, let afterThisTurn):
            let known = records[id].flatMap(Self.message(of:)), delivery = known?.delivery
            if case .held(let blocked?) = delivery { return .refused(blocked) }
            if records[id] == nil || delivery == .held(blocked: nil) || delivery == .failed(retrySafe: true) {
                let names = files.map(\.name) + images.map { _ in "Image" }
                let waitsUntil: Date?
                if known?.waitsUntil == nil { waitsUntil = wait.hold(id) } else {
                    wait.sendNow(id)
                    waitsUntil = nil
                }
                let now = afterThisTurn ? ConversationMessage.Delivery.queued : .seen
                let message = ConversationMessage(text: text, submissionID: id, delivery: waitsUntil == nil ? now : .held(blocked: nil),
                                                  startsNextTurn: waitsUntil == nil && afterThisTurn,
                                                  attachments: names.isEmpty ? known?.attachments ?? [] : names, waitsUntil: waitsUntil)
                publish([.record(.init(id: id, actor: .user, at: Date(), body: .message(message)))])
                waitChanged()
            }
        case .edit(let id, let text):
            guard let record = records[id], case .message(var message) = record.body, message.startsNextTurn else { return Self.alreadySeen }
            message.text = text
            publish(record, .message(message))
        case .takeBack(let id):
            guard let message = records[id].flatMap(Self.message(of:)), Self.isWaiting(message) else { return Self.alreadySeen }
            publish([.removed(id: id)])
            wait.takeBack(id)
            waitChanged()
        case .answer(let askID, _, let decision, _, let note):
            guard let record = records[askID], case .ask(var ask) = record.body else { return .refused("This question is gone.") }
            if case .answered(let summary) = ask.state { return .alreadyAnswered(summary: summary) }
            ask.state = .answered(summary: Self.summary(decision, note: note))
            publish(record, .ask(ask))
        case .stop, .forceStop:
            publish([.record(.init(id: "stop-\(history.count)", actor: .agent, body: .turn(.ended(.stopped))))])
        case .stopTask(let id):
            guard let record = records[id], case .task(var task) = record.body else { return .refused("This task is gone.") }
            task.isRunning = false
            publish(record, .task(task))
        case .setModel(let model): change { $0.model = model }
        case .setEffort(let effort): change { $0.effort = effort }
        case .setMode(let mode): change { $0.mode = mode }
        case .continueAfterLimit(let isPlanned):
            let outcome = wait.plan(isPlanned)
            waitChanged()
            return outcome
        case .read, .runInChat, .openInTerminal: break
        case .unknown: return .refused("This sample can't do that.")
        }
        return .accepted
    }

    private func change(_ edit: (inout ConversationSettings) -> Void) {
        var settings = deriver.view.settings
        edit(&settings)
        publish([.settings(settings)])
    }

    private static func summary(_ decision: AgentChatDecision, note: String?) -> String {
        switch decision {
        case .accept: "Approved"
        case .acceptForSession: "Approved for this session"
        case .decline: "Declined"
        case .cancel: "Cancelled"
        case .answers(let answers):
            answers.isEmpty ? note ?? "" : answers.sorted { $0.key < $1.key }.flatMap(\.value).joined(separator: ", ")
        }
    }

    func detail(_ id: String, offset: Int) -> Data? {
        if id.hasSuffix(".png") { return Self.image.map { $0.dropFirst(offset) } }
        guard case .step(let step)? = records[id]?.body, step.outputBytes > 0 else { return nil }
        let line = Data("The sample printed this line.\n".utf8)
        let end = min(step.outputBytes, offset + Self.detailPartBytes)
        guard offset < end else { return Data() }
        return Data((offset..<end).map { line[$0 % line.count] })
    }
}

private extension ConversationLimitWait {
    mutating func follow(_ record: ConversationRecord) {
        if case .usageLimit(let resetsAt)? = record.failureCause { limitReached(resetsAt: resetsAt) }
    }
}

private extension ConversationEvent {
    var startsTurn: Bool {
        if case .record(let record) = self, case .turn(.started) = record.body { true } else { false }
    }

    /// An agent's message as it arrives while the agent writes it.
    var inPieces: [ConversationEvent] {
        guard case .record(let record) = self, record.actor == .agent, case .message(let message) = record.body else { return [self] }
        var rest = message.text[...], pieces: [ConversationEvent] = []
        while !rest.isEmpty {
            pieces.append(.textDelta(id: record.id, delta: String(rest.prefix(40))))
            rest = rest.dropFirst(40)
        }
        return pieces + [self]
    }
}
