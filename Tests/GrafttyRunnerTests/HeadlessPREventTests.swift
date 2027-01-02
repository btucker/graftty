import Foundation
import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
@testable import GrafttyRunner
import Testing

@MainActor
struct HeadlessPREventTests {
    private actor Forge: PRFetcher {
        var snapshot = RepoPRSnapshot(prsByBranch: [:])

        func publish(_ info: PRInfo) {
            snapshot = RepoPRSnapshot(prsByBranch: ["feature": info])
        }

        func fetch(origin: HostingOrigin, branchesOfInterest: Set<String>) async throws -> RepoPRSnapshot {
            snapshot
        }
    }

    @Test("@spec PR-8.35: When a headless host observes a PR transition without viewers, the application shall attempt one write to each local inbox selected by routing preferences and suppress repeats on unchanged polls and viewer reconnection.", .timeLimit(.minutes(1)))
    func routesTransitionsWithoutViewers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = HostConfiguration(stateDirectory: root, runtimeDirectory: root)
        var prefs = TeamEventRoutingPreferences()
        prefs.prMerged = [.root]
        prefs.prStateChanged = []
        prefs.ciConclusionChanged = [.worktree]
        prefs.mergabilityChanged = [.worktree]
        try JSONEncoder().encode(prefs).write(to: config.teamEventRoutingPreferencesURL)

        let repos = ["/other", "/subject"].map { path in
            RepoEntry(path: path, displayName: "project", worktrees: [
                WorktreeEntry(path: path, branch: "main", state: .running),
                WorktreeEntry(path: path + "/feature", branch: "feature", state: .running),
            ])
        }
        let runtime = try HeadlessHostRuntime(configuration: config, initialState: AppState(repos: repos))
        let forge = Forge()
        let store = PRStatusStore(fetcherFor: { _ in forge }, detectHost: { path in
            guard path == "/subject" else { return nil }
            return HostingOrigin(provider: .github, host: "github.com", owner: "example", repo: "project")
        })
        runtime.prStatusStore = store
        let maintenance = HostMaintenance(runtime: runtime, handoff: AttentionFileHandoff(rootDirectory: root))
        var pending: [@MainActor @Sendable () async -> Void] = []
        store.dispatchWork = { pending.append($0) }
        let path = "/subject/feature"
        @MainActor func poll(_ info: PRInfo) async throws {
            await forge.publish(info)
            store.pulse(repoPath: "/subject")
            await maintenance.runPass(iteration: 1)
            try #require(!pending.isEmpty)
            for work in pending { await work() }
            pending.removeAll()
            #expect(store.infos[path] == info)
        }

        let url = try #require(URL(string: "https://github.com/example/project/pull/42"))
        let open = PRInfo(number: 42, title: "Change", url: url, state: .open,
                          checks: .pending, mergeable: .conflicting, fetchedAt: Date())
        let closed = PRInfo(number: 42, title: "Change", url: url, state: .closed,
                            checks: .pending, mergeable: .conflicting, fetchedAt: Date())
        let merged = PRInfo(number: 42, title: "Change", url: url, state: .merged,
                            checks: .success, mergeable: .mergeable, fetchedAt: Date())
        try await poll(open)
        try await poll(closed)
        try await poll(open)
        #expect(try runtime.inbox.messages(teamID: "/subject").isEmpty)
        try await poll(merged)
        try await poll(merged)
        let rows = try runtime.inbox.messages(teamID: "/subject")
        #expect(rows.map(\.kind) == [RoutableEvent.prMerged.wireType,
                                    RoutableEvent.ciConclusionChanged.wireType,
                                    RoutableEvent.mergabilityChanged.wireType])
        #expect(rows.map(\.to.worktree) == ["/subject", path, path])

        for supportsResources in [false, true] {
            let feed = HeadlessPanesStateFeed(ticks: { AsyncStream { $0.finish() } }) {
                .snapshot(runtime.snapshot())
            }
            let viewer = await feed.subscribe(supportsResourceFrames: supportsResources) { publication in
                guard case .snapshot(let panes, _, _) = publication.message else {
                    Issue.record("Expected a snapshot on reconnect")
                    return
                }
                #expect(panes.first { $0.path == path }?.prBadge == PRBadge(from: merged))
            }
            try await poll(merged)
            viewer.cancel()
        }
        #expect(try runtime.inbox.messages(teamID: "/subject").map(\.id) == rows.map(\.id))
        #expect(try runtime.inbox.messages(teamID: "/other").isEmpty)
    }
}
