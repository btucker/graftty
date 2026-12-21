import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@MainActor
struct AgentModelIsolationTests {
    @Test("A manually launched replacement has no inherited model")
    func observedReplacement() {
        var agent = ManagedAgent(name: "Primary", provider: .claude, parent: nil, isPrimary: true)
        agent.launchModel = "chosen"
        agent.launchEffort = "high"
        agent.launchFailed(reason: "missing")
        agent.recoverOngoingConversation()
        #expect(agent.launchModel == nil)
        #expect(agent.launchEffort == nil)
    }

    @Test("@spec AGENT-5.43: When two agents share a worktree, the host shall retain each agent’s requested model and effort independently, publish the requested model to viewers and reuse that selection on a failed launch retry.")
    func sameWorktree() async throws {
        let platform = try ControlRequestCoreTests.RecordingPlatform()
        platform.controlCapabilities = Set(ControlCapability.allCases)
        let models = ["first", "second"]
        for model in models {
            var request = AgentControlRequest(action: .add, callerWorktree: "/repo", name: "Review",
                worktree: "/repo", provider: .claude, model: model, effort: "high", operationID: UUID().uuidString)
            guard case .agents = await AgentControl.handle(request, platform: platform) else {
                Issue.record("Expected successful launch")
                return
            }
            request.model = "other"
            guard case .error(let message) = await AgentControl.handle(request, platform: platform) else {
                Issue.record("Expected a conflicting operation ID")
                return
            }
            #expect(message.contains("model"))
        }
        let repo = platform.state.repos[0]
        let entry = repo.worktrees[0]
        #expect(entry.agents.compactMap(\.launchModel) == models)
        let row = WorktreePanes(entry: entry, repo: repo, inputs: .init(origin: nil, projectID: "repo", displayName: "repo"))
        #expect(row.agents?.compactMap(\.requestedModel) == models)
        for (index, message) in platform.platformRequests.enumerated() {
            guard case .addPane(let payload) = message else { Issue.record("Expected agent pane"); return }
            var agent = try #require(payload.managedAgent)
            agent.launchFailed(reason: "executable missing")
            try agent.retryLaunch()
            #expect(agent.launchModel == models[index])
            #expect(agent.launchEffort == "high")
        }
    }
}
