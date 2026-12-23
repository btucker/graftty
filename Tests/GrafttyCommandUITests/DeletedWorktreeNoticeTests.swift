import AppKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@Suite("@spec LAYOUT-2.344: While the selected worktree's folder has been deleted outside Graftty, the application shall state on Mac and mobile that the folder was deleted and offer Dismiss, plus Recreate from branch when the branch exists and no other worktree has it checked out, with a statement of what recreating removes, in place of the empty page and its New agent button. If terminals or conversations of that worktree remain, then the application shall show the notice above them.")
@MainActor
struct DeletedWorktreeNoticeTests {
    private func row(state: WorktreeWireState = .stale, creation: WorktreeCreationProgress? = nil,
                     agents: [AgentSessionInfo]? = nil, isPinned: Bool = false) -> WorktreePanes {
        WorktreePanes(path: "/repo/.worktrees/team/task", displayName: "Custom name", repoDisplayName: "repo", repositoryID: "/repo",
                      displayBranch: "feature/task", state: state, isMainCheckout: false, prBadge: nil, stats: nil,
                      attentionText: nil, layout: nil,
                      sidebar: .init(id: "task", projectID: "/repo", isPinned: isPinned), creationProgress: creation, agents: agents)
    }

    private func repository(mountedAt mounted: String?) -> WorktreeManagementResponse {
        .repositories([RemoteRepositoryInfo(id: "/repo", displayName: "repo", origin: nil, defaultBranchStatus: nil, branches: [
            .init(name: "feature/task", source: .local, lastCommitDate: .distantPast, mountedWorktreeID: mounted, pullRequest: nil),
        ])])
    }

    @Test func recreateRemovesTheRowThenChecksTheBranchOutAtTheSamePath() async throws {
        var sent: [WorktreeManagementRequest] = []
        let actions = DeletedWorktreeActions.remote(row()) { request in
            sent.append(request)
            if case .create = request { return .created(worktreeID: "/repo/.worktrees/team/task", paneID: "") }
            return .deleted(dismissed: true)
        }
        #expect(await actions.recreate() == nil)
        try #require(sent.count == 2)
        #expect(sent[0] == .delete(worktreeID: "/repo/.worktrees/team/task", force: false))
        guard case .create(let repository, let name, let branch, let source, let launches, _) = sent[1] else {
            Issue.record("expected create, got \(sent[1])")
            return
        }
        #expect(repository == "/repo")
        #expect(name == "team/task")
        #expect(branch == "feature/task")
        #expect(source == .local)
        #expect(!launches)
    }

