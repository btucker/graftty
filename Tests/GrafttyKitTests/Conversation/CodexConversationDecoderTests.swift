import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("Codex's messages")
struct CodexConversationDecoderTests {
    typealias JSON = [String: Any]

    private static let thread = "00000000-0000-4000-8000-000000000001"

    /// Everything that a sample led to, and the view that a device draws from it.
    private struct Run {
        var decoder: CodexConversationDecoder
        var events: [ConversationEvent] = []
        var deriver = ConversationDeriver()

        init(thread: String = CodexConversationDecoderTests.thread) { decoder = .init(threadID: thread) }

        mutating func add(_ new: [ConversationEvent]) {
            events += new
            _ = deriver.apply(new)
        }

        mutating func send(_ message: String) { add(decoder.decode(Data(message.utf8))) }

        var records: [ConversationRecord] { events.compactMap { if case .record(let record) = $0 { record } else { nil } } }
        /// Each record as it ended up, in the order they began.
        var latest: [ConversationRecord] {
            var order: [String] = [], last: [String: ConversationRecord] = [:]
            for record in records { if last.updateValue(record, forKey: record.id) == nil { order.append(record.id) } }
            return order.compactMap { last[$0] }
        }
        var messages: [(text: String, final: ConversationMessage.Evidence?)] {
            latest.compactMap { if $0.actor == .agent, case .message(let message) = $0.body { (message.text, message.finalAnswer) } else { nil } }
        }
        var steps: [ConversationStep] { latest.compactMap { if case .step(let step) = $0.body { step } else { nil } } }
        var asks: [ConversationAsk] { latest.compactMap { if case .ask(let ask) = $0.body { ask } else { nil } } }
        var ends: [(reason: ConversationTurn.Reason, cause: ConversationFailureCause?)] {
            latest.compactMap { if case .turn(.ended(let reason)) = $0.body { (reason, $0.failureCause) } else { nil } }
        }
        func record(_ id: String) -> ConversationRecord? { latest.last { $0.id == id } }
    }

    private static let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Samples/codex-0.180.0")

