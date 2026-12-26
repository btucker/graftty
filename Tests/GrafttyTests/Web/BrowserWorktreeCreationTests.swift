import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty
@testable import GrafttyKit

struct BrowserWorktreeCreationTests {
    private func repository(reserved: [String] = []) -> RemoteRepositoryInfo {
        var repository = RemoteRepositoryInfo(
            id: "/r", displayName: "orchard", origin: nil, defaultBranchStatus: nil,
            branches: [.init(name: "harvest-map", source: .local, lastCommitDate: .now, mountedWorktreeID: nil, pullRequest: nil)])
        repository.reservedWorktreeNames = reserved
        return repository
    }

    @Test("@spec WEB-7.19: When a browser asks for a worktree without a name, the application shall name it and its new branch from the task on the host, avoid names the repository already uses, and let the agent replace the name with its first drawing.")
    func namesFromTheTask() async throws {
        let request = WebServer.CreateWorktreeRequest(
            repoPath: "/r", worktreeName: " ", branchName: "", agent: .init(provider: "claude", taskDescription: "Draw a map of the harvest"))
        let named = try await request.named(in: repository(reserved: ["harvest-map-2"])) { _ in "harvest-map" }
        #expect(named.worktreeName == "harvest-map-3")
        #expect(named.branchName == "harvest-map-3")
        #expect(named.agent.automaticWorktreeName)
        #expect(named.agent.provider == "claude")
    }

    @Test func keepsTheNamesGiven() async throws {
        let request = WebServer.CreateWorktreeRequest(repoPath: "/r", worktreeName: "mine", branchName: "topic")
        let named = try await request.named(in: repository()) { _ in Issue.record("no name was needed"); return nil }
        #expect(named == request)
    }

    /// Git allows a branch to end in a dash. A name that Graftty makes never does.
    @Test func keepsAnExistingBranchNameExactly() async throws {
        let request = WebServer.CreateWorktreeRequest(repoPath: "/r", worktreeName: "wip", branchName: "wip-", existing: true)
        #expect(try await request.named(in: repository()) { _ in nil }.branchName == "wip-")
    }

    @Test func keepsAnExistingBranch() async throws {
        let request = WebServer.CreateWorktreeRequest(
            repoPath: "/r", worktreeName: "", branchName: "harvest-map", existing: true, agent: .init(taskDescription: "Finish it"))
        let named = try await request.named(in: repository()) { _ in "map-finish" }
        #expect(named.worktreeName == "map-finish")
        #expect(named.branchName == "harvest-map")
        #expect(named.existing)
    }
}