    /// Hosts refuse to delete a pinned worktree (REMOTE-13.70), so its pin goes first.
    @Test func aPinnedRowIsUnpinnedBeforeItIsRemoved() async {
        var sent: [WorktreeManagementRequest] = []
        let actions = DeletedWorktreeActions.remote(row(isPinned: true)) { request in
            sent.append(request)
            if case .setWorktreePinned = request { return .ok }
            return .deleted(dismissed: true)
        }
        #expect(await actions.dismiss() == nil)
        #expect(sent == [
            .setWorktreePinned(repositoryID: "/repo", worktreeID: "/repo/.worktrees/team/task", isPinned: false),
            .delete(worktreeID: "/repo/.worktrees/team/task", force: false),
        ])
    }

    @Test func aFailedRemovalIsShownAndCreatesNothing() async {
        var sent = 0
        let actions = DeletedWorktreeActions.remote(row()) { _ in
            sent += 1
            return .error(code: "git_failed", message: "Worktree is locked", forceAllowed: false, shortStatus: nil)
        }
        #expect(await actions.recreate() == "Worktree is locked")
        #expect(await actions.dismiss() == "Worktree is locked")
        #expect(sent == 2)
    }

    /// The branch can go away while the page is open. Its row must outlive the attempt.
    @Test func recreateKeepsTheRowWhenTheBranchIsNoLongerFree() async throws {
        for (mounted, expected) in [("/repo/.worktrees/other", 0), (nil, 2)] as [(String?, Int)] {
            var changes = 0
            let actions = DeletedWorktreeActions.remote(row()) { request in
                switch request {
                case .listRepositories: return repository(mountedAt: mounted)
                case .create: changes += 1; return .created(worktreeID: "/repo/.worktrees/team/task", paneID: "")
                default: changes += 1; return .deleted(dismissed: true)
                }
            }
            #expect((await actions.recreateIfAvailable() == nil) == (mounted == nil))
            #expect(changes == expected)
        }
    }

    @Test func recreateIsOfferedOnlyForAFreeBranch() async {
        for (mounted, expected) in [(nil, true), ("/repo/.worktrees/other", false)] as [(String?, Bool)] {
            let response = repository(mountedAt: mounted)
            #expect(await DeletedWorktreeActions.remote(row()) { _ in response }.canRecreate() == expected)
        }
        #expect(await DeletedWorktreeActions.remote(row()) { _ in .repositories([]) }.canRecreate() == false)
    }

    @Test func remainingConversationsStayBelowTheNotice() {
        let agent = AgentSessionInfo(id: "a", name: "Agent", provider: "claude", status: "closed", sessionName: "pane")
        let withoutTab = AgentSessionInfo(id: "b", name: "Agent", provider: "claude", status: "closed", sessionName: nil)
        #expect(row().isDeletedOnDisk)
        #expect(!row(state: .closed).isDeletedOnDisk)
        #expect(!row().keepsContentAfterDeletion)
        #expect(row(agents: [agent]).keepsContentAfterDeletion)
        #expect(!row(agents: [withoutTab]).keepsContentAfterDeletion, "There is nothing to show below the notice")
    }

    /// A creation that fails before Git makes the checkout is stale too, but nothing was deleted.
    @Test func aFailedCreationIsNotADeletedFolder() {
        var creation = WorktreeCreationProgress()
        creation.phase = .failed
        #expect(!row(creation: creation).isDeletedOnDisk)
        creation.phase = .ready
        #expect(row(creation: creation).isDeletedOnDisk)
    }

    @Test func worktreesOutsideTheManagedFolderAreNamedAfterTheirBranch() {
        #expect(DeletedWorktreeActions.recreatedName(path: "/code/harbor-api-fix-login", branch: "fix login") == "fix-login")
        #expect(DeletedWorktreeActions.recreatedName(path: "relayed-id", branch: "feature/task") == "feature/task")
    }

    /// Git accepts more names than Graftty does, and a rejected name costs the person the row.
    @Test func recreatedNamesAreOnesGrafttyCanCreate() {
        for (path, branch, expected) in [
            ("/repo/.worktrees/Fix Login", "login", "Fix-Login"),
            ("/code/harbor-api-login", "fix(login)", "fix-login"),
            ("/code/harbor-api-login", "修正", "restored"),
        ] {
            #expect(DeletedWorktreeActions.recreatedName(path: path, branch: branch) == expected)
        }
        #expect(DeletedWorktreeActions.recreatedName(path: "/code/harbor-api-login", branch: "login", occupied: ["login"]) == "login-2")
    }

    @Test(arguments: [true, false])
    func noticeShowsWhatHappenedAndTheChoices(branchExists: Bool) async throws {
        let actions = DeletedWorktreeActions(branch: "feature/task", canRecreate: { branchExists }, dismiss: { nil }, recreate: { nil })
        let host = NSHostingView(rootView: DeletedWorktreeNotice(actions: actions, isBanner: false)
            .environment(\.accessibilityEnabled, true))
        let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 360), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        for _ in 0..<100 where accessibilityElements(labelled: "Recreate from branch", in: host).isEmpty == branchExists {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!accessibilityElements(labelled: "This folder was deleted", in: host).isEmpty)
        #expect(!accessibilityElements(labelled: "Dismiss", in: host).isEmpty)
        #expect(accessibilityElements(labelled: "Recreate from branch", in: host).isEmpty == !branchExists)
        let warning = "The branch feature/task still exists. Recreating replaces this row. Its name, pin and conversations are removed, and its terminals close."
        #expect(accessibilityElements(labelled: warning, in: host).isEmpty == !branchExists)
    }

    private func accessibilityElements(labelled text: String, in root: NSView) -> [NSObject] {
        func value<T>(_ object: NSObject, _ name: String) -> T? {
            let selector = NSSelectorFromString(name)
            guard object.responds(to: selector) else { return nil }
            return object.perform(selector)?.takeUnretainedValue() as? T
        }
        var matches: [NSObject] = [], seen: Set<ObjectIdentifier> = [], pending: [NSObject] = [root]
        while let object = pending.popLast(), seen.count < 4096 {
            guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
            let label: String? = value(object, "accessibilityLabel"), content: String? = value(object, "accessibilityValue")
            if label == text || content == text { matches.append(object) }
            pending += value(object, "accessibilityChildren") ?? [NSObject]()
            if let view = object as? NSView { pending += view.subviews }
        }
        return matches
    }
}
