import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
@testable import Graftty

@Suite("@spec PROJECT-4.3: While the Mac sidebar shows projects from several hosts, the application shall list same-origin checkouts as one project with one rail badge total, keep the project selected when one of its hosts leaves, and show the rows of every host.")
struct SidebarMergedRowsTests {
    private let local = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "MacBook", relayDepth: 0)
    private let box = WorktreeOrigin(deviceID: .init(value: "box"), deviceLabel: "build-box", relayDepth: 0)

    private func project(_ id: String, _ owner: WorktreeOrigin, key: String? = "github.com/acme/app") -> SidebarProject {
        SidebarProject(id: id, repositoryID: "/" + id, name: "app", owner: owner, originKey: key)
    }
    private func row(_ name: String, _ owner: WorktreeOrigin, project: String, depth: Int = 0, activity: Double? = nil) -> WorktreePanes {
        WorktreePanes(path: "/\(owner.deviceID.value)/\(name)", displayName: name, repoDisplayName: "app", displayBranch: name, state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: WorktreeOrigin(deviceID: owner.deviceID, deviceLabel: owner.deviceLabel, relayDepth: depth),
            sidebar: .init(id: "\(project):\(name)", projectID: project, isPinned: false, activityTime: activity))
    }
    private func make(projects: [SidebarProject], local localRows: [WorktreePanes] = [], remote: [WorktreePanes] = []) -> SidebarMergedRows {
        SidebarMergedRows.make(projects: projects, localRows: localRows, remoteRows: remote, localDeviceID: local.deviceID,
                               availability: { $0.isAvailable ? .reachable : .offline })
    }

    @Test func localAndRemoteSameOriginShareOneRailEntry() {
        let merged = make(projects: [project("m", local), project("b", box)],
                          local: [row("one", local, project: "m", activity: 1)],
                          remote: [row("two", box, project: "b", activity: 2)])
        #expect(merged.projects.count == 1)
        let section = merged.sections(for: merged.projects[0].id)
        #expect(section.temporary.map(\.row.displayName) == ["two", "one"])
    }
    @Test func railCountsCoverAllHosts() {
        let merged = make(projects: [project("m", local), project("b", box), project("c", box, key: nil)])
        #expect(merged.rekeyed(["m": 1, "b": 2, "c": 4]) == ["origin:github.com/acme/app": 3, "c": 4])
    }
    @Test func selectionSurvivesWhenOneHostLeaves() {
        let both = make(projects: [project("m", local), project("b", box)])
        let id = both.selectedProjectID(for: "b")
        #expect(id == "origin:github.com/acme/app")
        let one = make(projects: [project("m", local)])
        #expect(one.selectedProjectID(for: id) == id)
        #expect(one.project(id: id)?.members.map(\.id) == ["m"])
    }
    @Test func savedMemberSelectionMigratesToMergedID() {
        let merged = make(projects: [project("m", local)])
        #expect(merged.selectedProjectID(for: "m") == "origin:github.com/acme/app")
    }
    @Test func unknownSelectionIsNil() {
        #expect(make(projects: [project("m", local)]).selectedProjectID(for: "gone") == nil)
    }
    @Test func rowsWithUnknownProjectStayVisible() {
        let merged = make(projects: [], remote: [row("two", box, project: "legacy")])
        #expect(merged.projects.map(\.id) == ["legacy"])
        #expect(merged.sections(for: "legacy").temporary.count == 1)
    }
    @Test("@spec REMOTE-13.51: While a Mac receives a downstream host's worktrees through a paired Mac, the application shall show those worktrees in unified projects, prefer direct deliveries, and exclude rows owned by this Mac.")
    func relayedRowsRemainVisible() {
        let merged = make(projects: [project("b", box)], remote: [row("two", box, project: "b", depth: 1)])
        #expect(merged.sections(for: merged.projects[0].id).temporary.map(\.hostID) == [box.deviceID])
        let both = make(projects: [project("b", box)], remote: [
            row("two", box, project: "b", depth: 1), row("two", box, project: "b"),
            row("loop", local, project: "b", depth: 1),
        ])
        let rows = both.sections(for: both.projects[0].id).temporary
        #expect(rows.count == 1)
        #expect(rows.first?.row.origin?.relayDepth == 0)
    }
    @Test func frozenOrderHoldsTemporaryRows() {
        let merged = make(projects: [project("m", local)], local: [row("a", local, project: "m", activity: 1), row("b", local, project: "m", activity: 2)])
        let id = merged.projects[0].id
        let live = merged.sections(for: id).temporary.map(\.id)
        #expect(live.count == 2)
        let frozen = merged.sections(for: id, frozenOrder: Array(live.reversed())).temporary.map(\.id)
        #expect(frozen == Array(live.reversed()))
    }
    @Test func projectColumnOffGroupsByProject() {
        let merged = make(projects: [project("m", local), project("c", box, key: "github.com/acme/tool")],
                          local: [row("one", local, project: "m")], remote: [row("two", box, project: "c")])
        #expect(merged.projects.map { merged.sections(for: $0.id).temporary.map(\.row.displayName) } == [["one"], ["two"]])
    }
}

