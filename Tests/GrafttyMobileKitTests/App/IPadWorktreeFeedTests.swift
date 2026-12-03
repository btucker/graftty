#if canImport(UIKit)
import Foundation
import Observation
import GrafttyProtocol
import SwiftUI
import Testing
import UIKit
@testable import GrafttyMobileKit

@MainActor
@Suite("@spec IPAD-1.24: While the iPad layout displays a paired host, the application shall apply the host's pushed panes-state frames to the shared worktree state from outside the split view's columns, so that state stays current while the sidebar list is off screen.", .serialized)
struct IPadWorktreeFeedTests {
    private func hostValue(_ label: String) -> Host {
        Host(label: label, baseURL: URL(string: "https://\(label).local")!)
    }

    /// The modifier on an otherwise empty hosted view. The layout's split view
    /// isn't hosted: on CI's iPhone simulators it can relayout on every frame.
    private func mount(appState: MobileAppModel, hostID: UUID, feed: MultiHostFeed) -> UIWindow {
        mount(Color.clear.modifier(IPadWorktreeFeed(hostID: hostID, feed: feed, appState: appState) { _ in }))
    }

    private func mount(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        return window
    }

    private func appState() throws -> MobileAppModel {
        MobileAppModel(defaults: try #require(UserDefaults(suiteName: "ipad-feed-\(UUID())")))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition())
    }

    @Test("Pushed frames reach shared state outside the split view", .timeLimit(.minutes(1)))
    func pushedFramesReachSharedStateOutsideTheSplitView() async throws {
        let host = hostValue("mac")
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in frames.stream })
        feed.setHosts([host])
        let observation = Task { await feed.observe() }
        defer { observation.cancel(); frames.continuation.finish() }
        let state = try appState()
        state.selectedHostId = host.id
        let window = mount(appState: state, hostID: host.id, feed: feed)
        defer { window.isHidden = true }
        frames.continuation.yield(.frame(.snapshot(Self.rows)))
        try await waitUntil { state.latestWorktrees == Self.rows }
    }

    @Test("@spec IPAD-1.25: When the iPad layout starts observing a paired host's pushed panes-state frames, the application shall recompute the shared worktree state from the first frame even if its rows equal state seeded before observation.", .timeLimit(.minutes(1)))
    func firstFrameRecomputesRowsSeededBeforeObservation() async throws {
        let host = hostValue("mac")
        let frames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in frames.stream })
        feed.setHosts([host])
        let observation = Task { await feed.observe() }
        defer { observation.cancel(); frames.continuation.finish() }
        let state = try appState()
        state.selectedHostId = host.id
        state.latestWorktrees = Self.rows
        // The seeded state names a pane the host has since closed.
        state.selectedWorktreePath = Self.rows[0].path
        state.focusedPaneId = "closed"
        let window = mount(appState: state, hostID: host.id, feed: feed)
        defer { window.isHidden = true }
        frames.continuation.yield(.frame(.snapshot(Self.rows)))
        try await waitUntil { state.focusedPaneId == "s" }
    }

    @Test("@spec IPAD-1.34: While a different host's worktree is selected, the application shall leave shared worktree state alone when other hosts push frames.", .timeLimit(.minutes(1)))
    func otherHostsFramesLeaveSelectionAlone() async throws {
        let selected = hostValue("mac"), other = hostValue("box")
        let selectedFrames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        let otherFrames = AsyncStream<RemoteWorktreeUpdate>.makeStream()
        let feed = MultiHostFeed(coordinator: nil, updates: { $0.id == selected.id ? selectedFrames.stream : otherFrames.stream })
        feed.setHosts([selected, other])
        let observation = Task { await feed.observe() }
        defer { observation.cancel(); selectedFrames.continuation.finish(); otherFrames.continuation.finish() }
        let state = try appState()
        state.selectedHostId = selected.id
        let window = mount(appState: state, hostID: selected.id, feed: feed)
        defer { window.isHidden = true }
        otherFrames.continuation.yield(.frame(.snapshot(Self.rows)))
        try await waitUntil { feed.state.isLive(other.id) }
        #expect(state.latestWorktrees.isEmpty)
    }

    @Test("@spec IPAD-1.26: When the iPad layout applies a pushed panes-state frame whose rows equal the shared worktree state, the application shall leave the shared rows unwritten, so views observing them are not invalidated by a repeated frame.")
    func equalFrameLeavesSharedStateUnwritten() throws {
        let suite = "ipad-feed-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let appState = MobileAppModel(defaults: defaults)
        IPadRootLayout.onWorktreeListChanged(appState: appState, list: Self.rows)

        func track() -> Flag {
            let invalidated = Flag()
            withObservationTracking {
                _ = appState.latestWorktrees
            } onChange: { invalidated.set() }
            return invalidated
        }
        let repeated = track()
        // The wire decoder can allocate new storage for equal rows.
        IPadRootLayout.onWorktreeListChanged(appState: appState, list: Self.rows.map { $0.with() })
        #expect(!repeated.isSet)

        // The tracking does see a frame that changes the rows.
        let changed = track()
        IPadRootLayout.onWorktreeListChanged(appState: appState, list: [])
        #expect(changed.isSet)
    }

    @Test("@spec IPAD-1.44: When a notification, recent pane, or context link resolves from a separate snapshot, the application shall open the resolved target and show the selected host's live rows by its next frame, even if that frame repeats.", .timeLimit(.minutes(1)))
    func activationBetweenIdenticalFramesKeepsLiveRows() async throws {
        let host = hostValue("mac")
        let state = try appState()
        state.selectedHostId = host.id
        let feed = MultiHostFeed(coordinator: nil)
        feed.setHosts([host])
        let window = mount(appState: state, hostID: host.id, feed: feed)
        defer { window.isHidden = true }

        let row = Self.rows[0]
        let liveRows = [row, row.with(path: "/repo/second")]
        feed.receive(.frame(.snapshot(liveRows)), from: host)
        try await waitUntil { state.latestWorktrees == liveRows }

        let invalidated = Flag()
        withObservationTracking { _ = state.latestWorktrees } onChange: { invalidated.set() }
        let route = MobileStopNotificationRoute(hostID: host.id, worktreePath: row.path,
            worktreeID: nil, originDeviceID: nil, paneID: "s")
        let olderRow = row.with(layout: .leaf(sessionName: "s", title: "Previous title",
            attentionText: nil, isBusy: false, attentionSource: nil))
        let target = try await MobileNotificationActivation.resolve(route, fetch: { [olderRow] },
            reopen: { _ in Issue.record("The worktree is already running") }, isCurrent: { true })
        RootView.applyActivationTarget(target, host: host, feed: feed, to: state)
        feed.receive(.frame(.snapshot(liveRows)), from: host)

        #expect(state.latestWorktrees == liveRows)
        #expect(!invalidated.isSet)
        #expect(state.selectedWorktreePath == row.path)
        #expect(state.focusedPaneId == "s")
    }

    @Test("A late callback from the previous host preserves the activated host's rows and pane route", .timeLimit(.minutes(1)))
    func lateFrameAfterHostSwitch() async throws {
        let oldHost = hostValue("first"), newHost = hostValue("second")
        let state = try appState()
        state.selectedHostId = oldHost.id
        let feed = MultiHostFeed(coordinator: nil)
        feed.setHosts([oldHost, newHost])
        // Keep the old modifier mounted across the switch. The outer observer
        // confirms SwiftUI has delivered its late frame before we assert.
        var observed: [WorktreePanes]?
        let view = Color.clear
            .modifier(IPadWorktreeFeed(hostID: oldHost.id, feed: feed, appState: state) { _ in })
            .modifier(FollowsFeed(read: { $0.state.rawRows(of: oldHost.id) }, apply: { observed = $0 }))
            .environment(\.multiHostFeed, feed)
        let window = mount(view)
        defer { window.isHidden = true }
        feed.receive(.frame(.snapshot(Self.rows)), from: oldHost)
        try await waitUntil { state.latestWorktrees == Self.rows }

        feed.receive(.frame(.snapshot([])), from: newHost)
        let row = Self.rows[0].with(path: "/repo/reopened")
        let pane = try #require(row.layout?.leaves.first)
        RootView.applyActivationTarget(.init(rows: [row], worktree: row, pane: pane),
            host: newHost, feed: feed, to: state)
        let lateRows = [Self.rows[0].with(path: "/repo/late")]
        feed.receive(.frame(.snapshot(lateRows)), from: oldHost)
        try await waitUntil { observed == lateRows }

        #expect(state.latestWorktrees == [row])
        #expect(state.selectedHostId == newHost.id)
        #expect(state.selectedWorktreePath == row.path)
        #expect(state.focusedPaneId == pane.sessionName)
        var expected = NavigationPath()
        expected.append(SessionStep(host: newHost, worktreePath: row.path, sessionName: pane.sessionName,
            title: pane.displayTitle, worktreeProject: SidebarProjection.projects([row]).first))
        #expect(RootView.compactSelection(appState: state, hosts: [newHost], showsProjectRail: false)?.path == expected)
    }

    @Test("A reopened pane survives the switch to a host whose live list is still empty", .timeLimit(.minutes(1)))
    func reopenedPaneBeforeDestinationFrame() async throws {
        let oldHost = hostValue("first"), newHost = hostValue("second")
        let state = try appState()
        state.selectedHostId = oldHost.id
        let feed = MultiHostFeed(coordinator: nil)
        feed.setHosts([oldHost, newHost])
        feed.receive(.frame(.snapshot(Self.rows)), from: oldHost)
        feed.receive(.frame(.snapshot([])), from: newHost)
        var displayedHost: UUID?
        let window = mount(FollowSelection(state: state, feed: feed) { displayedHost = $0 })
        defer { window.isHidden = true }
        try await waitUntil { state.latestWorktrees == Self.rows }

        let row = Self.rows[0].with(path: "/repo/reopened")
        let pane = try #require(row.layout?.leaves.first)
        RootView.applyActivationTarget(.init(rows: [row], worktree: row, pane: pane),
            host: newHost, feed: feed, to: state)
        try await waitUntil { displayedHost == newHost.id }
        #expect(state.latestWorktrees == [row])
        #expect(state.selectedWorktreePath == row.path)
        let next = [row, row.with(path: "/repo/another")]
        feed.receive(.frame(.snapshot(next)), from: newHost)
        try await waitUntil { state.latestWorktrees == next }
        #expect(state.selectedWorktreePath == row.path)
        #expect(state.focusedPaneId == pane.sessionName)
    }

    @Test("The next identical frame repairs a fetched detail within one view update, including on reconnect", .timeLimit(.minutes(1)), arguments: [false, true])
    func repeatedFrameRepairsFetchedDetail(disconnect: Bool) async throws {
        let host = hostValue("mac")
        let state = try appState()
        state.selectedHostId = host.id
        let feed = MultiHostFeed(coordinator: nil)
        feed.setHosts([host])
        let row = Self.rows[0]
        let liveRows = [row, row.with(path: "/repo/second")]
        feed.receive(.frame(.snapshot(liveRows)), from: host)
        let window = mount(appState: state, hostID: host.id, feed: feed)
        defer { window.isHidden = true }
        try await waitUntil { state.latestWorktrees == liveRows }

        let fetched = row.with(layout: .leaf(sessionName: "reopened", title: "Shell",
            attentionText: nil, isBusy: false, attentionSource: nil))
        let pane = try #require(fetched.layout?.leaves.first)
        if disconnect { feed.receive(.unavailable, from: host) }
        RootView.applyActivationTarget(.init(rows: [fetched], worktree: fetched, pane: pane),
            host: host, feed: feed, to: state)
        #expect(state.latestWorktrees == [fetched])
        #expect(state.focusedPaneId == "reopened")
        feed.receive(.frame(.snapshot(liveRows)), from: host)
        try await waitUntil { state.latestWorktrees == liveRows }
        #expect(state.focusedPaneId == "s")
    }

    private struct FollowSelection: View {
        let state: MobileAppModel
        let feed: MultiHostFeed
        let displayed: (UUID?) -> Void

        var body: some View {
            Color.clear.modifier(IPadWorktreeFeed(hostID: state.selectedHostId, feed: feed, appState: state) { _ in })
                .onChange(of: state.selectedHostId, initial: true) { _, id in displayed(id) }
        }
    }

    @Test("@spec IOS-10.10: When a paired host pushes a worktree frame equal to the one the feed already holds, the application shall leave the feed's state unwritten, so views observing it are not redrawn by a repeated frame.")
    func repeatedFrameLeavesFeedStateUnwritten() {
        let host = hostValue("mac")
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in nil })
        feed.setHosts([host])
        feed.receive(.frame(.snapshot(Self.rows)), from: host)
        func track() -> Flag {
            let invalidated = Flag()
            withObservationTracking { _ = feed.state } onChange: { invalidated.set() }
            return invalidated
        }
        let repeated = track()
        feed.receive(.frame(.snapshot(Self.rows)), from: host)
        #expect(!repeated.isSet)

        let changed = track()
        feed.receive(.frame(.snapshot([])), from: host)
        #expect(changed.isSet)
        #expect(feed.state.rows.isEmpty)
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private static let rows = [WorktreePanes(path: "/repo/review", displayName: "review", repoDisplayName: "repo",
        displayBranch: "review", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
        attentionText: "Needs review", layout: .leaf(sessionName: "s", title: "shell",
            attentionText: nil, isBusy: false, attentionSource: nil))]
}
#endif
