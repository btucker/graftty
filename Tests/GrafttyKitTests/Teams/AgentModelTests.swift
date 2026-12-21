import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct AgentModelTests {
    @Test("@spec AGENT-5.36: When launching Codex, Claude, or Antigravity, the application shall pass an explicit model as one literal option value for that launch and omit the option by default.", arguments: TeamHookRuntime.allCases, [false, true])
    func providerArguments(provider: TeamHookRuntime, override: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent(provider.executable)
        try "#!/bin/sh\nprintf '%s\\0' \"$GRAFTTY_MANAGED_AGENT_ID\" \"$GRAFTTY_ASSIGNMENT_ID\" \"$@\"\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let model = "test/model's \"value\" $(echo wrong); *"
        let prompt = "--task '$(false)'\n\n"
        var agent = ManagedAgent(name: "Test", provider: provider, parent: nil)
        agent.paneSessionID = PaneSessionID()
        if override {
            agent.launchModel = model
            agent.launchEffort = "high"
        }
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: provider, prompt: prompt,
            exactCommand: nil, managedAgent: agent, promptDirectory: root)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let args = data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        var expected = [agent.id, agent.assignmentID.uuidString]
        if override {
            expected += ["--model", model]
            expected += provider == .codex ? ["-c", "model_reasoning_effort=\"high\""] : ["--effort", "high"]
        }
        let task = agent.launchPrompt(prompt)
        expected += provider == .antigravity ? ["--prompt-interactive=" + task] : ["--", task]
        #expect(args == expected)
    }

    @Test("@spec AGENT-5.37: When a paired client selects a model for a new or existing worktree, the application shall use a distinct request type so older hosts cannot discard the selection.")
    func viewerRequests() throws {
        for type in ["add_agent_with_model", "create_with_model"] {
            let json: [String: Any] = ["type": type, "worktreeID": "w", "operationID": UUID().uuidString,
                "model": "chosen", "agent": ["model": "chosen"], "repositoryID": "repo",
                "worktreeName": "w", "branchName": "b"]
            var missing = json
            missing["model"] = nil
            missing["agent"] = nil
            let malformed = try JSONSerialization.data(withJSONObject: missing)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(WorktreeManagementRequest.self, from: malformed) }
            let data = try JSONSerialization.data(withJSONObject: json)
            let request = try JSONDecoder().decode(WorktreeManagementRequest.self, from: data)
            let encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
            #expect(encoded["type"] as? String == type)
            let agent = encoded["agent"] as? [String: Any] ?? encoded
            #expect(agent["model"] as? String == "chosen")
        }
    }
}