@Suite("@spec LAYOUT-2.205: When the user right-clicks a terminal while the web server is listening, the application shall offer Copy web URL for that pane.")
struct PaneWebURLTests {
    @Test func composesURLForOwningSession() {
        let slot = PaneSlotID()
        var worktree = WorktreeEntry(path: "/r/w", branch: "w", state: .running, splitTree: SplitTree(root: .leaf(slot)))
        let session = worktree.ensurePaneSession(for: slot)
        let repos = [RepoEntry(path: "/r", displayName: "r", worktrees: [worktree])]
        let url = SidebarView.paneWebURL(terminalID: slot, repos: repos, host: "mac.local", port: 8799)
        #expect(url == WebURLComposer.url(session: ZmxLauncher.sessionName(for: session), host: "mac.local", port: 8799))
        #expect(SidebarView.paneWebURL(terminalID: PaneSlotID(), repos: repos, host: "mac.local", port: 8799) == nil)
    }
}

@Suite("@spec LAYOUT-2.206: When a user drags a pinned row or a project, the application shall write the new rank to the hosts that own it, so the same order appears on every device, and shall keep older hosts' moves on their existing request.")
struct SidebarMergedMoveTests {
    private let local = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "MacBook", relayDepth: 0)
    private let box = WorktreeOrigin(deviceID: .init(value: "box"), deviceLabel: "build-box", relayDepth: 0)

    private func pin(_ name: String, _ owner: WorktreeOrigin, rank: String?, state: WorktreeWireState = .running) -> WorktreePanes {
        WorktreePanes(path: "/\(owner.deviceID.value)/\(name)", displayName: name, repoDisplayName: "app", repositoryID: "/\(owner.deviceID.value)", displayBranch: name, state: state,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: owner,
            sidebar: .init(id: "\(owner.deviceID.value):repo:\(name)", projectID: "\(owner.deviceID.value):repo", isPinned: true, pinnedRank: rank))
    }
    private func merged(_ rows: [WorktreePanes]) -> SidebarMergedRows {
        let projects = [local, box].map { SidebarProject(id: "\($0.deviceID.value):repo", repositoryID: "/\($0.deviceID.value)", name: "app", owner: $0, originKey: "k/app") }
        return SidebarMergedRows.make(projects: projects, localRows: rows.filter { $0.origin == local }, remoteRows: rows.filter { $0.origin != local },
                                      localDeviceID: local.deviceID, availability: { _ in .reachable })
    }
    private func id(_ row: WorktreePanes) -> String { MergedWorktreeList.identity(row) }

    @Test func pinnedDragAcrossHostsWritesOnlyDraggedHost() throws {
        let a = pin("a", local, rank: "a"), b = pin("b", box, rank: "b"), c = pin("c", local, rank: "c")
        let plan = merged([a, b, c]).pinnedMove(source: id(c), target: id(b), after: false, projectID: "origin:k/app", isWritable: { _ in true })
        guard case .ranks(let writes)? = plan else { Issue.record("\(String(describing: plan))"); return }
        #expect(writes.map(\.row.row.displayName) == ["c"])
        #expect(writes[0].rank > "a" && writes[0].rank < "b")
    }
    /// Tiles are one flat grid, so names that look like folders don't fence a drag.
    @Test func pinnedDragCrossesFolderLikeNames() {
        let a = pin("agents/a", local, rank: "a"), b = pin("agents/b", box, rank: "b"), c = pin("solo", local, rank: "c")
        let plan = merged([a, b, c]).pinnedMove(source: id(c), target: id(a), after: true, projectID: "origin:k/app", isWritable: { _ in true })
        guard case .ranks(let writes)? = plan else { Issue.record("\(String(describing: plan))"); return }
        #expect(writes.map(\.row.row.displayName) == ["solo"])
        #expect(writes[0].rank > "a" && writes[0].rank < "b")
    }
    /// Mobile tiles have no drag gate of their own, so the plan refuses rows being created or deleted.
    @Test func inFlightTilesDontMove() {
        let a = pin("a", local, rank: "a"), b = pin("b", box, rank: "b"), creating = pin("new", local, rank: "c", state: .creating)
        #expect(merged([a, b, creating]).pinnedMove(source: id(creating), target: id(a), after: false, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
        #expect(merged([a, b, creating]).pinnedMove(source: id(b), target: id(creating), after: true, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
    }
    @Test func droppingARowOnItselfMovesNothing() {
        let a = pin("a", local, rank: "a"), b = pin("b", box, rank: "b"), c = pin("c", local, rank: "c")
        #expect(merged([a, b, c]).pinnedMove(source: id(a), target: id(a), after: true, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
    }
    @Test func findsTheProjectHoldingARowOnEitherHost() {
        let a = pin("a", local, rank: "a"), b = pin("b", box, rank: "b")
        let merged = merged([a, b])
        #expect(merged.projectID(holdingRowAt: b.path, on: box.deviceID) == "origin:k/app")
        #expect(merged.projectID(holdingRowAt: b.path, on: local.deviceID) == nil)
    }
    @Test func olderHostFallsBackToMove() {
        let a = pin("a", box, rank: nil), b = pin("b", box, rank: nil), c = pin("c", local, rank: "a")
        let plan = merged([a, b, c]).pinnedMove(source: id(b), target: id(a), after: false, projectID: "origin:k/app", isWritable: { _ in true })
        guard case .legacy(let source, let target, false)? = plan else { Issue.record("\(String(describing: plan))"); return }
        #expect(source.row.displayName == "b")
        #expect(target.row.displayName == "a")
        #expect(merged([a, b, c]).pinnedMove(source: id(a), target: id(c), after: false, projectID: "origin:k/app", isWritable: { _ in true }) == nil,
                "an older host's row can't cross hosts")
    }
    private func project(_ id: String, _ owner: WorktreeOrigin, key: String, rank: String?, at: Double? = nil) -> SidebarProject {
        SidebarProject(id: id, repositoryID: "/" + id, name: id, owner: owner, originKey: key, rank: rank, rankChangedAt: at)
    }
    private func railMerged(_ projects: [SidebarProject]) -> SidebarMergedRows {
        SidebarMergedRows.make(projects: projects, localRows: [], remoteRows: [], localDeviceID: local.deviceID, availability: { _ in .reachable })
    }
    @Test func railDragWritesAllReachableMembers() {
        let rows = railMerged([project("one", local, key: "k/one", rank: "a"), project("two-m", local, key: "k/two", rank: "b"), project("two-b", box, key: "k/two", rank: "b"), project("three", box, key: "k/three", rank: "c")])
        let plan = rows.projectMove(id: "origin:k/three", target: "origin:k/two", after: false, changedAt: 50, isReachable: { _ in true })
        #expect(plan.count == 1)
        #expect(plan[0].member.id == "three")
        #expect(plan[0].changedAt == 50)
        #expect(plan[0].rank > "a" && plan[0].rank < "b")
        let toMerged = rows.projectMove(id: "origin:k/two", target: "origin:k/one", after: false, changedAt: 50, isReachable: { _ in true })
        #expect(Set(toMerged.map(\.member.id)) == ["two-m", "two-b"])
        #expect(Set(toMerged.map(\.rank)).count == 1)
    }
    @Test func railDragSkipsUnreachableMembersWithoutWaking() {
        let rows = railMerged([project("one", local, key: "k/one", rank: "a"), project("two-m", local, key: "k/two", rank: "b"), project("two-b", box, key: "k/two", rank: "b")])
        let plan = rows.projectMove(id: "origin:k/two", target: "origin:k/one", after: false, changedAt: 50, isReachable: { $0.id == "two-m" })
        #expect(plan.map(\.member.id) == ["two-m"])
    }
    @Test("@spec LAYOUT-2.312: When a project whose hosts are all asleep is moved, the application shall wake one host and place the project using the ranks reported after the wake, not the ranks from before it.")
    func sleepingProjectMoveUsesRanksReportedAfterWaking() async throws {
        let stale = railMerged([project("one", box, key: "k/one", rank: "a"), project("two", box, key: "k/two", rank: "b"),
                                project("three", box, key: "k/three", rank: "c")])
        // While the host slept, another device moved "three" far down.
        let fresh = railMerged([project("one", box, key: "k/one", rank: "a"), project("two", box, key: "k/two", rank: "b"),
                                project("three", box, key: "k/three", rank: "y")])
        var current = stale
        let member = try #require(stale.project(id: "origin:k/two")?.members.first)
        let plan = await SidebarMergedRows.projectMoveAfterWaking(id: "origin:k/two", target: "origin:k/three", after: true,
            member: member, wake: { current = fresh; return true }, current: { current }, now: { 50 })
        #expect(plan?.map(\.member.id) == ["two"])
        #expect((plan?.first?.rank ?? "") > "y")
        let failed = await SidebarMergedRows.projectMoveAfterWaking(id: "origin:k/two", target: "origin:k/three", after: true,
            member: member, wake: { false }, current: { current }, now: { 50 })
        #expect(failed == nil)
    }
    @Test("@spec LAYOUT-2.313: While several Mac windows show the sidebar, the application shall send each project rank repair to its host once, not once per window.")
    @MainActor func windowsShareRankRepairs() {
        let controller = SidebarHostController()
        let repair = (member: project("b", box, key: "k/a", rank: "c", at: 1), rank: "d", changedAt: 5.0)
        #expect(controller.dueRankRepairs([repair]).count == 1, "first window")
        #expect(controller.dueRankRepairs([repair]).isEmpty, "second window")
    }
    @Test("@spec LAYOUT-2.314: While Graftty runs, the application shall refresh the sidebar's projects and other hosts' rows once for the whole app, so every window shares them and a window whose sidebar is collapsed still has them, and each window shall reconcile its selection only after a refresh completes.")
    @MainActor func hostDataRefreshesOnceForTheApp() async throws {
        let controller = SidebarHostController()
        var state = AppState()
        state.repos = [RepoEntry(path: "/r", displayName: "r", worktrees: [WorktreeEntry(path: "/r", branch: "main", state: .running)])]
        let binding = Binding(get: { state }, set: { state = $0 })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sidebar-host-\(UUID()).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let remotes = RemoteMacsModel(store: RemoteMacStore(storeURL: url),
            connectionRegistry: RemoteMacConnectionRegistry(factory: { _, _ in throw URLError(.cannotConnectToHost) }))
        #expect(controller.projects.isEmpty)
        // A window repairs its selection only after this, so a restored
        // remote selection isn't replaced before other hosts' projects load.
        #expect(controller.hostDataRevision == 0)
        await controller.refreshHostData(state: binding, remoteMacsModel: remotes)
        #expect(controller.hostDataRevision == 1)
        #expect(controller.projects.map(\.name) == ["r"])
        #expect(controller.remoteSidebar == .init())
        #expect(state.sidebarNavigation?.cachedProjects.map(\.name) == ["r"])
        await controller.refreshHostData(state: binding, remoteMacsModel: remotes)
        #expect(controller.hostDataRevision == 1, "unchanged safety-net refresh")
        state.repos[0].worktrees[0].state = .closed
        await controller.refreshHostData(state: binding, remoteMacsModel: remotes)
        #expect(controller.hostDataRevision == 2)
    }
    @Test func repairCopiesNewestOnce() {
        var tracker = ProjectRankRepairTracker()
        let member = project("b", box, key: "k/a", rank: "c", at: 1)
        #expect(tracker.due([(member: member, rank: "d", changedAt: 5)]).count == 1)
        #expect(tracker.due([(member: member, rank: "d", changedAt: 5)]).isEmpty)
        #expect(tracker.due([(member: member, rank: "e", changedAt: 9)]).count == 1)
    }

    @Test("@spec LAYOUT-2.323: When a user drags an eligible temporary worktree into the pinned section or drags a pinned linked worktree out on Mac or mobile, the application shall plan a set-worktree-pinned change with any target rank for the owning host and keep the default-branch checkout always pinned.")
    func pinnedPinAndUnpinPlanAcrossHosts() throws {
        let home = WorktreePanes(path: "/mac", displayName: "main", repoDisplayName: "app", repositoryID: "/mac", displayBranch: "main", state: .running,
            isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: local,
            sidebar: .init(id: "mac:repo:main", projectID: "mac:repo", isPinned: false))
        let a = pin("a", local, rank: "a")
        let b = pin("b", box, rank: "b")
        let task = WorktreePanes(path: "/box/task", displayName: "task", repoDisplayName: "app", repositoryID: "/box", displayBranch: "task", state: .running,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: box,
            sidebar: .init(id: "box:repo:task", projectID: "box:repo", isPinned: false))
        let staleTask = WorktreePanes(path: "/box/stale-task", displayName: "stale-task", repoDisplayName: "app", repositoryID: "/box", displayBranch: "stale-task", state: .stale,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: box,
            sidebar: .init(id: "box:repo:stale-task", projectID: "box:repo", isPinned: false))
        let stalePin = pin("stale-pin", box, rank: "c", state: .stale)
        let creating = WorktreePanes(path: "/box/creating", displayName: "creating", repoDisplayName: "app", repositoryID: "/box", displayBranch: "creating", state: .creating,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: box,
            sidebar: .init(id: "box:repo:creating", projectID: "box:repo", isPinned: false))
        let rows = merged([home, a, b, stalePin, task, staleTask, creating])

        // Dropping onto the pinned shelf (target == nil) appends after all existing pins.
        let appendPlan = try #require(rows.pinnedPin(source: id(task), target: nil, after: true, projectID: "origin:k/app", isWritable: { _ in true }))
        #expect(appendPlan.source.id == id(task))
        #expect((appendPlan.rank ?? "") > "c")
        #expect(appendPlan.rebalanced.isEmpty)

        // Dropping onto a pinned tile places before or after that tile across hosts.
        let betweenPlan = try #require(rows.pinnedPin(source: id(task), target: id(b), after: false, projectID: "origin:k/app", isWritable: { _ in true }))
        let betweenRank = try #require(betweenPlan.rank)
        #expect(betweenRank > "a" && betweenRank < "b")

        // Dropping onto the default-branch tile places directly after main, before "a".
        let afterHomePlan = try #require(rows.pinnedPin(source: id(task), target: id(home), after: false, projectID: "origin:k/app", isWritable: { _ in true }))
        let afterHomeRank = try #require(afterHomePlan.rank)
        #expect(afterHomeRank < "a")

        // Already-pinned, stale, and in-flight sources cannot be pinned.
        #expect(rows.pinnedPin(source: id(a), target: nil, after: true, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
        #expect(rows.pinnedPin(source: id(staleTask), target: nil, after: true, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
        #expect(rows.pinnedPin(source: id(creating), target: nil, after: true, projectID: "origin:k/app", isWritable: { _ in true }) == nil)
        #expect(rows.pinnedPin(source: id(task), target: nil, after: true, projectID: "other-project", isWritable: { _ in true }) == nil)

        // Unpinning accepts linked pinned worktrees (including stale ones), and rejects main, temporary, or wrong-project rows.
        #expect(rows.pinnedUnpin(source: id(b), projectID: "origin:k/app")?.id == id(b))
        #expect(rows.pinnedUnpin(source: id(stalePin), projectID: "origin:k/app")?.id == id(stalePin))
        #expect(rows.pinnedUnpin(source: id(home), projectID: "origin:k/app") == nil)
        #expect(rows.pinnedUnpin(source: id(task), projectID: "origin:k/app") == nil)
        #expect(rows.pinnedUnpin(source: id(b), projectID: "other-project") == nil)
    }
}

