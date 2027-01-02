#if canImport(UIKit)
import Testing
import Foundation
import GrafttyCommandUI
@testable import GrafttyProtocol
@testable import GrafttyMobileKit

@MainActor
@Suite("MobileAppModel — selection state + UserDefaults persistence")
struct MobileAppModelTests {

    private func freshDefaults() -> UserDefaults {
        let suiteName = "MobileAppModelTests-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        return suite
    }

    /// Paths repeat across hosts, and a notification or card opens an agent without its row being tapped.
    @Test func selectingAnAgentAnyWayRecordsItAsOpened() {
        let state = MobileAppModel(defaults: freshDefaults())
        func row(_ host: String) -> WorktreePanes {
            WorktreePanes(path: "/repo", displayName: "repo", repoDisplayName: "repo", displayBranch: "main", state: .running,
                isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
                origin: .init(deviceID: RemoteDeviceID(value: host), deviceLabel: host, relayDepth: 0),
                sidebar: .init(id: host + ":main", projectID: host + ":repo"))
        }
        for host in ["studio", "mini"] {
            state.latestWorktrees = [row(host)]
            state.select(hostID: UUID(), worktreePath: "/repo", paneID: nil)
        }
        state.select(hostID: nil, worktreePath: nil, paneID: nil)
        #expect(state.sidebarNavigation.recentlyOpenedRowIDs == [row("mini"), row("studio")].map(MergedWorktreeList.identity))
    }

    @Test("defaults: nil host, nil worktree, nil pane, 320 sidebar width, fallback theme")
    func defaults() {
        let defaults = freshDefaults()
        let state = MobileAppModel(defaults: defaults)
        #expect(state.selectedHostId == nil)
        #expect(state.selectedWorktreePath == nil)
        #expect(state.focusedPaneId == nil)
        #expect(state.latestWorktrees.isEmpty)
        #expect(state.focusRequestCount == 0)
        #expect(state.sidebarWidth == 320)
        #expect(state.theme == GhosttyThemeColors.fallback)
    }

    @Test("writing selectedHostId persists across instantiation")
    func selectedHostIdRoundTrip() {
        let defaults = freshDefaults()
        let id = UUID()
        let a = MobileAppModel(defaults: defaults)
        a.selectedHostId = id

        let b = MobileAppModel(defaults: defaults)
        #expect(b.selectedHostId == id)
    }

    @Test("writing sidebarWidth persists across instantiation")
    func sidebarWidthRoundTrip() {
        let defaults = freshDefaults()
        let a = MobileAppModel(defaults: defaults)
        a.sidebarWidth = 412.5

        let b = MobileAppModel(defaults: defaults)
        #expect(b.sidebarWidth == 412.5)
    }

    @Test("selectedWorktreePath, focusedPaneId, and theme are in-memory only")
    func inMemoryFieldsResetOnRecreate() {
        let defaults = freshDefaults()
        let a = MobileAppModel(defaults: defaults)
        a.selectedWorktreePath = "/Users/me/projects/foo"
        a.focusedPaneId = "session-xyz"
        a.theme = GhosttyThemeColors(
            backgroundRGB: .init(r: 0.1, g: 0.2, b: 0.3),
            foregroundRGB: .init(r: 0.9, g: 0.9, b: 0.9)
        )

        let b = MobileAppModel(defaults: defaults)
        #expect(b.selectedWorktreePath == nil)
        #expect(b.focusedPaneId == nil)
        #expect(b.theme == GhosttyThemeColors.fallback)
    }

    @Test("nil-ing selectedHostId removes it from defaults")
    func nilSelectedHostIdClears() {
        let defaults = freshDefaults()
        let a = MobileAppModel(defaults: defaults)
        a.selectedHostId = UUID()
        a.selectedHostId = nil

        let b = MobileAppModel(defaults: defaults)
        #expect(b.selectedHostId == nil)
    }

    @Test("requesting active terminal increments keyboard focus only")
    func activeRequestCounters() {
        let state = MobileAppModel(defaults: freshDefaults())
        #expect(state.focusRequestCount == 0)

        state.requestActiveTerminal()

        #expect(state.focusRequestCount == 1)
    }

    @Test("@spec IPAD-1.30: When MobileAppModel is constructed with an injected UserDefaults suite, the application shall read and write the nested sidebar navigation state through that same suite rather than the standard defaults.")
    func sidebarNavigationUsesInjectedDefaults() {
        let defaults = freshDefaults()
        defaults.set(240.0, forKey: "sidebar.mobile.railWidth")
        defaults.set(false, forKey: "sidebar.mobile.collapsed")

        let state = MobileAppModel(defaults: defaults)
        #expect(state.sidebarNavigation.railExpandedWidth == 240)
        #expect(state.sidebarNavigation.railCollapsed == false)

        state.sidebarNavigation.railExpandedWidth = 150
        #expect(defaults.double(forKey: "sidebar.mobile.railWidth") == 150)
    }
}
#endif
