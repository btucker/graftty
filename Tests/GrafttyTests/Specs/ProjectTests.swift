import Foundation
import Testing
@testable import Graftty
@testable import GrafttyKit
import GrafttyKitTestSupport

@Suite("@spec PROJECT-1.0: Each repository entry shall record whether its on-disk path is tracked by git.")
struct RepoEntryIsGitTrackedTests {
    @Test("Default initializer marks new entries as git-tracked")
    func defaultsToGitTracked() {
        let repo = RepoEntry(path: "/tmp/x", displayName: "x")
        #expect(repo.isGitTracked == true)
    }

    @Test("Initializer accepts isGitTracked: false")
    func acceptsNonGit() {
        let repo = RepoEntry(path: "/tmp/y", displayName: "y", isGitTracked: false)
        #expect(repo.isGitTracked == false)
    }
}

@Suite("@spec PROJECT-1.5: When decoding a repository entry that lacks the isGitTracked key, the application shall default it to true so pre-feature state.json blobs load unchanged.")
struct RepoEntryIsGitTrackedDecodeTests {
    @Test("Pre-feature JSON without isGitTracked decodes as git-tracked")
    func decodeLegacyAsGitTracked() throws {
        let json = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "path": "/tmp/legacy",
            "displayName": "legacy",
            "worktrees": []
        }
        """.data(using: .utf8)!
        let repo = try JSONDecoder().decode(RepoEntry.self, from: json)
        #expect(repo.isGitTracked == true)
    }

    @Test("Non-git entry round-trips through encode/decode")
    func roundTripNonGit() throws {
        let original = RepoEntry(
            path: "/tmp/nongit",
            displayName: "nongit",
            worktrees: [],
            isGitTracked: false
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(RepoEntry.self, from: data)
        #expect(decoded.isGitTracked == false)
        #expect(decoded.path == original.path)
        #expect(decoded.displayName == original.displayName)
    }
}

@Suite("@spec PROJECT-1.4: When WorktreeDiscovery.discover is invoked with a non-git-tracked repository, the application shall return exactly one synthesized DiscoveredWorktree with path equal to the repo path and branch \"main\", without invoking git.")
struct WorktreeDiscoveryFacadeTests {
    @Test("Non-git repo synthesizes a single main worktree")
    func nonGitReturnsSyntheticWorktree() async throws {
        let repo = RepoEntry(
            path: "/tmp/example",
            displayName: "example",
            isGitTracked: false
        )
        let results = try await WorktreeDiscovery.discover(repo: repo)
        #expect(results.count == 1)
        #expect(results[0].path == "/tmp/example")
        #expect(results[0].branch == "main")
    }
}

@MainActor
@Suite("@spec GIT-1.5: When the user adds as a project a folder with no .git entry up to the filesystem root, the application shall offer Add Without Git, Initialize Git Repository and Cancel, with Add Without Git as the choice for Return and Cancel as the choice for Escape, so that a stray Return leaves the folder unchanged.")
struct AddRepositoryAlertTests {
    @Test("Three buttons in the documented order")
    func threeButtonsInOrder() {
        let alert = AddRepositoryAlert.makeNotARepositoryAlert(path: "/tmp/notes")
        #expect(alert.buttons.map(\.title) == ["Add Without Git", "Initialize Git Repository", "Cancel"])
        #expect(alert.buttons.map(\.keyEquivalent) == ["\r", "", "\u{1b}"])
    }

    @Test("Each button makes the choice its title names")
    func buttonsMapToTheirChoices() {
        #expect(AddRepositoryAlert.choice(for: .alertFirstButtonReturn) == .addWithoutGit)
        #expect(AddRepositoryAlert.choice(for: .alertSecondButtonReturn) == .initializeGit)
        #expect(AddRepositoryAlert.choice(for: .alertThirdButtonReturn) == .cancel)
        #expect(AddRepositoryAlert.choice(for: .abort) == .cancel)
    }
}

@Suite("@spec LAYOUT-3.5: If the user adds a project that is already in the sidebar, or a folder inside one, then the application shall not create a duplicate, shall select the existing entry, and shall say that the project is already there.")
struct AlreadyAddedProjectTests {
    private let repos = [RepoEntry(path: "/code/harbor-api", displayName: "harbor-api", worktrees: [
        WorktreeEntry(path: "/code/harbor-api", branch: "main"),
        WorktreeEntry(path: "/code/fix-login", branch: "fix-login"),
    ])]

    @Test func subfolderSelectsTheProjectAndSaysWhy() throws {
        let found = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/harbor-api/src", projectPath: "/code/harbor-api", in: repos))
        #expect(found.worktreePath == "/code/harbor-api")
        #expect(found.notice.messageText == "harbor-api is already in Graftty")
        #expect(found.notice.informativeText.contains("“src” is inside this project"))
        #expect(found.notice.secondaryButton == nil)
    }

    @Test func theProjectItselfIsNotCalledASubfolder() throws {
        let found = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/harbor-api", projectPath: "/code/harbor-api", in: repos))
        #expect(found.worktreePath == "/code/harbor-api")
        #expect(!found.notice.informativeText.contains("inside"))
    }

    @Test func aWorktreeOfTheProjectIsSelected() throws {
        let found = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/fix-login", projectPath: "/code/harbor-api", worktreePath: "/code/fix-login", in: repos))
        #expect(found.worktreePath == "/code/fix-login")
        // A worktree Graftty has not discovered yet falls back to the project.
        let unknown = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/new", projectPath: "/code/harbor-api", worktreePath: "/code/new", in: repos))
        #expect(unknown.worktreePath == "/code/harbor-api")
    }

    /// Git also gives a submodule a `.git` file, so the detector reports one as a worktree.
    @Test func onlyAWorktreeInTheSidebarIsCalledOne() throws {
        let worktree = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/fix-login", projectPath: "/code/harbor-api", worktreePath: "/code/fix-login", in: repos))
        #expect(worktree.notice.informativeText == "“fix-login” is a worktree of this project.")
        let submodule = try #require(AddRepositoryAlert.alreadyAdded(
            pickedPath: "/code/harbor-api/vendor/lib", projectPath: "/code/harbor-api",
            worktreePath: "/code/harbor-api/vendor/lib", in: repos))
        #expect(submodule.worktreePath == "/code/harbor-api")
        #expect(submodule.notice.informativeText == "“lib” belongs to this project.")
    }

    @Test func aNewProjectIsNotReported() {
        #expect(AddRepositoryAlert.alreadyAdded(pickedPath: "/code/tidepool", projectPath: "/code/tidepool", in: repos) == nil)
    }
}

@Suite("@spec GIT-1.7: When the user chooses Add Without Git, the application shall register a repository entry whose isGitTracked is false and whose worktree list contains exactly one entry with path equal to the folder path and branch equal to \"main\".")
struct AddWithoutGitTests {
    @Test("Builder produces a non-git RepoEntry with a single main worktree")
    func buildsNonGitRepoEntry() {
        let repo = AddRepositoryAlert.makeNonGitRepoEntry(
            atPath: "/tmp/proj",
            displayName: "proj",
            bookmark: nil
        )
        #expect(repo.isGitTracked == false)
        #expect(repo.path == "/tmp/proj")
        #expect(repo.worktrees.count == 1)
        #expect(repo.worktrees[0].path == "/tmp/proj")
        #expect(repo.worktrees[0].branch == "main")
    }
}

@Suite("@spec PROJECT-1.1: While a repository is not git-tracked, the application shall hide Add Worktree and Delete Worktree from its context menus.")
struct NonGitMenuVisibilityTests {
    @Test("Add Worktree affordance hidden for non-git repos")
    func addWorktreeHiddenForNonGit() {
        let nonGit = RepoEntry(path: "/tmp/x", displayName: "x", isGitTracked: false)
        #expect(SidebarMenuVisibility.showsAddWorktree(repo: nonGit) == false)
    }

    @Test("Add Worktree affordance shown for git-tracked repos")
    func addWorktreeShownForGit() {
        let git = RepoEntry(path: "/tmp/y", displayName: "y", isGitTracked: true)
        #expect(SidebarMenuVisibility.showsAddWorktree(repo: git) == true)
    }

    @Test("Delete Worktree hidden for the synthetic worktree of a non-git repo")
    func deleteWorktreeHiddenForSynthetic() {
        let nonGit = RepoEntry(
            path: "/tmp/x",
            displayName: "x",
            worktrees: [WorktreeEntry(path: "/tmp/x", branch: "main")],
            isGitTracked: false
        )
        let wt = nonGit.worktrees[0]
        #expect(SidebarMenuVisibility.showsDeleteWorktree(worktree: wt, repo: nonGit) == false)
    }
}

@Suite("@spec PROJECT-1.2: While a repository is not git-tracked, the application shall skip PR-status, remote-branch, and git-status polling for it.")
struct NonGitPollingGateTests {
    @Test("RemoteBranchStore tick skips non-git repos")
    @MainActor
    func remoteBranchTickSkipsNonGit() async {
        let counter = ListCallCounter()
        let store = RemoteBranchStore { repoPath in
            await counter.bump(repoPath: repoPath)
            return RemoteBranchSnapshot()
        }
        let ticker = ManualTicker()
        let repos: [RepoEntry] = [
            RepoEntry(path: "/tmp/git-ok", displayName: "git", isGitTracked: true),
            RepoEntry(path: "/tmp/non-git", displayName: "ng", isGitTracked: false),
        ]
        store.start(ticker: ticker, getRepos: { repos })
        await ticker.fire()
        // Other suites can hold the main actor for longer than any fixed wait.
        for _ in 0..<100 where await counter.snapshot().isEmpty {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        let calls = await counter.snapshot()
        #expect(calls == ["/tmp/git-ok"])
        store.stop()
    }
}

private actor ListCallCounter {
    private var calls: [String] = []
    func bump(repoPath: String) { calls.append(repoPath) }
    func snapshot() -> [String] { calls }
}

@Suite("@spec PROJECT-2.1: When the Open on GitHub…/Open on GitLab… context-menu item is chosen, the application shall open https://<host>/<owner>/<repo> in the default browser.")
struct HostingOriginWebURLTests {
    @Test("github.com origin composes the canonical project URL")
    func githubDotCom() {
        let origin = HostingOrigin(provider: .github, host: "github.com", owner: "btucker", repo: "graftty")
        #expect(origin.webURL == URL(string: "https://github.com/btucker/graftty"))
    }

    @Test("Self-hosted GitLab origin uses its own host")
    func selfHostedGitLab() {
        let origin = HostingOrigin(provider: .gitlab, host: "gitlab.corp.example", owner: "team", repo: "tool")
        #expect(origin.webURL == URL(string: "https://gitlab.corp.example/team/tool"))
    }
}

@Suite("@spec PROJECT-2.2: If a repo has no origin remote or the origin's provider is unsupported, then the application shall omit the forge item from the repo context menu.")
struct ForgePresentationAbsentTests {
    @Test("Unsupported provider yields no presentation")
    func unsupportedProvider() {
        let origin = HostingOrigin(provider: .unsupported, host: "bitbucket.org", owner: "a", repo: "b")
        #expect(ForgePresentation(origin: origin) == nil)
    }

    @Test("Absent origin yields no presentation")
    func absentOrigin() {
        #expect(ForgePresentation(origin: nil) == nil)
    }
}

@Suite("@spec PROJECT-2.3: While a repo's origin resolves to a supported forge, the repo context menu shall include an Open on GitHub…/Open on GitLab… item opening the project URL.")
struct ForgePresentationMenuTests {
    @Test("Menu title names the forge")
    func menuTitles() {
        let gh = HostingOrigin(provider: .github, host: "github.com", owner: "a", repo: "b")
        let gl = HostingOrigin(provider: .gitlab, host: "gitlab.com", owner: "a", repo: "b")
        #expect(ForgePresentation(origin: gh)?.menuTitle == "Open on GitHub…")
        #expect(ForgePresentation(origin: gl)?.menuTitle == "Open on GitLab…")
    }
}

@Suite("@spec PROJECT-1.3: When the user selects Initialize Git Repository on a non-git repo's row, the application shall run `git init` + `git commit --allow-empty`, set `isGitTracked` to true, and rediscover its worktrees via `git worktree list --porcelain`.")
struct PromoteToGitTests {
    @Test("After GitInit + flag flip, WorktreeDiscovery returns real porcelain output")
    func promoteCreatesGitRepoAndDiscoversWorktree() async throws {
        guard FileManager.default.fileExists(atPath: "/usr/bin/git") ||
              FileManager.default.fileExists(atPath: "/opt/homebrew/bin/git") ||
              FileManager.default.fileExists(atPath: "/usr/local/bin/git") else {
            return
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-promote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // `git worktree list --porcelain` reports the canonical (resolved)
        // path — on macOS `/var/folders/...` resolves to `/private/var/...`
        // — so compare via `URL.resolvingSymlinksInPath` to match.
        let canonicalTmp = tmpDir.resolvingSymlinksInPath().path

        try await GitInit.run(at: tmpDir.path)

        let promoted = RepoEntry(
            path: tmpDir.path,
            displayName: tmpDir.lastPathComponent,
            worktrees: [WorktreeEntry(path: tmpDir.path, branch: "main")],
            isGitTracked: true
        )
        let discovered = try await WorktreeDiscovery.discover(repo: promoted)
        #expect(discovered.count == 1)
        #expect(URL(fileURLWithPath: discovered[0].path).resolvingSymlinksInPath().path == canonicalTmp)
        #expect(!discovered[0].branch.isEmpty)
    }
}
