import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

/// One made-up session, which a real helper gets from a stand-in for Claude, and the terminal connection from a made-up terminal.
@Suite(.timeLimit(.minutes(2)))
struct ClaudeTerminalAndHelperTests {
    private let prompt = "11111111-1111-4111-8111-111111111111"
    private let question = "Which one?"
    private var questions: [String: Any] {
        ["questions": [["question": question, "header": "Pick", "options": [["label": "A", "description": "a"], ["label": "B", "description": "b"]]]]]
    }

    private func answer(_ id: String, _ decision: AgentChatDecision) -> ConversationCommand {
        .answer(askID: id, answerID: "answer-\(id)", decision: decision, mode: nil, note: nil)
    }
    private var message: ConversationCommand { .send(id: prompt, text: "Hello", files: [], images: [], afterThisTurn: false) }

    private func throughTheHelper() async throws -> [[ConversationRequest]] {
        let folder = try makeTempDir(prefix: "chat-both").resolvingSymlinksInPath()
        let claude = try StandInClaude(in: folder)
        var configuration = ChatHelperConfiguration(
            sessionID: UUID().uuidString.lowercased(), claude: claude.executable, directory: folder.path,
            environment: ["PATH": "/usr/bin:/bin", "CLAUDE_CONFIG_DIR": folder.path], helperBundle: folder, build: "1.2.3", stateDirectory: folder)
        configuration.patience.toEnd = .milliseconds(500)
        let helper = ChatHelper(configuration: configuration), links = Links(helper)
        try await helper.start()
        do {
            let connection = ClaudeDirectConnection(open: { try links.open() }, transcript: { nil })
            let viewer = TerminalViewer(try await connection.start())
            func result(_ id: String, _ text: String, _ more: [String: Any] = [:]) -> [String: Any] {
                ["type": "user", "uuid": "result-\(id)", "message": ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": "call-\(id)", "content": text]]]].merging(more) { $1 }
            }
            var steps: [[ConversationRequest]] = []
            #expect(await connection.perform(message) == .accepted)
            try await eventually { claude.messages() == [prompt] }
            try claude.take(prompt)
            try claude.run("m1", "touch a")
            try claude.ask("m1", "Bash", ["command": "touch a"])
            try await eventually { viewer.ask("m1:0-approval") != nil }
            steps.append(viewer.view.requests)
            #expect(await connection.perform(answer("m1:0-approval", .accept)) == .accepted)
            try claude.say(result("m1", "made"))
            try claude.say(["type": "assistant", "uuid": "u-m2", "message": ["id": "m2", "content": [
                ["type": "tool_use", "id": "call-m2", "name": "AskUserQuestion", "input": questions]]]])
            try claude.ask("m2", "AskUserQuestion", questions)
            try await eventually { viewer.ask("m2:0") != nil }
            steps.append(viewer.view.requests)
            #expect(await connection.perform(answer("m2:0", .answers([question: ["B"]]))) == .accepted)
            try claude.say(result("m2", "B", ["tool_use_result": ["answers": [question: "B"]]]))
            try claude.write("m3", "All done.")
            try claude.finish()
            try await eventually { viewer.latest(prompt + "-ended") != nil }
            steps.append(viewer.view.requests)
            await connection.stop()
            await helper.shutDown()
            return steps
        } catch {
            await helper.shutDown()
            throw error
        }
    }

    private func throughTheTerminal() async throws -> [[ConversationRequest]] {
        let claude = try TerminalClaude(), connection = try claude.connect()
        let viewer = TerminalViewer(try await connection.start())
        func requests(ifSeen id: String) async throws -> [ConversationRequest] {
            await connection.tick()
            try await eventually { viewer.latest(id) != nil }
            return viewer.view.requests
        }
        claude.whenSubmitted { claude, text in
            claude.set(.busy)
            try? claude.save([claude.asked("claude-knows-it-as-this", text)])
        }
        var steps: [[ConversationRequest]] = []
        #expect(await connection.perform(message) == .accepted)
        try claude.save([claude.uses("m1", "Bash", ["command": "touch a"])])
        claude.set(.waiting)
        try await claude.hook("r1", "Bash", ["command": "touch a"])
        steps.append(try await requests(ifSeen: "m1:0-approval"))
        #expect(await connection.perform(answer("m1:0-approval", .accept)) == .accepted)
        #expect(await claude.registry.poll(requestID: "r1", secret: "s") == .allow)
        try claude.save([claude.returned("m1", "made"), claude.uses("m2", "AskUserQuestion", questions)])
        try await claude.hook("r2", "AskUserQuestion", questions)
        steps.append(try await requests(ifSeen: "m2:0"))
        #expect(await connection.perform(answer("m2:0", .answers([question: ["B"]]))) == .accepted)
        #expect(await claude.registry.poll(requestID: "r2", secret: "s") == .answers([question: "B"]))
        try claude.save([claude.returned("m2", "B", ["toolUseResult": ["answers": [question: "B"]]]), claude.wrote("m3", "All done.")])
        claude.set(.idle)
        steps.append(try await requests(ifSeen: prompt + "-ended"))
        await connection.stop()
        return steps
    }

    @Test("@spec CHAT-10.13: When the user sends a message, allows a command and answers a question in Chat, the application shall show equal requests at every step for a Claude that runs in Chat and for one that runs in its terminal.")
    func bothWaysGiveEqualRequests() async throws {
        let helper = try await throughTheHelper(), terminal = try await throughTheTerminal()
        #expect(helper.count == 3)
        for (direct, typed) in zip(helper, terminal) { #expect(direct == typed) }
    }
}
