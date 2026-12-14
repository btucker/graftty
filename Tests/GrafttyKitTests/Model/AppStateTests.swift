import Testing
import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport

@Suite("AppState Tests")
struct AppStateTests {

    @Test("A configured state directory alias writes to its private target")
    func savesToStateDirectoryAlias() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("data", isDirectory: true)
        let alias = root.appendingPathComponent("alias", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        try fm.createSymbolicLink(at: alias, withDestinationURL: target)
        let state = AppState()
        try state.save(to: alias)
        #expect(try AppState.load(from: target) == state)
        #expect(try fm.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int == 0o700)
    }

    @Test("@spec PERSIST-5.15: If AppState recovery encounters a non-decoding read error, then the application shall preserve the original file without a corrupt backup and reject saves of the fallback state until the original state is reloaded.")
    func transientReadFailurePreservesAppState() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = AppState(repos: [RepoEntry(path: "/saved", displayName: "Saved", worktrees: [])])
        try original.save(to: dir)
        let url = dir.appendingPathComponent("state.json")
        let bytes = try Data(contentsOf: url)

        var loaded: AppState?
        var fallback = AppState.loadOrFreshBackingUpCorruption(from: dir, didLoad: { loaded = $0 }, readData: { _ in
            throw CocoaError(.fileReadNoPermission)
        })
        #expect(loaded == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
        #expect(FileManager.default.fileExists(atPath: url.path))
        fallback.sidebarWidth = 300
        // Reads already work again. A snapshot built without the original rows is still unsafe to save.
        #expect(throws: CocoaError(.fileReadNoPermission)) { try fallback.save(to: dir) }
        #expect(try Data(contentsOf: url) == bytes)
        var recovered = AppState.loadOrFreshBackingUpCorruption(from: dir, didLoad: { loaded = $0 })
        #expect(recovered == original)
        #expect(loaded == original)
        recovered.sidebarWidth = 300
        try recovered.save(to: dir)
        #expect(try AppState.load(from: dir).repos == original.repos)
    }

    @Test func emptyStateHasNoRepos() {
        let state = AppState()
        #expect(state.repos.isEmpty)
        #expect(state.selectedWorktreePath == nil)
    }

    @Test func clearAgentStopAttentionFindsOriginalProviderTarget() {
        let slotA = PaneSlotID(id: UUID()); let sA = PaneSessionID(id: UUID())
        let slotB = PaneSlotID(id: UUID()); let sB = PaneSessionID(id: UUID())
        func wt(
            _ path: String,
            _ slot: PaneSlotID,
            _ session: PaneSessionID,
            _ providerSessionKey: String
        ) -> WorktreeEntry {
            var e = WorktreeEntry(path: path, branch: "b")
            e.paneSessions = [slot: session]
            e.paneAttention[slot] = Attention(
                text: "needs input",
                timestamp: Date(timeIntervalSince1970: 1),
                source: .agentStop,
                providerSessionKey: providerSessionKey
            )
            return e
        }
        var state = AppState(repos: [RepoEntry(
            path: "/r", displayName: "r",
            worktrees: [
                wt("/r/a", slotA, sA, "claude:session:one"),
                wt("/r/b", slotB, sB, "claude:session:one"),
            ])])

        state.clearAgentStopAttention(
            worktreePath: "/r/a",
            providerSessionKey: "claude:session:one"
        )

        #expect(state.repos[0].worktrees[0].paneAttention[slotA] == nil)
        #expect(state.repos[0].worktrees[1].paneAttention[slotB] != nil)
    }

    @Test func addRepo() {
        var state = AppState()
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main")
        ])
        state.addRepo(repo)
        #expect(state.repos.count == 1)
    }

    @Test func addDuplicateRepoIsIgnored() {
        var state = AppState()
        let repo1 = RepoEntry(path: "/tmp/repo", displayName: "repo")
        let repo2 = RepoEntry(path: "/tmp/repo", displayName: "repo-dup")
        state.addRepo(repo1)
        state.addRepo(repo2)
        #expect(state.repos.count == 1)
    }

    @Test("""
    @spec LAYOUT-2.23: When the user drags worktree rows within a repository section, the application shall reorder only that repository's persisted `worktrees` array so the order survives state save/load.
    """)
    func moveWorktreesWithinRepoRewritesPersistedOrder() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main"),
            WorktreeEntry(path: "/tmp/repo/.worktrees/a", branch: "a"),
            WorktreeEntry(path: "/tmp/repo/.worktrees/b", branch: "b"),
        ])
        let repoID = repo.id
        var state = AppState(repos: [repo])

        state.moveWorktrees(
            inRepoID: repoID,
            movingWorktreeIDs: [repo.worktrees[2].id],
            toIndex: 0
        )

        #expect(state.repos[0].worktrees.map(\.branch) == ["b", "main", "a"])

        try state.save(to: dir)
        let loaded = try AppState.load(from: dir)
        #expect(loaded.repos[0].worktrees.map(\.branch) == ["b", "main", "a"])
    }

    @Test func moveWorktreesUnknownRepoIsNoOp() {
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main"),
            WorktreeEntry(path: "/tmp/repo/.worktrees/a", branch: "a"),
        ])
        var state = AppState(repos: [repo])

        state.moveWorktrees(
            inRepoID: UUID(),
            movingWorktreeIDs: [repo.worktrees[1].id],
            toIndex: 0
        )

        #expect(state.repos[0].worktrees.map(\.branch) == ["main", "a"])
    }

    @Test func moveWorktreesAppliesStaleBottomInSingleModelMutation() {
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo/.worktrees/open-a", branch: "open-a", state: .closed),
            WorktreeEntry(path: "/tmp/repo/.worktrees/stale", branch: "stale", state: .stale),
            WorktreeEntry(path: "/tmp/repo/.worktrees/open-b", branch: "open-b", state: .closed),
        ])
        let repoID = repo.id
        var state = AppState(repos: [repo])

        let changed = state.moveWorktrees(
            inRepoID: repoID,
            movingWorktreeIDs: [repo.worktrees[1].id],
            toIndex: 0
        )

        #expect(changed)
        #expect(state.repos[0].worktrees.map(\.branch) == ["open-a", "open-b", "stale"])
    }

    @Test("""
    @spec LAYOUT-2.24: When a worktree enters the stale/yellow state, the application shall permanently move stale worktrees to the bottom of that repository's persisted `worktrees` array while preserving relative order within stale and non-stale groups.
    """)
    func moveStaleWorktreesToBottomPreservesRelativeOrder() {
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo/.worktrees/stale-a", branch: "stale-a", state: .stale),
            WorktreeEntry(path: "/tmp/repo/.worktrees/open-a", branch: "open-a", state: .closed),
            WorktreeEntry(path: "/tmp/repo/.worktrees/stale-b", branch: "stale-b", state: .stale),
            WorktreeEntry(path: "/tmp/repo/.worktrees/open-b", branch: "open-b", state: .running),
        ])
        let repoID = repo.id
        var state = AppState(repos: [repo])

        let changed = state.moveStaleWorktreesToBottom(inRepoID: repoID)

        #expect(changed)
        #expect(state.repos[0].worktrees.map(\.branch) == [
            "open-a", "open-b", "stale-a", "stale-b",
        ])
    }

    @Test func moveStaleWorktreesToBottomReturnsFalseWhenOrderIsUnchanged() {
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo/.worktrees/open", branch: "open", state: .closed),
            WorktreeEntry(path: "/tmp/repo/.worktrees/stale", branch: "stale", state: .stale),
        ])
        let repoID = repo.id
        var state = AppState(repos: [repo])

        let changed = state.moveStaleWorktreesToBottom(inRepoID: repoID)

        #expect(!changed)
        #expect(state.repos[0].worktrees.map(\.branch) == ["open", "stale"])
    }

    @Test func removeRepo() {
        var state = AppState()
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo")
        state.addRepo(repo)
        state.removeRepo(atPath: "/tmp/repo")
        #expect(state.repos.isEmpty)
    }

    @Test func saveAndLoad() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var state = AppState()
        state.addRepo(RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main")
        ]))
        state.selectedWorktreePath = "/tmp/repo"
        state.sidebarWidth = 280

        try state.save(to: dir)

        let loaded = try AppState.load(from: dir)
        #expect(loaded.repos.count == 1)
        #expect(loaded.repos[0].path == "/tmp/repo")
        #expect(loaded.selectedWorktreePath == "/tmp/repo")
        #expect(loaded.sidebarWidth == 280)
    }

    /// STATE-6.2 (regression guard): `save(to:)` must throw on I/O
    /// failure so the caller can log / surface it. `GrafttyApp` used
    /// `try? newState.save(...)` for a long time, which silently
    /// discarded the error — a full disk or a read-only `$HOME` would
    /// lose every subsequent state mutation. The fix there is do/catch +
    /// NSLog (cf. ATTN-2.7 for the socket-server analogue); this test
    /// pins the underlying contract that `save` actually throws.
    @Test func saveThrowsWhenTargetDirectoryCannotBeCreated() throws {
        let tmp = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Create a regular file where the save() call will try to
        // `createDirectory(at: blocker, ...)`. createDirectory on a
        // path that is already a *file* fails with NSFileWriteFileExists.
        let blocker = tmp.appendingPathComponent("blocker")
        try "not a directory".data(using: .utf8)!.write(to: blocker)

        let state = AppState()
        #expect(throws: Error.self) { try state.save(to: blocker) }
    }

    @Test func loadFromEmptyDirReturnsDefault() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let loaded = try AppState.load(from: dir)
        #expect(loaded.repos.isEmpty)
    }

    @Test func worktreeForPathFindsCorrectEntry() {
        var state = AppState()
        let wt = WorktreeEntry(path: "/tmp/worktrees/feature", branch: "feature/x")
        state.addRepo(RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main"),
            wt,
        ]))
        let found = state.worktree(forPath: "/tmp/worktrees/feature")
        #expect(found?.branch == "feature/x")
    }

    @Test func worktreeForPathReturnsNilWhenNotFound() {
        let state = AppState()
        #expect(state.worktree(forPath: "/nonexistent") == nil)
    }

    @Test func windowFrameCustomValuesSurviveSaveAndLoad() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var state = AppState()
        state.windowFrame = WindowFrame(x: 500, y: 200, width: 1600, height: 1000)

        try state.save(to: dir)
        let loaded = try AppState.load(from: dir)

        #expect(loaded.windowFrame.x == 500)
        #expect(loaded.windowFrame.y == 200)
        #expect(loaded.windowFrame.width == 1600)
        #expect(loaded.windowFrame.height == 1000)
    }

    @Test func sidebarWidthCustomValueSurvivesSaveAndLoad() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var state = AppState()
        state.sidebarWidth = 312.5

        try state.save(to: dir)
        let loaded = try AppState.load(from: dir)

        #expect(loaded.sidebarWidth == 312.5)
    }

    @Test func windowFrameEquatableDistinguishesByValue() {
        let a = WindowFrame(x: 0, y: 0, width: 800, height: 600)
        let b = WindowFrame(x: 0, y: 0, width: 800, height: 600)
        let c = WindowFrame(x: 1, y: 0, width: 800, height: 600)
        #expect(a == b)
        #expect(a != c)
    }

    /// Mirrors the CLI's `WorktreeResolver.isTracked` flow: the CLI loads
    /// the on-disk state.json and checks whether a PWD-derived path
    /// corresponds to a tracked worktree. This test exercises the same
    /// load → `worktree(forPath:)` pipeline to catch regressions that
    /// would make `graftty notify` silently accept or reject paths.
    @Test func cliTrackingCheckRoundTripsThroughStateJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var state = AppState()
        state.addRepo(RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main"),
            WorktreeEntry(path: "/tmp/worktrees/feature", branch: "feature"),
        ]))
        try state.save(to: dir)

        let loaded = try AppState.load(from: dir)

        // Tracked paths are recognized.
        #expect(loaded.worktree(forPath: "/tmp/repo") != nil)
        #expect(loaded.worktree(forPath: "/tmp/worktrees/feature") != nil)

        // Untracked paths — including the worktrees' parent and a random
        // directory — are rejected.
        #expect(loaded.worktree(forPath: "/tmp/worktrees") == nil)
        #expect(loaded.worktree(forPath: "/Users/elsewhere") == nil)
    }

    /// When state.json is missing entirely (fresh install), the CLI's
    /// tracking check must fail closed — nothing is tracked, so every
    /// `notify` correctly errors out rather than silently no-op'ing against
    /// an empty in-memory state.
    @Test func cliTrackingCheckReturnsNilForMissingStateJSON() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        // No save. `load` returns a default AppState with no repos.

        let loaded = try AppState.load(from: dir)
        #expect(loaded.repos.isEmpty)
        #expect(loaded.worktree(forPath: "/tmp/repo") == nil)
    }

    // A crashed mid-write, a hand-edited typo, or a schema mismatch
    // across Graftty versions can leave state.json in a state that
    // `JSONDecoder` rejects. The pre-fix call site (`try? load` + `??
    // AppState()`) silently fell back to an empty AppState and
    // overwrote the corrupt file on next save — total state loss from
    // Andy's perspective. `loadOrFreshBackingUpCorruption` preserves
    // the corrupt file under a timestamped name so the user can
    // recover manually while still getting a working app.

    @Test func loadOrFreshBacksUpCorruption() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let garbage = "{\"repos\":[not valid json"
        try garbage.write(to: dir.appendingPathComponent("state.json"),
                          atomically: true, encoding: .utf8)

        let state = AppState.loadOrFreshBackingUpCorruption(
            from: dir,
            now: { Date(timeIntervalSince1970: 100) }
        )

        // Returns an empty state so the app boots.
        #expect(state.repos.isEmpty)
        #expect(state.selectedWorktreePath == nil)

        // Backup exists with the original garbage content.
        let backupPath = dir.appendingPathComponent("state.json.corrupt.100000")
        #expect(FileManager.default.fileExists(atPath: backupPath.path))
        let backup = try String(contentsOf: backupPath, encoding: .utf8)
        #expect(backup == garbage)
    }

    @Test func loadOrFreshDoesNotBackUpValidFile() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let repo = RepoEntry(path: "/tmp/r", displayName: "r", worktrees: [
            WorktreeEntry(path: "/tmp/r", branch: "main")
        ])
        var source = AppState()
        source.addRepo(repo)
        try source.save(to: dir)

        let state = AppState.loadOrFreshBackingUpCorruption(from: dir)
        #expect(state.repos.count == 1)

        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!contents.contains { $0.hasPrefix("state.json.corrupt") })
    }

    @Test func loadOrFreshReturnsEmptyWhenNoFileExists() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = AppState.loadOrFreshBackingUpCorruption(from: dir)
        #expect(state.repos.isEmpty)
        // Missing file is not corruption — no backup created.
        let contents = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!contents.contains { $0.hasPrefix("state.json.corrupt") })
    }

    @Test("a state save retries a failed corruption backup without losing evidence")
    func failedBackupIsRetriedBeforeStateSave() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = Data("{broken state".utf8)
        let url = dir.appendingPathComponent("state.json")
        let collision = dir.appendingPathComponent("state.json.corrupt.100000")
        let previousBackup = Data("previous evidence".utf8)
        try original.write(to: url)
        try previousBackup.write(to: collision)

        let fresh = AppState.loadOrFreshBackingUpCorruption(from: dir,
            now: { Date(timeIntervalSince1970: 100) })
        #expect(fresh == AppState())
        #expect(try Data(contentsOf: url) == original)
        try fresh.save(to: dir.appendingPathComponent("export"))
        #expect(try Data(contentsOf: url) == original)
        try fresh.save(to: dir)

        let backups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("state.json.corrupt.") }
        let backupBytes = try backups.map { try Data(contentsOf: $0) }
        #expect(backupBytes.contains(original))
        #expect(try Data(contentsOf: collision) == previousBackup)
        #expect(try AppState.load(from: dir) == AppState())
        // Recovery is complete. Later saves retain the ordinary save policy.
        try Data("{later corruption".utf8).write(to: url)
        try fresh.save(to: dir)
        let laterBackups = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("state.json.corrupt.") }
        #expect(laterBackups.count == backups.count)
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(Set(json.keys) == ["repos", "windowFrame", "sidebarWidth"])
    }

    @Test func deferredBackupCannotReplaceARepairedManifest() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let manifest = dir.appendingPathComponent("state.json")
        try Data("{".utf8).write(to: manifest)
        try Data().write(to: dir.appendingPathComponent("state.json.corrupt.100000"))
        let fallback = AppState.loadOrFreshBackingUpCorruption(from: dir, now: { Date(timeIntervalSince1970: 100) })
        var row = WorktreeEntry(path: "/repo/a", branch: "a")
        row.recordUserInput(.init(text: "Restored", at: .now))
        let restored = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try restored.save(to: dir)
        let bytes = try Data(contentsOf: manifest)
        #expect(throws: (any Error).self) { try fallback.save(to: dir) }
        let folder = dir.appendingPathComponent("worktree-history")
        let sidecar = try #require(FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first)
        try FileManager.default.removeItem(at: sidecar)
        #expect(throws: (any Error).self) { try fallback.save(to: dir) }
        try Data("{".utf8).write(to: sidecar)
        #expect(throws: (any Error).self) { try fallback.save(to: dir) }
        #expect(try Data(contentsOf: manifest) == bytes)
    }

    // MARK: setFocusedTerminal — focus-preservation on worktree switch
    //
    // `TERM-2.3`: "When the user switches back to a running worktree,
    // the application shall restore keyboard focus to the pane that was
    // focused when the user last switched away." That guarantee requires
    // the UI to persist *which* pane had focus — otherwise a worktree
    // switch round-trip snaps focus back to the first leaf regardless of
    // where the user was typing.
    //
    // Before this helper existed, the TerminalContentView's
    // `onFocusTerminal` callback called only `TerminalManager.setFocus`
    // (the libghostty / SwiftUI side) and never touched the model —
    // `focusedPaneSlotID` drifted to whatever was last written by
    // sidebar clicks / pane splits / pane closes. The model shape has a
    // dedicated mutator so every focus-change site updates the persisted
    // truth in one call.

    @Test func setFocusedTerminalUpdatesTheMatchingWorktree() {
        let pane1 = PaneSlotID()
        let pane2 = PaneSlotID()
        let wt = WorktreeEntry(path: "/tmp/wt", branch: "main")
        let repo = RepoEntry(path: "/tmp/wt", displayName: "repo", worktrees: [wt])
        var state = AppState(repos: [repo])

        state.setFocusedTerminal(pane1, forWorktreePath: "/tmp/wt")
        #expect(state.worktree(forPath: "/tmp/wt")?.focusedPaneSlotID == pane1)

        state.setFocusedTerminal(pane2, forWorktreePath: "/tmp/wt")
        #expect(state.worktree(forPath: "/tmp/wt")?.focusedPaneSlotID == pane2)
    }

    @Test func setFocusedTerminalToNilClearsFocus() {
        let pane1 = PaneSlotID()
        var wt = WorktreeEntry(path: "/tmp/wt", branch: "main")
        wt.focusedPaneSlotID = pane1
        let repo = RepoEntry(path: "/tmp/wt", displayName: "repo", worktrees: [wt])
        var state = AppState(repos: [repo])

        state.setFocusedTerminal(nil, forWorktreePath: "/tmp/wt")
        #expect(state.worktree(forPath: "/tmp/wt")?.focusedPaneSlotID == nil)
    }

    @Test func setFocusedTerminalOnlyTouchesTheMatchingWorktree() {
        let paneA = PaneSlotID()
        let paneB = PaneSlotID()
        let wtA = WorktreeEntry(path: "/tmp/a", branch: "main")
        let wtB = WorktreeEntry(path: "/tmp/b", branch: "main")
        let repoA = RepoEntry(path: "/tmp/a", displayName: "A", worktrees: [wtA])
        let repoB = RepoEntry(path: "/tmp/b", displayName: "B", worktrees: [wtB])
        var state = AppState(repos: [repoA, repoB])

        state.setFocusedTerminal(paneA, forWorktreePath: "/tmp/a")
        state.setFocusedTerminal(paneB, forWorktreePath: "/tmp/b")

        #expect(state.worktree(forPath: "/tmp/a")?.focusedPaneSlotID == paneA)
        #expect(state.worktree(forPath: "/tmp/b")?.focusedPaneSlotID == paneB)
    }

    @Test func setFocusedTerminalOnUnknownPathIsANoOp() {
        let pane = PaneSlotID()
        let wt = WorktreeEntry(path: "/tmp/wt", branch: "main")
        let repo = RepoEntry(path: "/tmp/wt", displayName: "repo", worktrees: [wt])
        var state = AppState(repos: [repo])

        state.setFocusedTerminal(pane, forWorktreePath: "/tmp/nonexistent")
        #expect(state.worktree(forPath: "/tmp/wt")?.focusedPaneSlotID == nil)
    }

    // MARK: removeWorktree — Delete / Dismiss shared primitive (GIT-4.10)
    //
    // Both Delete Worktree (GIT-4.x) and Dismiss (GIT-3.6) remove an
    // entry from the model AND must drop per-path entries in the
    // observable stores (PRStatusStore, WorktreeStatsStore). Pre-GIT-
    // 4.10, Delete did NOT drop caches — orphan entries leaked in
    // `prStatusStore.infos[path]` etc. A subsequent same-path re-add
    // would briefly inherit stale cache data on its first reconcile
    // tick. Memory also grew over a long session where Andy created &
    // deleted many feature worktrees.
    //
    // `removeWorktree(atPath:)` is the shared primitive: removes from
    // `repos`, clears `selectedWorktreePath` if it was the target, and
    // returns the path so the caller can pass it to the stores' `clear`
    // methods. Unknown paths return nil — terse call sites don't need
    // to guard.

    @Test func removeWorktreeRemovesAndReturnsPath() {
        var state = AppState(repos: [
            RepoEntry(path: "/tmp/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/tmp/r", branch: "main"),
                WorktreeEntry(path: "/tmp/r/wt", branch: "feature"),
            ]),
        ])

        let removed = state.removeWorktree(atPath: "/tmp/r/wt")

        #expect(removed == "/tmp/r/wt")
        #expect(state.worktree(forPath: "/tmp/r/wt") == nil)
        #expect(state.worktree(forPath: "/tmp/r") != nil)
    }

    @Test func removeWorktreeClearsSelectionWhenItWasTheTarget() {
        var state = AppState(
            repos: [
                RepoEntry(path: "/tmp/r", displayName: "r", worktrees: [
                    WorktreeEntry(path: "/tmp/r/wt", branch: "feature"),
                ]),
            ],
            selectedWorktreePath: "/tmp/r/wt"
        )

        _ = state.removeWorktree(atPath: "/tmp/r/wt")

        #expect(state.selectedWorktreePath == nil)
    }

    @Test func removeWorktreeLeavesSelectionAloneWhenDifferent() {
        var state = AppState(
            repos: [
                RepoEntry(path: "/tmp/r", displayName: "r", worktrees: [
                    WorktreeEntry(path: "/tmp/r", branch: "main"),
                    WorktreeEntry(path: "/tmp/r/wt", branch: "feature"),
                ]),
            ],
            selectedWorktreePath: "/tmp/r"
        )

        _ = state.removeWorktree(atPath: "/tmp/r/wt")

        #expect(state.selectedWorktreePath == "/tmp/r")
    }

    @Test func removeWorktreeReturnsNilForUnknownPath() {
        var state = AppState(repos: [
            RepoEntry(path: "/tmp/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/tmp/r", branch: "main"),
            ]),
        ])

        let removed = state.removeWorktree(atPath: "/nowhere")
        #expect(removed == nil)
        #expect(state.worktree(forPath: "/tmp/r") != nil)
    }

    // MARK: worktreeIndicesMatching — backs the "Move to current
    // worktree" menu's auto-detect label and the model-side reassignment
    // primitive. Both share this helper to stay in lockstep.

    @Test func worktreeIndicesMatching_returnsLongestPrefix() {
        let state = AppState(repos: [
            RepoEntry(path: "/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/r", branch: "main"),
                WorktreeEntry(path: "/r/wt/feature", branch: "feature"),
            ]),
        ])
        // PWD inside the linked worktree must beat the main checkout
        // even though both `/r` and `/r/wt/feature` are prefixes.
        let match = state.worktreeIndicesMatching(path: "/r/wt/feature/src/foo.swift")
        #expect(match?.repo == 0)
        #expect(match?.worktree == 1)
    }

    @Test func worktreeIndicesMatching_returnsNilForUnrelatedPath() {
        let state = AppState(repos: [
            RepoEntry(path: "/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/r", branch: "main"),
            ]),
        ])
        #expect(state.worktreeIndicesMatching(path: "/somewhere/else") == nil)
    }

    @Test func worktreeIndicesMatching_doesNotFalsePartialPrefixMatch() {
        // Trailing-slash normalization: `/r/feat` must not match a
        // worktree at `/r/feature` by raw `hasPrefix`.
        let state = AppState(repos: [
            RepoEntry(path: "/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/r/feature", branch: "feature"),
            ]),
        ])
        #expect(state.worktreeIndicesMatching(path: "/r/feat") == nil)
        #expect(state.worktreeIndicesMatching(path: "/r/feature/src") != nil)
        #expect(state.worktreeIndicesMatching(path: "/r/feature") != nil)
    }

    // MARK: indicesOfWorktreeContaining — pane-to-worktree reverse lookup
    // used by the Move-to-worktree menu builders (TERM-8.10).

    @Test func indicesOfWorktreeContaining_findsHostingWorktree() {
        let pane = PaneSlotID()
        let state = AppState(repos: [
            RepoEntry(path: "/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/r", branch: "main"),
                WorktreeEntry(
                    path: "/r/wt/feature",
                    branch: "feature",
                    splitTree: SplitTree(root: .leaf(pane))
                ),
            ]),
        ])
        let match = state.indicesOfWorktreeContaining(terminalID: pane)
        #expect(match?.repo == 0)
        #expect(match?.worktree == 1)
    }

    @Test func indicesOfWorktreeContaining_returnsNilForUnknownPane() {
        let state = AppState(repos: [
            RepoEntry(path: "/r", displayName: "r", worktrees: [
                WorktreeEntry(path: "/r", branch: "main"),
            ]),
        ])
        #expect(state.indicesOfWorktreeContaining(terminalID: PaneSlotID()) == nil)
    }

    @Test func worktreeIndicesMatching_searchesAcrossRepos() {
        let state = AppState(repos: [
            RepoEntry(path: "/a", displayName: "a", worktrees: [
                WorktreeEntry(path: "/a", branch: "main"),
            ]),
            RepoEntry(path: "/b", displayName: "b", worktrees: [
                WorktreeEntry(path: "/b", branch: "main"),
            ]),
        ])
        let match = state.worktreeIndicesMatching(path: "/b/lib/x.swift")
        #expect(match?.repo == 1)
        #expect(match?.worktree == 0)
    }

    // MARK: removeRepo — repository-lifecycle selection invariant (LAYOUT-4.3 prep)

    @Test func removeRepoClearsSelectionWhenSelectedWorktreeIsInsideRemovedRepo() {
        var state = AppState()
        let repo = RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main"),
            WorktreeEntry(path: "/tmp/repo/.worktrees/feature", branch: "feature")
        ])
        state.addRepo(repo)
        state.selectedWorktreePath = "/tmp/repo/.worktrees/feature"

        state.removeRepo(atPath: "/tmp/repo")

        #expect(state.repos.isEmpty)
        #expect(state.selectedWorktreePath == nil)
    }

    @Test func removeRepoPreservesSelectionWhenSelectedWorktreeIsInDifferentRepo() {
        var state = AppState()
        state.addRepo(RepoEntry(path: "/tmp/repoA", displayName: "A", worktrees: [
            WorktreeEntry(path: "/tmp/repoA", branch: "main")
        ]))
        state.addRepo(RepoEntry(path: "/tmp/repoB", displayName: "B", worktrees: [
            WorktreeEntry(path: "/tmp/repoB", branch: "main")
        ]))
        state.selectedWorktreePath = "/tmp/repoB"

        state.removeRepo(atPath: "/tmp/repoA")

        #expect(state.repos.count == 1)
        #expect(state.selectedWorktreePath == "/tmp/repoB")
    }

    @Test func removeRepoIsNoOpForUnknownPath() {
        var state = AppState()
        state.addRepo(RepoEntry(path: "/tmp/repo", displayName: "repo"))
        state.selectedWorktreePath = "/tmp/repo"

        state.removeRepo(atPath: "/tmp/other")

        #expect(state.repos.count == 1)
        #expect(state.selectedWorktreePath == "/tmp/repo")
    }

    @Test func removeRepoClearsSelectionEvenWhenSelectionIsRepoMainCheckoutPath() {
        var state = AppState()
        state.addRepo(RepoEntry(path: "/tmp/repo", displayName: "repo", worktrees: [
            WorktreeEntry(path: "/tmp/repo", branch: "main")
        ]))
        state.selectedWorktreePath = "/tmp/repo"

        state.removeRepo(atPath: "/tmp/repo")

        #expect(state.selectedWorktreePath == nil)
    }
}
