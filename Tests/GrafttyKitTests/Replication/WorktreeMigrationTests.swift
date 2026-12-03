import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

@MainActor
struct WorktreeMigrationTests {
    private typealias Platform = ControlRequestCoreTests.RecordingPlatform

    @Test func retryChecksTheRuntimeAgainWhenTheDestinationPathIsReused() async throws {
        let row = NativeConversation(provider: .codex, sessionID: UUID().uuidString, assignmentID: nil, name: "Primary")
        let branch = RemoteRepositoryInfo.Branch(name: "main", source: .local, lastCommitDate: .distantPast,
            mountedWorktreeID: "/runner/project", pullRequest: nil)
        let repo = RemoteRepositoryInfo(id: "/runner/project", displayName: "Fixture", origin: nil, defaultBranchStatus: nil, branches: [branch])
        let tree = ConversationWorktree(path: "/mac/project", branch: "main")
        let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 1, count: 32))
        let firstCheckout = UUID()
        for destinationID in [firstCheckout, UUID()] {
            var states: [WorktreeConversationMigration.State] = [.resumed]
            let source: ProjectSetupSend = { request in
                switch request {
                case .projectSetup(.conversations(.inventory)):
                    return .projectSetup(.conversations(.inventory(commit: "fixture-commit", rows: [row])))
                case .projectSetup(.conversations(.export)):
                    return .error(code: "fixture", message: "Writer unavailable", forceAllowed: false, shortStatus: nil)
                default: throw WorktreeConversationMigration.Failure("Unexpected source request")
                }
            }
            let destination: ProjectSetupSend = { request in
                switch request {
                case .projectSetup(.conversations(.branch)): return .ok
                case .projectSetup(.conversations(.destination)): return .projectSetup(.conversations(.target(destinationID, key)))
                default: throw WorktreeConversationMigration.Failure("Unexpected destination request")
                }
            }
            try await WorktreeConversationMigration.run(tree: tree, repository: repo, source: source, destination: destination,
                gitReady: { _, target in
                    #expect(target.path == "/runner/project")
                    #expect(target.worktreeID == destinationID)
                }, update: { _, state in states.append(state) })
            #expect(states == [.resumed, .waiting, .copying, .failed("Writer unavailable")])
        }
    }

    @Test func movesOnlyTheSelectedWorktreeAndRetriesAfterARejectedUpload() async throws {
        let source = try Platform()
        let destination = try Platform()
        let src = source.root.resolvingSymlinksInPath().appendingPathComponent("source-checkout")
        let physicalDestination = destination.root.appendingPathComponent("new-checkout")
        let dst = destination.root.appendingPathComponent("registered-checkout")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        @discardableResult func git(_ args: [String], at url: URL) async throws -> String {
            try await GitRunner.run(args: ["-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + args, at: url.path)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        try await git(["init", "-b", "main"], at: src)
        try await git(["commit", "--allow-empty", "-m", "Fixture"], at: src)
        try await git(["clone", "--local", src.path, physicalDestination.path], at: destination.root)
        try FileManager.default.createSymbolicLink(at: dst, withDestinationURL: physicalDestination)
        try await git(["commit", "--allow-empty", "-m", "Only on source"], at: src)
        let head = try await git(["rev-parse", "HEAD"], at: src)
        func store(_ root: URL) -> NativeConversationStore {
            .init(codex: root.appendingPathComponent(".codex"), claude: root.appendingPathComponent(".claude"),
                  replicas: root.appendingPathComponent("copies"))
        }
        let fromStore = store(source.root)
        let toStore = store(destination.root)
        var selected = WorktreeEntry(path: src.path, branch: "main", state: .running)
        for (index, provider) in [TeamHookRuntime.codex, .codex, .claude, .antigravity].enumerated() {
            var agent = ManagedAgent(name: "Agent \(index)", provider: provider, parent: nil, status: .closed, isPrimary: index == 0)
            agent.providerSessionID = UUID().uuidString.lowercased()
            if provider != .antigravity {
                try NativeConversationTests().fixture(provider: provider, id: try #require(agent.providerSessionID), cwd: src.path, store: fromStore)
            }
            selected.agents.append(agent)
        }
        let unrelated = UUID().uuidString.lowercased()
        try NativeConversationTests().fixture(provider: .codex, id: unrelated, cwd: destination.root.path, store: fromStore)
        source.state.repos = [.init(path: src.path, displayName: "Source", worktrees: [selected])]
        let mounted = WorktreeEntry(path: dst.path, branch: "main", state: .running)
        destination.state.repos = [.init(path: dst.path, displayName: "Destination", worktrees: [mounted])]
        let setup = PairedProjectSetup(root: destination.root)
        let outgoing = ProjectSetupSessions(store: fromStore)
        let incoming = ProjectSetupSessions(store: toStore)
        let from: ProjectSetupSend = { request in
            guard case .projectSetup(let action) = request else { throw CancellationError() }
            return await outgoing.handle(action, setup: setup, repositories: source.state.repos, platform: source) { _ in throw CancellationError() }
        }
        var refuseNextInstall = true
        let to: ProjectSetupSend = { request in
            guard case .projectSetup(let action) = request else { throw CancellationError() }
            if case .conversations(.install) = action, refuseNextInstall {
                refuseNextInstall = false
                return .error(code: "fixture", message: "Interrupted upload", forceAllowed: false, shortStatus: nil)
            }
            return await incoming.handle(action, setup: setup, repositories: destination.state.repos, platform: destination) { _ in throw CancellationError() }
        }
        let tree = ConversationWorktree(path: src.path, branch: "main", worktreeID: selected.id)
        let repo = RemoteRepositoryInfo(id: dst.path, displayName: "Target", origin: nil, defaultBranchStatus: nil,
                                        branches: [.init(name: "main", source: .local, lastCommitDate: Date(), mountedWorktreeID: dst.path, pullRequest: nil)])
        var states: [String: WorktreeConversationMigration.State] = [:]
        func run() async throws {
            _ = try await WorktreeConversationMigration.run(tree: tree, repository: repo, source: from, destination: to,
                gitReady: { commit, target in
                    #expect(commit == head)
                    #expect(target.path == dst.path)
                    #expect(target.worktreeID == mounted.id)
                },
                update: { row, state in states[row.id] = state })
        }
        try await run()
        #expect(try await git(["rev-parse", "HEAD"], at: dst) == head)
        let inventory = NativeConversationStore.inventory(selected)
        let retry = try #require(inventory.first { !$0.primary && $0.provider == .codex })
        #expect(states[retry.id] == .failed("Interrupted upload"))
        #expect(source.state.repos[0].worktrees[0].conversationDestinations?[retry.id] == nil)
        try await run()
        #expect(states.count == 4)
        for row in inventory {
            guard row.provider != .antigravity else {
                guard case .failed = states[row.id] else { Issue.record("Missing unsupported history"); continue }
                continue
            }
            guard case .copiedOnly = states[row.id] else { Issue.record("Fixture host has no provider runtime: \(String(describing: states[row.id]))"); continue }
            let capture = try fromStore.snapshot(row, path: src.path, resumeIssue: nil)
            #expect(toStore.hasCopy(capture.0, at: dst.path))
            #expect(source.state.repos[0].worktrees[0].conversationDestinations?[row.id] == mounted.id)
            // This fixture has no live Graftty hooks. Probe the installed native runtime separately.
            try await NativeConversationTests().verifyInstalledRuntime(row.provider, session: try #require(row.sessionID),
                                                                        home: destination.root, worktree: dst)
        }
        let forbidden = NativeConversation(provider: .codex, sessionID: unrelated, assignmentID: nil, name: "Other")
        guard case .error = try await from(.projectSetup(.conversations(.export(path: src.path, conversation: forbidden.id, destinationID: nil)))) else {
            Issue.record("Exported an unrelated conversation"); return
        }
        #expect(!toStore.hasCopy(try fromStore.snapshot(forbidden, path: destination.root.path, resumeIssue: nil).0, at: dst.path))
        let stale = ConversationWorktree(path: src.path, branch: "main", worktreeID: UUID())
        guard case .error = try await from(.projectSetup(.conversations(.selectedInventory(stale)))) else {
            Issue.record("Accepted a worktree that replaced the selected one"); return
        }
    }
}
