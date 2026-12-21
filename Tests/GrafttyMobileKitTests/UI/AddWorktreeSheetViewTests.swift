#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyMobileKit

@Suite("AddWorktreeSheetView repository policy")
struct AddWorktreeSheetViewTests {
    @MainActor
    @Test("Migration selects an exact directly paired checkout and keeps duplicate destination checkouts distinct")
    func migrationRoutes() {
        let runner = Host(label: "Runner", baseURL: URL(string: "https://runner.invalid")!, remoteDeviceID: .generate())
        let desk = Host(label: "Desk", baseURL: URL(string: "https://desk.invalid")!, remoteDeviceID: .generate())
        func route(_ id: String, _ path: String?, on host: Host) -> AddWorktreeSheetView.Route {
            .init(choice: .init(id: id, host: host.label, path: path, availability: .reachable),
                  host: host, provider: { nil }, repositoryID: path ?? "relay-alias")
        }
        let source = route("source", "/projects/a", on: desk)
        let relay = route("relay", nil, on: runner)
        let copies = [route("one", "/first/a", on: runner), route("two", "/second/a", on: runner)]
        #expect(AddWorktreeSheetView.migrationSource(in: [source, relay], selectedID: "relay") == nil)
        #expect(AddWorktreeSheetView.migrationSource(in: [source, relay], selectedID: nil)?.id == source.id)
        #expect(AddWorktreeSheetView.migrationSource(in: [source] + copies, selectedID: nil) == nil)
        #expect(AddWorktreeSheetView.migrationDestinations(in: [source, relay] + copies, from: source).map(\.id) == ["one", "two"])
    }

    @Test("Mobile creation retains selected provider, model and exact optional initial task")
    func requestRetainsAgentConfiguration() {
        let empty = CreateWorktreeClient.Request(repoPath: "repo", worktreeName: "feature", branchName: "feature")
        #expect(empty.agent.provider == nil)
        #expect(empty.agent.model == nil)
        #expect(empty.agent.initialPrompt == nil)
        let prompt = "Fix the tests.\nKeep $(literal syntax).\n"
        let request = CreateWorktreeClient.Request(repoPath: "repo", worktreeName: "feature", branchName: "feature",
            agent: .init(provider: "claude", model: "custom", taskDescription: prompt))
        #expect(request.agent.provider == "claude")
        #expect(request.agent.model == "custom")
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