@Suite("@spec REMOTE-13.48: While a host has no live report but has saved wake details, the application shall keep its cached rows visible and dim, label them not connected, and list other unreachable hosts on one offline line.")
struct SidebarSleepingRowsTests {
    private let local = WorktreeOrigin(deviceID: .init(value: "mac"), deviceLabel: "MacBook", relayDepth: 0)
    private let mini = WorktreeOrigin(deviceID: .init(value: "mini"), deviceLabel: "mini-m1", relayDepth: 1)
    private let vps = WorktreeOrigin(deviceID: .init(value: "vps"), deviceLabel: "vps-2", relayDepth: 1)
    private func row(_ name: String, _ owner: WorktreeOrigin, pinned: Bool = false) -> WorktreePanes {
        WorktreePanes(path: "/\(owner.deviceID.value)/\(name)", displayName: name, repoDisplayName: "app", displayBranch: name, state: .closed,
            isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil, origin: WorktreeOrigin(deviceID: owner.deviceID, deviceLabel: owner.deviceLabel, relayDepth: 0),
            sidebar: .init(id: "\(owner.deviceID.value):repo:\(name)", projectID: "\(owner.deviceID.value):repo", isPinned: pinned, pinnedRank: pinned ? "a" : nil))
    }
    private func project(_ owner: WorktreeOrigin, available: Bool = true) -> SidebarProject {
        SidebarProject(id: "\(owner.deviceID.value):repo", repositoryID: "/r", name: "app", owner: owner, isAvailable: available, originKey: "k/app")
    }

