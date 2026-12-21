import Foundation
import Testing
@testable import GrafttyCLI
import GrafttyKit

struct AgentModelCLITests {
    @Test("Explicit launch options require a new host even for the default provider")
    func remoteLaunch() throws {
        let command = try WorktreeAdd.parse(["task", "--remote", "Studio", "--model", "default",
                                             "--role", "review", "--effort", "low"])
        #expect(command.requiredCapabilities.contains(.agentModel))
        let old = ControlCapability.allCases.filter { $0 != .agentModel }.map(\.rawValue)
        #expect(throws: (any Error).self) {
            try CapabilityProbe.require(command.requiredCapabilities, send: { _ in .capabilities(old) })
        }
        let request = command.creationRequest(callerWorktree: "/repo", names: ("task", "task"),
            agentRuntime: nil, resolvedPrompt: "preserve\n")
        let data = try JSONEncoder().encode(request)
        guard case .remoteWorktree(_, .createWithSelection(let options, let selection)) =
                try JSONDecoder().decode(NotificationMessage.self, from: data) else {
            Issue.record("A legacy request would drop the selection")
            return
        }
        #expect(options.agentPrompt == "preserve\n")
        #expect(selection.model == "default")
        #expect(selection.role == "review")
        #expect(selection.effort == "low")
    }

    @Test("@spec AGENT-5.35: When agent add, pane add --agent, or worktree add launches an agent with --model, the CLI shall send the exact model to a capable host and reject a model on a shell launch.")
    func modelSelection() throws {
        let model = "family/model's $(false)"
        let flags = ["--model", model]
        let agent = try AgentAdd.parse(["fix"] + flags)
        let existing = try AgentAdd.parse(["review", "--worktree", "/repo", "--provider", "claude"] + flags)
        let pane = try PaneAdd.parse(["/repo", "--agent", "codex"] + flags)
        let worktree = try WorktreeAdd.parse(["fix", "--agent", "antigravity"] + flags)
        let requests = try [
            agent.launchRequest(target: nil, initialTask: nil, projectWorktree: "/repo"),
            existing.launchRequest(target: "/repo", initialTask: nil),
            pane.launchRequest(path: "/repo", provider: .codex, initialTask: nil),
            worktree.managedCreationRequest(projectWorktree: "/repo", resolvedPrompt: nil)
        ]
        for request in requests {
            let data = try JSONEncoder().encode(request)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(object["model"] as? String == model)
        }
        #expect(throws: (any Error).self) { _ = try PaneAdd.parse(flags) }
        #expect(throws: (any Error).self) { _ = try WorktreeAdd.parse(["fix", "--command", "sh"] + flags) }
        for bad in ["", "  ", "line\nbreak", "x\0y", "--help"] {
            #expect(throws: (any Error).self) { _ = try AgentAdd.parse(["fix", "--model=" + bad]) }
        }
    }
}