    private func play(_ name: String, until: Int = .max) throws -> Run {
        var run = Run()
        for line in try Data(contentsOf: Self.folder.appendingPathComponent(name + ".jsonl")).split(separator: UInt8(ascii: "\n")).prefix(until) {
            let message = try #require(try JSONSerialization.jsonObject(with: Data(line)) as? JSON)
            if let reply = message["result"] as? JSON {
                let history = run.decoder.history(reply)
                run.add(try #require(history))
            } else if message["method"] != nil {
                run.add(run.decoder.decode(Data(line)))
            }
        }
        return run
    }

    private func started(_ turn: String = "t1") -> Run {
        var run = Run(thread: "main")
        run.add(run.decoder.history(["cwd": "/work/project", "thread": ["id": "main", "turns": [JSON]()]]) ?? [])
        run.send(#"{"method":"turn/started","params":{"threadId":"main","turn":{"id":"\#(turn)","status":"inProgress"}}}"#)
        return run
    }

    private func item(_ item: String, done: Bool = true, turn: String = "t1", thread: String = "main") -> String {
        #"{"method":"item/\#(done ? "completed" : "started")","params":{"threadId":"\#(thread)","turnId":"\#(turn)","item":\#(item)}}"#
    }

    private func end(_ turn: String = "t1", _ status: String = "completed", error: String = "null", thread: String = "main") -> String {
        #"{"method":"turn/completed","params":{"threadId":"\#(thread)","turn":{"id":"\#(turn)","status":"\#(status)","error":\#(error),"completedAt":1000}}}"#
    }

    // MARK: Every kind has an answer

    @Test("@spec CHAT-5.1: The application shall decide for each notification, request and item type of Codex 0.180.0 whether Chat shows it, hides it for a stated reason, or reports it as not supported.")
    func everyKindIsListed() throws {
        let names = try JSONDecoder().decode([String: Set<String>].self, from: Data(contentsOf: Self.folder.appendingPathComponent("protocol.json")))
        #expect(Set(CodexConversationProtocol.notifications.keys) == names["notifications"])
        #expect(Set(CodexConversationProtocol.requests.keys) == names["requests"])
        #expect(Set(CodexConversationProtocol.items.keys) == names["items"])
        for table in [CodexConversationProtocol.notifications, CodexConversationProtocol.requests, CodexConversationProtocol.items] {
            for case .hidden(let reason) in table.values { #expect(!reason.isEmpty) }
        }
    }

    @Test(arguments: ["requests", "session", "subagent", "late-client", "limit-and-queue", "hook", "tools", "files"])
    func recordedSessionsHaveNothingUnknown(name: String) throws {
        let run = try play(name)
        #expect(!run.records.isEmpty)
        for event in run.events {
            if case .unknown(let kind) = event { Issue.record("\(kind)") }
            if case .record(let record) = event, case .unknown(let kind) = record.body { Issue.record("\(kind)") }
        }
    }

    @Test("@spec CHAT-5.2: When Codex sends a message of a kind this version does not know, the application shall show it one time for each turn and continue.")
    func unknownKindsShowOnce() {
        var run = started()
        for _ in 0..<3 { run.send(#"{"method":"hologram/delta","params":{"threadId":"main"}}"#) }
        run.send(#"{"method":"hologram/ask","id":4,"params":{"threadId":"main"}}"#)
        run.send(item(#"{"type":"hologram","id":"h"}"#))
        run.send(item(#"{"type":"agentMessage","id":"a","text":"Still here.","phase":"final_answer"}"#))
        let unknown = run.latest.compactMap { if case .unknown(let kind) = $0.body { kind } else { nil } }
        #expect(unknown == ["hologram/delta", "hologram/ask", "hologram"])
        #expect(run.messages.map(\.text) == ["Still here."])
    }

    @Test func unknownItemsShowOncePerTurn() {
        var run = started()
        for id in ["h", "i"] { run.send(item(#"{"type":"hologram","id":"\#(id)"}"#)) }
        run.send(end())
        run.send(#"{"method":"turn/started","params":{"threadId":"main","turn":{"id":"t2","status":"inProgress"}}}"#)
        run.send(item(#"{"type":"hologram","id":"j"}"#, turn: "t2"))
        let turns = run.latest.compactMap { if case .unknown = $0.body { $0.turnID } else { nil } }
        #expect(turns == ["t1", "t2"])
    }

    // MARK: Messages and turns

    @Test("@spec CHAT-5.3: When Codex marks a message as its final answer, the application shall report it as the final answer, and no other message.")
    func finalAnswers() throws {
        let run = try play("requests")
        #expect(run.messages.contains { $0.text.contains("Part A.") && $0.final == nil })
        #expect(run.messages.contains { $0.text.contains("Part B.") && $0.final == .reported })
        let session = try play("session")
        #expect(session.messages.contains { $0.text.contains("look at the folder") && $0.final == nil })
    }

    @Test("@spec CHAT-5.4: When a stop hook makes Codex continue, the application shall keep the answer before the hook, show what the hook said, and show the answer after it.")
    func stopHook() throws {
        let run = try play("hook", until: 21)
        #expect(run.messages.map(\.text) == ["First final.", "Second final."])
        #expect(run.latest.contains { if case .notice(let notice) = $0.body { notice.text.contains("Please also check the tests.") } else { false } })
        #expect(run.ends.map(\.reason) == [.completed])
    }

    @Test("@spec CHAT-5.5: When a Codex conversation is opened again, the application shall give its records the same IDs as when they arrived live.")
    func historyAgreesWithLive() throws {
        let live = try play("hook", until: 21), both = try play("hook")
        #expect(Set(live.latest.map(\.id)) == Set(both.latest.map(\.id)))
        #expect(both.deriver.view.requests.count == 1)
    }

    @Test("@spec CHAT-5.6: When Codex starts a turn for a message, the application shall report the message before the turn and name it as the cause.")
    func messageComesBeforeItsTurn() throws {
        var run = started()
        #expect(run.records.isEmpty)
        run.send(item(#"{"type":"contextCompaction","id":"c"}"#))
        run.send(item(#"{"type":"userMessage","id":"u","clientId":"mine","content":[{"type":"text","text":"Hello"},{"type":"localImage","path":"/x/a.png"}]}"#, done: false))
        run.send(item(#"{"type":"userMessage","id":"u","clientId":"mine","content":[{"type":"text","text":"Hello"},{"type":"localImage","path":"/x/a.png"}]}"#))
        try #require(run.records.map(\.id) == ["mine", "t1-started", "c"])
        #expect(run.records[1].causeID == "mine")
        guard case .message(let message) = run.records[0].body else { return #expect(Bool(false)) }
        #expect(message == .init(text: "Hello", submissionID: "mine", delivery: .seen, attachments: ["Image"]))
        #expect(run.decoder.hasRead("mine"))
    }

    @Test func teamMessagesAreFromTheirSender() {
        var run = started()
        let text = WorktreePromptContent.peerMessage(from: "/work/other", text: "Please look.")
        let output = String(decoding: try! JSONSerialization.data(withJSONObject: [text]), as: UTF8.self).dropFirst().dropLast()
        run.send(item(#"{"type":"functionCallOutput","id":"f","namespace":"graftty","name":"graftty_team_message","output":\#(output)}"#))
        let message = run.deriver.view.requests.flatMap(\.rows).compactMap { if case .message(let record) = $0.content { record } else { nil } }.first
        guard case .peer = message?.actor else { return #expect(Bool(false)) }
    }

    @Test("@spec CHAT-5.7: When a Codex turn ends, the application shall report whether it completed, was stopped or failed, with the words of Codex.")
    func endsOfTurns() throws {
        let run = try play("requests")
        let failures = run.ends.filter { if case .failed = $0.reason { true } else { false } }
        #expect(failures.count == 2)
        guard case .failed(let words) = failures.first?.reason else { return #expect(Bool(false)) }
        #expect(words.contains("usage limit"))
        #expect(try play("limit-and-queue").ends.contains { $0.reason == .stopped })
        var lost = Run(thread: "main")
        lost.add(lost.decoder.history(["thread": ["id": "main", "status": ["type": "idle"], "turns": [["id": "t", "status": "inProgress", "items": [JSON]()] as JSON]] as JSON]) ?? [])
        #expect(lost.ends.map(\.reason) == [.cutOff])
    }

    @Test("@spec CHAT-5.8: When a Codex turn stops at a usage limit, the application shall report the limit, and its reset time only when Codex reported a limit that is used up.")
    func usageLimits() throws {
        func limit(_ used: Int, _ rest: String = "") -> String {
            #"{"method":"account/rateLimits/updated","params":{"rateLimits":{"limitId":"codex","primary":{"usedPercent":\#(used),"resetsAt":5000},"secondary":{"usedPercent":10,"resetsAt":9000}\#(rest)}}}"#
        }
        let error = #"{"message":"Limit","codexErrorInfo":"usageLimitExceeded"}"#
        var run = started()
        run.send(limit(40))
        run.send(end("t1", "failed", error: error))
        #expect(run.ends.map(\.cause) == [.usageLimit(resetsAt: nil)])
        run.send(limit(100))
        #expect(run.ends.map(\.cause) == [.usageLimit(resetsAt: Date(timeIntervalSince1970: 5000))])
        var noCredits = started()
        noCredits.send(limit(100, #","rateLimitReachedType":"workspace_owner_credits_depleted""#))
        noCredits.send(end("t1", "failed", error: error))
        #expect(noCredits.ends.map(\.cause) == [.usageLimit(resetsAt: nil)])
        #expect(try play("limit-and-queue").ends.contains { if case .usageLimit(_?) = $0.cause { true } else { false } })
    }

    @Test("@spec CHAT-5.9: When a Codex turn fails because nobody is signed in, the application shall report that, and report no cause that Codex did not name.")
    func signedOut() throws {
        #expect(try play("requests").ends.last { if case .failed = $0.reason { true } else { false } }?.cause == .signedOut)
        for (info, cause) in [(#""unauthorized""#, ConversationFailureCause.signedOut), (#""serverOverloaded""#, nil), ("null", nil), (#"{"httpConnectionFailed":{"httpStatusCode":503}}"#, nil)] {
            var run = started()
            run.send(end("t1", "failed", error: #"{"message":"You are signed out. 401 usage limit","codexErrorInfo":\#(info)}"#))
            #expect(run.ends.map(\.cause) == [cause])
        }
    }

    @Test(arguments: [("2000", true), ("null", false)]) func aFinishedMessageInARunningTurnIsComplete(completedAt: String, isComplete: Bool) throws {
        var run = Run(thread: "main")
        let item = #"{"type":"agentMessage","id":"a","text":"I will look.","startedAtMs":1000,"completedAtMs":\#(completedAt)}"#
        let reply = #"{"thread":{"id":"main","status":{"type":"active"},"turns":[{"id":"t","status":"inProgress","items":[\#(item)]}]}}"#
        let history = run.decoder.history(try #require(try JSONSerialization.jsonObject(with: Data(reply.utf8)) as? JSON))
        run.add(try #require(history))
        let record = try #require(run.record("a"))
        #expect(record.body == .message(.init(text: "I will look.", isComplete: isComplete)))
    }

    // MARK: Steps and results

    @Test("@spec CHAT-5.10: When a command of Codex ends, the application shall report its exit status, its output and whether it failed or was refused.")
    func commands() throws {
        let failed = try #require(try play("requests").steps.first { $0.command != nil })
        #expect(failed.exitStatus == 3)
        #expect(failed.state == .failed)
        #expect(failed.outputTail == "one\ntwo\n")
        #expect(failed.command?.hasPrefix("printf") == true)
        #expect(try play("session").steps.contains { $0.command != nil && $0.state == .stopped })
    }

    @Test("@spec CHAT-5.11: When Codex reports the changes of a turn, the application shall report one result for the turn with the changed files and serve its whole diff.")
    func changedFiles() throws {
        let run = try play("files")
        let results = run.latest.filter { if case .result = $0.body { true } else { false } }
        let record = try #require(results.first)
        #expect(results.count == 1)
        #expect(record.body == .result(.init(kind: .files, title: "1 file changed", target: "notes.txt", added: 2, removed: 0)))
        #expect(run.decoder.text(of: record.id)?.contains("+second line") == true)
        #expect(run.steps.first { $0.tool == "Edit" }?.paths == ["notes.txt"])
        // Codex does not save that diff, so a conversation that is opened again has it from its steps.
        var old = Run(thread: "main")
        let change: JSON = ["path": "/work/project/b.txt", "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-a\n+b\n"]
        let items: [JSON] = [["type": "fileChange", "id": "e", "status": "completed", "changes": [change]]]
        old.add(old.decoder.history(["cwd": "/work/project", "thread": ["id": "main", "turns": [["id": "t", "status": "completed", "items": items] as JSON]] as JSON]) ?? [])
        #expect(old.record("t-files")?.body == .result(.init(kind: .files, title: "1 file changed", target: "b.txt", added: 1, removed: 1)))
    }

    @Test(arguments: [
        ("/bin/zsh -lc 'ls -a'", "ls -a"), (#"bash -c "echo 'a\\n' \"b\" \$HOME""#, #"echo 'a\n' "b" $HOME"#),
        (#"sh -c "echo $HOME""#, #"sh -c "echo $HOME""#), ("zsh -lc 'a' && b", "zsh -lc 'a' && b"), ("ls", "ls"),
    ])
    func commandsShowWithoutTheirShell(command: String, shown: String) {
        #expect(CodexConversationAsk.withoutShell(command) == shown)
    }

    @Test func pathsInDiffs() {
        let diff = "diff --git a/old b.txt b/new name.txt\nsimilarity index 100%\nrename from old b.txt\nrename to new name.txt\ndiff --git a/gone.txt b/gone.txt\n--- a/gone.txt\n+++ /dev/null\n@@ -1 +0,0 @@\n--- a/not a file\n"
        #expect(CodexFileChange.paths(in: diff) == ["new name.txt", "gone.txt"])
    }

    @Test func pathsInDiffsOfFilesWithWindowsLineEnds() {
        let diff = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n@@ -0,0 +1,2 @@\n+one\r\n+two\r\ndiff --git a/b.txt b/b.txt\n--- a/b.txt\n+++ b/b.txt\n@@ -0,0 +1 @@\n+x\n"
        #expect(CodexFileChange.paths(in: diff) == ["a.txt", "b.txt"])
    }

    @Test("@spec CHAT-5.12: When Codex updates its checklist, the application shall show the newest list one time for each turn.")
    func checklists() {
        var run = started()
        for status in ["pending", "completed"] {
            run.send(#"{"method":"turn/plan/updated","params":{"threadId":"main","turnId":"t1","explanation":null,"plan":[{"step":"Read","status":"completed"},{"step":"Write","status":"\#(status)"}]}}"#)
        }
        #expect(run.steps.map(\.summary) == ["Checklist: 2 of 2 done"])
        #expect(run.steps.first?.outputTail == "✓ Read\n✓ Write")
    }

    @Test("@spec CHAT-5.13: When a turn of Codex ends while one of its commands still runs, the application shall show that command as a running task that can be stopped, until it ends.")
    func backgroundCommands() throws {
        var run = try play("session")
        #expect(run.latest.contains { if case .task(let task) = $0.body { !task.isRunning } else { false } })
        run = started()
        run.send(item(#"{"type":"commandExecution","id":"c","command":"/bin/zsh -lc 'sleep 60'","status":"inProgress"}"#, done: false))
        run.send(end())
        #expect(run.record("c-task")?.body == .task(.init(name: "sleep 60", isRunning: true, canStop: true)))
        #expect(run.decoder.work("c-task") == .command(itemID: "c", threadID: "main"))
        run.send(item(#"{"type":"commandExecution","id":"c","command":"/bin/zsh -lc 'sleep 60'","status":"completed","exitCode":0}"#))
        #expect(run.record("c-task")?.body == .task(.init(name: "sleep 60", isRunning: false, exitStatus: 0)))
        #expect(run.decoder.work("c-task") == nil)
    }

    @Test("@spec CHAT-5.14: When the own reviewer of Codex approves a step, the application shall name that reviewer on the step.")
    func reviewer() {
        var run = started()
        run.send(item(#"{"type":"commandExecution","id":"c","command":"ls","status":"inProgress"}"#, done: false))
        run.send(#"{"method":"item/autoApprovalReview/completed","params":{"threadId":"main","turnId":"t1","targetItemId":"c","review":{"status":"approved"}}}"#)
        run.send(item(#"{"type":"commandExecution","id":"c","command":"ls","status":"completed","exitCode":0}"#))
        #expect(run.steps.map(\.approvedBy) == ["Codex’s reviewer"])
    }

    // MARK: Requests

    @Test("@spec CHAT-5.15: When Codex asks to run a command, the application shall show the command, its folder and the reason, and offer to allow it for the session only when Codex offers that.")
    func commandApproval() throws {
        func ask(_ decisions: String) -> Run {
            var run = started()
            run.send(#"{"method":"item/commandExecution/requestApproval","id":0,"params":{"kind":"command","threadId":"main","turnId":"t1","itemId":"c","reason":"May I?","command":"/bin/zsh -lc 'ls -a'","cwd":"/work/project","availableDecisions":\#(decisions)}}"#)
            return run
        }
        let permanent = #"["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["ls"]}},"cancel"]"#
        #expect(ask(permanent).asks == [.init(kind: .approval, why: "May I?", command: "ls -a", folder: "/work/project")])
        #expect(ask(#"["accept","acceptForSession","decline"]"#).asks.first?.sessionRule == "ls -a")
        #expect(ask(#"["cancel"]"#).asks.first?.answerableInChat == false)
        let request = try #require(ask(permanent).decoder.request("t1-ask-0"))
        #expect(try request.answer(.accept, note: nil).result["decision"] as? String == "accept")
        #expect(try request.answer(.decline, note: "No").result["decision"] as? String == "decline")
        #expect(throws: CodexConversationAsk.Refusal.self) { try request.answer(.acceptForSession, note: nil) }
        #expect(throws: CodexConversationAsk.Refusal.self) { try request.answer(.accept, note: "But") }
    }

    @Test("@spec CHAT-5.16: When Codex asks to change files, the application shall show the whole change.")
    func fileApproval() throws {
        let run = try play("limit-and-queue", until: 94)
        let ask = try #require(run.asks.last)
        #expect(ask.kind == .approval && ask.state == .open)
        #expect(ask.diff == "--- /dev/null\n+++ b/notes.txt\n@@ -0,0 +1,2 @@\n+first line\n+second line\n")
        #expect(ask.sessionRule == "Changes to notes.txt")
    }

    @Test("@spec CHAT-5.17: When Codex asks for more permissions, the application shall name each one, and shall not offer an answer when it cannot name one.")
    func permissions() throws {
        let run = try play("session", until: 28)
        let ask = try #require(run.asks.last)
        #expect(ask.why == "Need the other folder\nAccess to the internet.\nChange /work/other.")
        #expect(ask.sessionRule == "Access to the internet. Change /work/other.")
        #expect(ask.answerableInChat)
        let id = try #require(run.latest.last { if case .ask = $0.body { true } else { false } }?.id)
        let request = try #require(run.decoder.request(id))
        let once = try request.answer(.accept, note: nil).result, never = try request.answer(.decline, note: nil).result
        #expect(once["scope"] as? String == "turn")
        #expect((once["permissions"] as? JSON)?["network"] != nil)
        #expect((never["permissions"] as? JSON)?.isEmpty == true)
        #expect(try request.answer(.acceptForSession, note: nil).result["scope"] as? String == "session")
        var odd = started()
        odd.send(#"{"method":"item/permissions/requestApproval","id":0,"params":{"threadId":"main","turnId":"t1","itemId":"p","permissions":{"network":{"enabled":true},"camera":{"enabled":true}}}}"#)
        #expect(odd.asks.first?.answerableInChat == false)
    }

    /// The two requests of Codex that can ask for more permissions.
    private func requests(for permissions: String, environment: String = "null") -> [ConversationAsk] {
        var run = started()
        run.send(#"{"method":"item/permissions/requestApproval","id":0,"params":{"threadId":"main","turnId":"t1","itemId":"p","environmentId":\#(environment),"permissions":\#(permissions)}}"#)
        run.send(#"{"method":"item/commandExecution/requestApproval","id":1,"params":{"threadId":"main","turnId":"t1","itemId":"c","command":"make","environmentId":\#(environment),"additionalPermissions":\#(permissions)}}"#)
        return run.asks
    }

    @Test(arguments: [
        #""all""#,
        #"{"fileSystem":{"write":["/work/other"]},"network":"all"}"#,
        #"{"network":{"enabled":true,"hosts":["example.com"]}}"#,
        #"{"network":{"enabled":"always"},"fileSystem":{"write":["/work/other"]}}"#,
        #"{"network":{"enabled":true},"fileSystem":["/work/other"]}"#,
        #"{"fileSystem":{"write":["/work/other"],"execute":["/work/tool"]}}"#,
        #"{"fileSystem":{"write":["/work/other"],"read":"/work"}}"#,
        #"{"fileSystem":{"read":["/work/other"],"write":["/work/one",7]}}"#,
        #"{"fileSystem":{"write":["/work/other"],"entries":"all"}}"#,
        #"{"fileSystem":{"write":["/work/other"],"entries":["/work"]}}"#,
        #"{"fileSystem":{"write":["/work/other"],"globScanMaxDepth":"all"}}"#,
        #"{"fileSystem":{"entries":[{"access":"write","path":{"type":"path","path":"/work/other"},"follows":true}]}}"#,
        #"{"fileSystem":{"entries":[{"access":"write","path":{"type":"path","path":"/work/other","pattern":"/**"}}]}}"#,
        #"{"fileSystem":{"entries":[{"access":"write","path":{"type":"remote","path":"/work/other"}}]}}"#,
        #"{"fileSystem":{"entries":[{"access":"write","path":{"type":"special","value":{"kind":"tmpdir","subpath":"one"}}}]}}"#,
    ])
    func permissionsThatTheCardCannotShowAreForTheTerminal(permissions: String) {
        #expect(requests(for: permissions).map(\.answerableInChat) == [false, false])
    }

    @Test(arguments: [(3, "Patterns are searched at most 3 folders deep."), (1, "Patterns are searched at most 1 folder deep.")])
    func theSearchDepthOfAPatternHasWords(depth: Int, words: String) {
        let asks = requests(for: #"{"network":null,"fileSystem":{"read":null,"write":null,"globScanMaxDepth":\#(depth),"entries":[{"access":"deny","path":{"type":"glob_pattern","pattern":"/work/**/.env"}},{"access":"read","path":{"type":"special","value":{"kind":"project_roots","subpath":null}}}]}}"#)
        #expect(asks.map(\.why) == Array(repeating: "No access to /work/**/.env.\nRead this project.\n\(words)", count: 2))
        #expect(asks.map(\.answerableInChat) == [true, true])
    }

    @Test("@spec CHAT-5.45: When Codex asks for approval of something outside the local environment, the application shall name the environment.",
          arguments: [(#""build-box""#, "\nIn the environment build-box."), (#""local""#, ""), ("null", "")])
    func anotherEnvironmentIsNamed(environment: String, words: String) {
        let asks = requests(for: #"{"network":{"enabled":true}}"#, environment: environment)
        #expect(asks.map(\.why) == Array(repeating: "Access to the internet.\(words)", count: 2))
    }

    @Test func everyFileOfAnotherEnvironmentIsNotOnThisComputer() {
        let asks = requests(for: #"{"fileSystem":{"entries":[{"access":"write","path":{"type":"special","value":{"kind":"root"}}}]}}"#, environment: #""build-box""#)
        #expect(asks.map(\.why) == Array(repeating: "Change every file on the computer.\nIn the environment build-box.", count: 2))
    }

    @Test("@spec CHAT-5.18: When a tool server of Codex asks for approval or for an answer, the application shall show the tool with its input, or the question with its choices.")
    func toolServers() throws {
        let run = try play("requests", until: 105)
        #expect(run.asks.suffix(2).map(\.kind) == [.approval, .question])
        #expect(run.asks.suffix(2).first?.command == "probe.ask {}")
        #expect(run.asks.suffix(2).first?.sessionRule == "probe.ask")
        #expect(run.asks.last?.questions == [.init(id: "size", text: "Which size?", options: [.init(label: "small"), .init(label: "large")], allowsText: false)])
        let id = try #require(run.latest.last { if case .ask = $0.body { true } else { false } }?.id), request = try #require(run.decoder.request(id))
        #expect((try request.answer(.answers(["size": ["large"]]), note: nil).result["content"] as? [String: String]) == ["size": "large"])
        #expect(try request.answer(.decline, note: nil).result["action"] as? String == "decline")
        var link = started()
        link.send(#"{"method":"mcpServer/elicitation/request","id":0,"params":{"threadId":"main","turnId":"t1","serverName":"s","mode":"url","message":"Open this","url":"https://example.com"}}"#)
        #expect(link.asks.first?.answerableInChat == false)
    }

    @Test(arguments: [
        (#"{"env":{"type":"string","title":"Target"},"name":{"type":"string","title":"Your name"}}"#, "s asks this.\nThis deletes 3 databases.", ["Target", "Your name"]),
        (#"{"name":{"type":"string","title":"Your name","description":"As in the team list"}}"#, "s asks this.\nThis deletes 3 databases.", ["Your name: As in the team list"]),
        (#"{"name":{"type":"string"}}"#, "s asks this.", ["This deletes 3 databases."]),
    ])
    func aFormShowsTheWordsOfItsTool(fields: String, why: String, questions: [String]) throws {
        var run = started()
        run.send(#"{"method":"mcpServer/elicitation/request","id":0,"params":{"threadId":"main","turnId":"t1","serverName":"s","mode":"form","message":"This deletes 3 databases.","requestedSchema":{"type":"object","properties":\#(fields)}}}"#)
        let ask = try #require(run.asks.first)
        #expect(ask.why == why)
        #expect(ask.questions.map(\.text) == questions)
    }

    @Test("@spec CHAT-5.46: When a tool of Codex asks with a form, the application shall mark each field that the tool does not need, and leave out of the answer each one that the user left empty.")
    func fieldsThatTheToolDoesNotNeed() throws {
        func request(required: String) throws -> CodexConversationAsk {
            var run = started()
            run.send(#"{"method":"mcpServer/elicitation/request","id":0,"params":{"threadId":"main","turnId":"t1","serverName":"s","mode":"form","message":"Deploy?","requestedSchema":{"type":"object","properties":{"copies":{"type":"integer"},"size":{"type":"string","enum":["small","large"]}}\#(required)}}}"#)
            let id = try #require(run.latest.last?.id)
            return try #require(run.decoder.request(id))
        }
        let form = try request(required: #","required":["size"]"#), open = try request(required: "")
        #expect(form.ask.questions.map(\.isOptional) == [true, false])
        #expect(open.ask.questions.map(\.isOptional) == [true, true])
        #expect(try form.answer(.answers(["size": ["large"]]), note: nil).result["content"] as? [String: String] == ["size": "large"])
        #expect(try form.answer(.answers(["size": ["large"], "copies": ["2"]]), note: nil).result["content"].map { ($0 as? JSON)?["copies"] as? Int } == 2)
        #expect(throws: CodexConversationAsk.Refusal.self) { try form.answer(.answers(["copies": ["2"]]), note: nil) }
        #expect(throws: CodexConversationAsk.Refusal.self) { try form.answer(.answers(["size": ["large"], "other": ["2"]]), note: nil) }
        #expect(try form.answer(.answers(["size": ["large"]]), note: nil).summary == "size: large", "Both questions show, so the answer names its own")
        #expect(try form.answer(.answers(["size": ["large"], "copies": ["2"]]), note: nil).summary == "2, large")
        let empty = try open.answer(.answers([:]), note: nil)
        #expect(empty.result["action"] as? String == "accept")
        #expect((empty.result["content"] as? JSON)?.isEmpty == true)
        #expect(empty.summary == "Left empty")
    }

    @Test(arguments: [
        (#"{"type":"boolean","title":"Overwrite?","default":true}"#, "Overwrite? (default: Yes)"),
        (#"{"type":"boolean","title":"Overwrite?","default":false}"#, "Overwrite? (default: No)"),
        (#"{"type":"integer","title":"Copies","default":1}"#, "Copies (default: 1)"),
        (#"{"type":"string","title":"Size","oneOf":[{"const":"l","title":"Large"}],"default":"l"}"#, "Size (default: Large)"),
        (#"{"type":"string","title":"Team","default":""}"#, "Team"),
    ])
    func anOptionalFieldNamesItsDefault(field: String, words: String) throws {
        func text(required: String) throws -> String? {
            var run = started()
            run.send(#"{"method":"mcpServer/elicitation/request","id":0,"params":{"threadId":"main","turnId":"t1","serverName":"s","mode":"form","message":"Go?","requestedSchema":{"type":"object","properties":{"one":\#(field)},"required":\#(required)}}}"#)
            return run.asks.first?.questions.first?.text
        }
        #expect(try text(required: "[]") == words)
        #expect(try text(required: #"["one"]"#) == words.components(separatedBy: " (default").first)
    }

    @Test func questionsGoBackWithTheirNote() throws {
        let run = try play("session", until: 7)
        let id = try #require(run.latest.last?.id), request = try #require(run.decoder.request(id))
        #expect(run.asks.first?.questions.first?.options.map(\.label) == ["Blue (Recommended)", "Red"])
        let answer = try request.answer(.answers(["colour": ["Red"]]), note: "Dark")
        #expect((answer.result["answers"] as? [String: [String: [String]]]) == ["colour": ["answers": ["Red", "user_note: Dark"]]])
        #expect(answer.summary == "Red")
    }

    @Test func aNoteCanBeTheWholeAnswer() throws {
        var run = started()
        run.send(#"{"method":"item/tool/requestUserInput","id":0,"params":{"threadId":"main","turnId":"t1","itemId":"q","questions":[{"id":"colour","header":"","question":"Which?","isOther":true,"isSecret":false,"options":[{"label":"Blue","description":""}]},{"id":"size","header":"","question":"How big?","isOther":true,"isSecret":false,"options":[{"label":"Small","description":""}]}]}}"#)
        let request = try #require(run.decoder.request("t1-ask-0"))
        let answer = try request.answer(.answers([:]), note: "Something green")
        #expect((answer.result["answers"] as? [String: [String: [String]]]) == ["colour": ["answers": ["user_note: Something green"]], "size": ["answers": []]])
        #expect(answer.summary == "Something green")
        #expect(throws: CodexConversationAsk.Refusal.self) { try request.answer(.answers([:]), note: nil) }
        #expect(throws: CodexConversationAsk.Refusal.self) { try request.answer(.answers(["colour": ["Blue"]]), note: "And this") }
    }

    @Test("@spec CHAT-5.19: When one step of Codex leads to two requests, the application shall keep them apart by the ID of each request.")
    func requestsHaveTheirOwnIDs() {
        var run = started()
        for id in 0...1 {
            run.send(#"{"method":"item/commandExecution/requestApproval","id":\#(id),"params":{"threadId":"main","turnId":"t1","itemId":"c","approvalId":"a\#(id)","command":"step \#(id)"}}"#)
        }
        run.add(run.decoder.answered("t1-ask-0", summary: "Allowed"))
        #expect(run.asks.map(\.command) == ["step 0", "step 1"])
        #expect(run.asks.map(\.state) == [.answered(summary: "Allowed"), .open])
    }

    @Test("@spec CHAT-5.20: When a request of Codex ends without an answer from Chat, the application shall report it as answered outside Chat when Codex continues, and as interrupted when its turn ends.")
    func answeredElsewhere() throws {
        #expect(try play("session", until: 12).asks.first?.state == .answered(summary: "Answered outside Chat"))
        #expect(try play("limit-and-queue", until: 31).asks.first?.state == .interrupted)
    }

    @Test func aRequestAnsweredElsewhereClosesWhileAnotherWaits() {
        var run = started()
        for id in 0...1 {
            run.send(item(#"{"type":"commandExecution","id":"c\#(id)","command":"ls","status":"inProgress"}"#, done: false))
            run.send(#"{"method":"item/commandExecution/requestApproval","id":\#(id),"params":{"threadId":"main","turnId":"t1","itemId":"c\#(id)","command":"ls"}}"#)
        }
        run.send(#"{"method":"serverRequest/resolved","params":{"threadId":"main","requestId":0}}"#)
        run.send(item(#"{"type":"commandExecution","id":"c0","command":"ls","status":"completed","exitCode":0}"#))
        #expect(run.asks.map(\.state) == [.answered(summary: "Answered outside Chat"), .open])
    }

    @Test("@spec CHAT-5.21: When Codex proposes a plan, the application shall show it as a plan that can only be answered in the terminal, until the next turn starts.")
    func plans() throws {
        let run = try play("session")
        let plan = try #require(run.asks.first { $0.kind == .plan })
        #expect(plan.plan == "# Plan\n\n1. Read\n2. Write\n")
        #expect(!plan.answerableInChat)
        #expect(plan.state == .withdrawn)
    }

    // MARK: Agents that Codex starts

    @Test("@spec CHAT-5.22: When an agent that Codex started asks for approval, the application shall show the request with that agent as its author.")
    func subagents() throws {
        var run = try play("subagent")
        let children = run.decoder.takeSubagentsToFollow()
        let child = try #require(children.first)
        let request = try #require(run.latest.last { if case .ask = $0.body { true } else { false } })
        #expect(request.actor == .subagent(id: child, name: "CHILD: count to three"))
        #expect(run.steps.contains { $0.tool == "Agent" && $0.summary == "CHILD: count to three" })
        #expect(run.record(child + "-task")?.body == .task(.init(name: "CHILD: count to three", isRunning: true, canStop: true)))
        let late = try play("late-client")
        #expect(late.asks.map(\.state) == [.answered(summary: "Answered outside Chat")])
        #expect(late.record(child + "-task")?.body == .task(.init(name: "CHILD: count to three", isRunning: false)))
    }

    @Test func anAgentThatWorksAgainShowsAsRunningAgain() {
        var run = started()
        run.send(item(#"{"type":"agentMessage","id":"a","text":"Starting."}"#))
        run.send(item(#"{"type":"collabAgentToolCall","id":"s","tool":"spawnAgent","status":"completed","prompt":"Count","receiverThreadIds":["child"],"agentsStates":{"child":{"status":"running"}}}"#))
        func running() -> [String] { run.deriver.view.requests.flatMap(\.tasks).map(\.id) }
        #expect(running() == ["child-task"])
        run.send(end("c1", thread: "child"))
        #expect(running().isEmpty)
        run.send(#"{"method":"turn/started","params":{"threadId":"child","turn":{"id":"c2","status":"inProgress"}}}"#)
        #expect(running().count == 1)
        #expect(running().first.flatMap { run.decoder.work($0) } == .subagent(threadID: "child", turnID: "c2"))
        run.send(end("c2", thread: "child"))
        #expect(running().isEmpty)
    }

    // MARK: Settings

    @Test("@spec CHAT-5.23: The application shall report the model, effort, permission mode and context use of Codex, offer no mode with full access, and state that settings also apply in the terminal.")
    func settings() throws {
        var run = try play("session")
        let settings = run.decoder.settings
        #expect(settings.model == "gpt-6-sol")
        #expect(settings.effort == "high")
        #expect(settings.mode == ":workspace")
        #expect(settings.modes.map(\.id) == [":read-only", ":workspace", "plan"])
        #expect((settings.contextUsed ?? 0) > 0)
        #expect(settings.capabilities == ["stop", "stopTask", "setModel", "setEffort", "setMode", "settingsApplyInTerminal"])
        #expect(run.events.contains { if case .settings(let old) = $0 { old.mode == "plan" } else { false } })
        run.add(run.decoder.learn(models: [
            ["model": "m", "displayName": "M", "description": " Fast. ", "hidden": false, "supportedReasoningEfforts": [["reasoningEffort": "low"]]],
            ["model": "n", "displayName": "N", "description": "", "hidden": false], ["model": "secret", "hidden": true],
        ]))
        #expect(run.decoder.settings.models == [.init(id: "m", label: "M", about: "Fast.", efforts: ["low"]), .init(id: "n", label: "N")])
        run.send(#"{"method":"thread/settings/updated","params":{"threadId":"\#(Self.thread)","threadSettings":{"model":"m","sandboxPolicy":{"type":"dangerFullAccess"}}}}"#)
        #expect(run.decoder.settings.mode == "Full access")
    }

    @Test("@spec CHAT-5.24: While Codex has no working suggestions, the application shall not report a suggestion.", arguments: ["requests", "session", "hook"])
    func noSuggestions(name: String) throws {
        var run = try play(name)
        run.send(#"{"method":"thread/prediction/updated","params":{"threadId":"\#(Self.thread)","prediction":"Run the tests"}}"#)
        #expect(!run.events.contains { if case .settings(let settings) = $0 { settings.suggestion != nil } else { false } })
    }
}