    @Test func hostTextNamesHostAndDisconnectedOnTemporaryRowsElsewhere() {
        let merged = SidebarMergedRows.make(projects: [project(local), project(mini, available: false)], localRows: [row("here", local)], remoteRows: [row("sat", mini)],
            localDeviceID: local.deviceID, availability: { $0.owner?.deviceID == self.mini.deviceID ? .wakeable : .reachable })
        let temporary = merged.sections(for: "origin:k/app").temporary
        let sleeping = try! #require(temporary.first { $0.row.displayName == "sat" })
        #expect(sleeping.availability == .wakeable)
        #expect(SidebarMergedRows.hostText(sleeping, isLocal: false) == "\(sleeping.hostLabel) · not connected")
        #expect(SidebarMergedRows.hostText(temporary.first { $0.row.displayName == "here" }!, isLocal: true) == nil)
    }
    @Test func hostTextIncludesHostOnPinnedRows() throws {
        let merged = SidebarMergedRows.make(projects: [project(local), project(mini, available: false)], localRows: [row("pin", local, pinned: true)], remoteRows: [row("sat", mini, pinned: true)],
            localDeviceID: local.deviceID, availability: { $0.owner?.deviceID == self.mini.deviceID ? .wakeable : .reachable })
        let rows = merged.flattenedRows(for: "origin:k/app")
        #expect(SidebarMergedRows.hostText(try #require(rows.first { $0.row.displayName == "sat" }), isLocal: false) == "mini-m1 · not connected")
        #expect(SidebarMergedRows.hostText(try #require(rows.first { $0.row.displayName == "pin" }), isLocal: true) == "This Mac")
    }
    @Test func offlineLineForOtherHosts() {
        let merged = SidebarMergedRows.make(projects: [project(local), project(mini, available: false), project(vps, available: false)], localRows: [], remoteRows: [],
            localDeviceID: local.deviceID, availability: { project in
                switch project.owner?.deviceID.value { case "mini": .wakeable; case "vps": .offline; default: .reachable }
            })
        #expect(merged.offlineHosts(for: "origin:k/app") == ["vps-2"])
    }
    @Test func projectActionsNamePerHost() {
        #expect(SidebarMergedRows.removeTitle(hostLabel: "This Mac", isOnSeveralHosts: true) == "Remove from This Mac…")
        #expect(SidebarMergedRows.removeTitle(hostLabel: "This Mac", isOnSeveralHosts: false) == "Remove Repository")
        #expect(SidebarMergedRows.pullTitle(hostLabel: "build-box", isOnSeveralHosts: true) == "Pull Default Branch on build-box")
        #expect(SidebarMergedRows.pullTitle(hostLabel: "This Mac", isOnSeveralHosts: false) == "Pull Default Branch")
    }
    @Test func projectLabelDisconnectedVersusOffline() {
        let asleep = SidebarMergedRows.make(projects: [project(mini, available: false)], localRows: [], remoteRows: [], localDeviceID: local.deviceID, availability: { _ in .wakeable })
        #expect(asleep.projects[0].representative.ownerSubtitle(localDeviceID: nil) == "Not connected")
        let offline = SidebarMergedRows.make(projects: [project(vps, available: false)], localRows: [], remoteRows: [], localDeviceID: local.deviceID, availability: { _ in .offline })
        #expect(offline.projects[0].representative.ownerSubtitle(localDeviceID: nil) == "Offline")
    }
    /// A sleeping host's rows stay on screen, and their drawings can't be
    /// fetched again without waking it.
    @Test @MainActor func sleepingRowsKeepTheirDrawings() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sleeping-drawings-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RemoteMacStore(storeURL: directory.appendingPathComponent("remote-macs.json"))
        let remote = RemoteMac(id: mini.deviceID, label: mini.deviceLabel,
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0x22, count: 32)), lastKnownBaseURL: nil, addedAt: Date())
        try store.add(remote)
        let plain = row("drawn", mini)
        var metadata = try #require(plain.sidebar)
        metadata.drawingRevision = "drawn:1"
        let drawn = plain.with(sidebar: metadata)
        let cache = HostSnapshotCache(directory: directory.appendingPathComponent("snapshots"))
        try cache.save(hostID: remote.id, projects: [project(mini)], rows: [drawn])
        let remotes = RemoteMacsModel(store: store,
            connectionRegistry: RemoteMacConnectionRegistry(factory: { _, _ in throw URLError(.cannotConnectToHost) }),
            hostSnapshotCache: cache, wakeableHostIDs: { [remote.id] })
        await remotes.loadSavedRemotes()
        #expect(remotes.sleepingSnapshot().rows.map(\.path) == [drawn.path])

        let controller = SidebarHostController()
        await controller.remoteDrawingCache.load(revision: "drawn:1") { try? Self.png() }
        #expect(controller.remoteDrawingCache.images["drawn:1"] != nil)
        var state = AppState()
        await controller.refreshHostData(state: Binding(get: { state }, set: { state = $0 }), remoteMacsModel: remotes)
        #expect(controller.remoteDrawingCache.images["drawn:1"] != nil)
    }
    private static func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
