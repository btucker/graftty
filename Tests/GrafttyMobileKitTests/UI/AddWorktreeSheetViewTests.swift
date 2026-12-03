#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyMobileKit

@Suite("AddWorktreeSheetView repository policy")
struct AddWorktreeSheetViewTests {
    @Test("Mobile creation retains selected provider and exact optional initial task")
    func requestRetainsAgentConfiguration() {
        let empty = CreateWorktreeClient.Request(repoPath: "repo", worktreeName: "feature", branchName: "feature")
        #expect(empty.agent.provider == nil)
        #expect(empty.agent.initialPrompt == nil)
        let prompt = "Fix the tests.\nKeep $(literal syntax).\n"
        let request = CreateWorktreeClient.Request(repoPath: "repo", worktreeName: "feature", branchName: "feature",
            agent: .init(provider: "claude", taskDescription: prompt))
        #expect(request.agent.provider == "claude")
        #expect(request.agent.initialPrompt == prompt)
    }
    @Test("""
@spec IOS-9.17: If the mobile Add Worktree sheet has no authenticated paired connection, then the application shall fail its repository list closed instead of reading repositories over unauthenticated HTTP.
""")
    func repositoryListFailsClosedWithoutPairedConnection() async {
        await #expect(throws: RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable) {
            _ = try await RelayedWorktreeManagementClient.send(.listRepositories, using: nil)
        }
        // The live provider exists for every host and returns nil while
        // the host is unpaired or disconnected.
        await #expect(throws: RelayedWorktreeManagementClient.ClientError.pairedConnectionUnavailable) {
            _ = try await RelayedWorktreeManagementClient.send(.listRepositories, using: { nil })
        }
    }

    @Test("Relayed existing branches preserve their advertised source")
    func relayedExistingBranchPreservesSource() {
        let branches = [
            RemoteRepositoryInfo.Branch(
                name: "local-feature",
                source: .local,
                lastCommitDate: Date(timeIntervalSince1970: 1),
                mountedWorktreeID: nil,
                pullRequest: nil
            ),
            RemoteRepositoryInfo.Branch(
                name: "remote-feature",
                source: .remoteOnly,
                lastCommitDate: Date(timeIntervalSince1970: 2),
                mountedWorktreeID: nil,
                pullRequest: nil
            ),
        ]
        let repository = RemoteRepositoryInfo(
            id: "relay-repository-token",
            displayName: "app",
            origin: nil,
            defaultBranchStatus: nil,
            branches: branches
        )

        #expect(AddWorktreeSheetView.existingBranchSource("remote-feature", in: repository) == .remoteOnly)
        #expect(AddWorktreeSheetView.existingBranchSource("local-feature", in: repository) == .local)
        #expect(AddWorktreeSheetView.existingBranchSource("not-yet-refreshed", in: repository) == .automatic)
    }
}
#endif
