#if canImport(UIKit)
@testable import GrafttyCommandUI
import GrafttyProtocol
import SwiftUI
import Testing
import UIKit
import XCTest
@testable import GrafttyMobileKit

@MainActor
@Suite(.serialized)
struct IPadRootLayoutSettlingTests {
    @Test("The layout fixture keeps sidebar preferences in its isolated defaults")
    func fixtureKeepsSidebarDefaultsIsolated() throws {
        let fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: true)
        defer { fixture.cleanUp() }
        let key = "sidebar.mobile.railWidth"
        fixture.state.sidebarNavigation.railExpandedWidth = 412
        #expect(fixture.defaults.double(forKey: key) == 412)
    }

    // CI's iPhone 17 stays compact in landscape. Change the viewport and
    // traits on the same controller to exercise the production RootView.
    @Test("@spec IPAD-1.27: When a phone's retained RootView enters or resizes in the regular-width mobile split layout, the application shall use the current safe-area width and render the retained sidebar visibility.", arguments: [true, false], [true, false])
    func retainedRootUsesRegularWidthGeometry(sidebarShown: Bool, hasHost: Bool) async throws {
        let fixture = try SplitLayoutFixture(sidebarShown: sidebarShown, hasHost: hasHost)
        defer { fixture.cleanUp() }
        fixture.debounce = ManualSidebarWidthDebounce()
        await fixture.unlock()

        let host = LayoutPassHost(rootView: fixture.root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        window.traitOverrides.horizontalSizeClass = .compact
        window.traitOverrides.verticalSizeClass = .regular
        host.limit = 1024
        host.onLimit = { [weak window] in window?.isHidden = true; window?.rootViewController = nil }
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await awaitCommittedLayout("The compact root laid out") {
            window.rootViewController == nil || (host.passes > 0
                && host.view.bounds.size == window.bounds.size
                && host.traitCollection.horizontalSizeClass == .compact)
        }
        try #require(window.rootViewController === host)
        #expect(firstSplitView(in: host) == nil)

        host.passes = 0
        host.limit = 24
        let mode: UISplitViewController.DisplayMode = sidebarShown ? .oneBesideSecondary : .secondaryOnly
        let visibility: NavigationSplitViewVisibility = sidebarShown ? .all : .detailOnly
        let state = fixture.state
        func hasRegularGeometry(_ host: UIViewController, _ window: UIWindow) -> Bool {
            guard let split = firstSplitView(in: host),
                  split.viewIfLoaded?.window === window,
                  split.viewController(for: .secondary)?.viewIfLoaded?.window === window else { return false }
            return host.traitCollection.horizontalSizeClass == .regular
                && host.traitCollection.verticalSizeClass == .compact
                && host.view.bounds.size == window.bounds.size
                && split.displayMode == mode
                && state.columnVisibility == visibility
                && abs(state.navigationWindowWidth - host.view.safeAreaLayoutGuide.layoutFrame.width) < 1
        }

        // The first regular-width layout mounts the split. UIKit can keep
        // calling back within that commit after the requested geometry exists.
        // Check the existing timeout from the callback too, since XCTest's
        // waiter cannot interrupt a synchronous UIKit commit.
        host.layoutDeadline = .now + .seconds(layoutObservationTimeout)
        host.shouldStopAtPassLimit = { [weak host, weak window] in
            guard let host, let window else { return true }
            return !hasRegularGeometry(host, window)
        }
        window.frame = CGRect(x: 0, y: 0, width: 1194, height: 834)
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .compact
        try await awaitCommittedLayout("The retained root laid out its first regular-width split") {
            window.rootViewController == nil || (host.passes > 0 && hasRegularGeometry(host, window))
        }
        try #require(window.rootViewController === host, "The layout guard detached the first split")
        let split = try #require(firstSplitView(in: host))

        // Change only the viewport so the following count covers a split
        // that is already mounted. Keep the original 24-pass guard here.
        host.passes = 0
        host.layoutDeadline = nil
        host.shouldStopAtPassLimit = nil
        window.frame.size.width = 1000
        try await awaitCommittedLayout("The mounted split resized at regular width") {
            window.rootViewController == nil || (host.passes > 0 && hasRegularGeometry(host, window))
        }
        try #require(window.rootViewController === host, "The layout guard detached the resized split")
        #expect(firstSplitView(in: host) === split)
        #expect(host.passes <= host.limit)
        #expect(fixture.state.selectedHostId == fixture.store.hosts.first?.id)
    }

    @Test("@spec IPAD-1.45: When the regular-width mobile split layout mounts cold, the application shall settle its committed split geometry within a bounded layout pass budget without detaching the root controller.", arguments: [true, false], [true, false])
    func coldRegularMountSettlesWithinPassBudget(sidebarShown: Bool, hasHost: Bool) async throws {
        let fixture = try SplitLayoutFixture(sidebarShown: sidebarShown, hasHost: hasHost)
        defer { fixture.cleanUp() }
        fixture.debounce = ManualSidebarWidthDebounce()
        await fixture.unlock()

        let host = LayoutPassHost(rootView: fixture.root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .compact
        host.limit = 24
        host.layoutDeadline = .now + .seconds(layoutObservationTimeout)
        host.onLimit = { [weak window] in window?.isHidden = true; window?.rootViewController = nil }
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = host
        window.makeKeyAndVisible()

        let mode: UISplitViewController.DisplayMode = sidebarShown ? .oneBesideSecondary : .secondaryOnly
        let visibility: NavigationSplitViewVisibility = sidebarShown ? .all : .detailOnly
        let state = fixture.state
        try await awaitCommittedLayout("The cold regular-width split layout settled") {
            guard window.rootViewController != nil else { return true }
            guard host.passes > 0,
                  let split = firstSplitView(in: host),
                  split.viewIfLoaded?.window === window,
                  split.viewController(for: .secondary)?.viewIfLoaded?.window === window else { return false }
            return host.traitCollection.horizontalSizeClass == .regular
                && host.traitCollection.verticalSizeClass == .compact
                && host.view.bounds.size == window.bounds.size
                && split.displayMode == mode
                && state.columnVisibility == visibility
                && abs(state.navigationWindowWidth - host.view.safeAreaLayoutGuide.layoutFrame.width) < 1
        }
        try #require(window.rootViewController === host, "Cold regular-width mount exceeded the \(host.limit)-pass layout budget (passes=\(host.passes))")
        #expect(host.passes <= host.limit)
    }

    @Test("Regular-width split layout syncs column visibility and theme interface style")
    func columnVisibilityAndThemeStyleSyncWithSplitController() async throws {
        let fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: true)
        defer { fixture.cleanUp() }
        fixture.debounce = ManualSidebarWidthDebounce()
        await fixture.unlock()

        let host = LayoutPassHost(rootView: fixture.root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .compact
        host.limit = 48
        host.onLimit = { [weak window] in window?.isHidden = true; window?.rootViewController = nil }
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = host
        window.makeKeyAndVisible()

        try await awaitCommittedLayout("Initial split mounted with sidebar shown") {
            if window.rootViewController == nil { return true }
            guard let split = firstSplitView(in: host) else { return false }
            return split.displayMode == .oneBesideSecondary
                && split.overrideUserInterfaceStyle == .dark
                && split.showsSecondaryOnlyButton
                && split.preferredSplitBehavior == .tile
        }
        try #require(window.rootViewController === host)
        let split = try #require(firstSplitView(in: host))

        let primaryNav = try #require(split.viewController(for: .primary) as? UINavigationController)
        let secondaryNav = try #require(split.viewController(for: .secondary) as? UINavigationController)
        #expect(primaryNav.topViewController?.navigationItem.leftItemsSupplementBackButton == true)
        #expect(secondaryNav.topViewController?.navigationItem.leftItemsSupplementBackButton == true)

        fixture.state.columnVisibility = .detailOnly
        try await awaitCommittedLayout("Programmatic collapse hides sidebar") {
            window.rootViewController == nil || split.displayMode == .secondaryOnly
        }
        try #require(window.rootViewController === host)

        fixture.state.columnVisibility = .all
        try await awaitCommittedLayout("Programmatic expand restores sidebar") {
            window.rootViewController == nil || split.displayMode == .oneBesideSecondary
        }
        try #require(window.rootViewController === host)

        // UIKit-initiated hide/show syncs back to appState.columnVisibility.
        split.hide(.primary)
        try await awaitCommittedLayout("UIKit hide syncs detailOnly to appState") {
            window.rootViewController == nil || (split.displayMode == .secondaryOnly && fixture.state.columnVisibility == .detailOnly)
        }
        try #require(window.rootViewController === host)

        split.show(.primary)
        try await awaitCommittedLayout("UIKit show syncs all to appState") {
            window.rootViewController == nil || (split.displayMode == .oneBesideSecondary && fixture.state.columnVisibility == .all)
        }
        try #require(window.rootViewController === host)

        fixture.state.theme = GhosttyThemeColors(parsingConfigText: "background = #ffffff\nforeground = #111111\n")
        try await awaitCommittedLayout("Light theme updates split overrideUserInterfaceStyle") {
            window.rootViewController == nil || split.overrideUserInterfaceStyle == .light
        }
        #expect(window.rootViewController === host)
    }

    @Test("RegularSplitView forwards defaultAppStorage, applies theme colorScheme, and keeps UIKit per-column horizontalSizeClass")
    func splitColumnsForwardStorageAndPreserveColumnSizeClass() async throws {
        let suite = "split-env-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("isolated-value", forKey: "regularSplitEnvProbe")

        @MainActor
        final class ProbeBox {
            var storageValue: String?
            var sidebarHorizontalClass: UserInterfaceSizeClass?
            var sidebarColorScheme: ColorScheme?
        }
        let box = ProbeBox()

        struct SidebarEnvProbe: View {
            @AppStorage("regularSplitEnvProbe") private var value = "missing"
            @Environment(\.horizontalSizeClass) private var sizeClass
            @Environment(\.colorScheme) private var colorScheme
            let box: ProbeBox
            var body: some View {
                Color.clear
                    .onAppear {
                        box.storageValue = value
                        box.sidebarHorizontalClass = sizeClass
                        box.sidebarColorScheme = colorScheme
                    }
                    .onChange(of: sizeClass) { _, next in box.sidebarHorizontalClass = next }
                    .onChange(of: colorScheme) { _, next in box.sidebarColorScheme = next }
            }
        }

        let root = RegularSplitView(
            columnVisibility: .constant(.all),
            minSidebarWidth: 220,
            idealSidebarWidth: 320,
            maxSidebarWidth: 676,
            isDarkTheme: true
        ) {
            SidebarEnvProbe(box: box)
        } detail: {
            Color.clear
        }
        .defaultAppStorage(defaults)

        let host = LayoutPassHost(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        // Force opposite OS appearance on the host window to confirm columns still receive isDarkTheme.
        window.overrideUserInterfaceStyle = .light
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = host
        window.makeKeyAndVisible()

        try await awaitCommittedLayout("Sidebar probe received storage, dark colorScheme, and compact column trait") {
            box.storageValue == "isolated-value"
                && box.sidebarHorizontalClass == .compact
                && box.sidebarColorScheme == .dark
        }
        #expect(box.storageValue == "isolated-value")
        #expect(box.sidebarHorizontalClass == .compact)
        #expect(box.sidebarColorScheme == .dark)
    }

    /// UIKit gives a focused text field Command and an arrow unless a command
    /// claims priority, so what the split view publishes decides who gets the key.
    @Test("Focused text gives up the arrow shortcuts it has no use for, and Back and Forward change the worktree", .timeLimit(.minutes(1)))
    func arrowShortcutsFollowFocusedText() async throws {
        // A host that cannot be reached would report no rows at any moment, which clears the selection.
        let fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: false)
        defer { fixture.cleanUp() }
        await fixture.unlock()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = UIHostingController(rootView: fixture.root)
        window.makeKeyAndVisible()
        let host = try #require(window.rootViewController)
        try await awaitCommittedLayout("The split view is on screen") { firstSplitView(in: host)?.viewIfLoaded?.window === window }
        let split = try #require(firstSplitView(in: host) as? RegularSplitViewController)
        func offered() -> [WorktreeArrowCommand] {
            (split.keyCommands ?? []).filter(\.wantsPriorityOverSystemBehavior)
                .compactMap { ($0.propertyList as? String).flatMap(WorktreeArrowCommand.init(rawValue:)) }
        }

        let field = UITextField(frame: CGRect(x: 0, y: 0, width: 200, height: 40))
        split.view.addSubview(field)
        #expect(offered().isEmpty)
        try #require(field.becomeFirstResponder())
        #expect(offered() == WorktreeArrowCommand.allCases)
        field.text = "one two"
        #expect(offered().isEmpty)
        field.text = ""

        let state = fixture.state
        let worktrees = ["/repo/a", "/repo/b"].map { path in
            WorktreePanes(path: path, displayName: path, repoDisplayName: "repo", displayBranch: "main", state: .running,
                          isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        }
        state.latestWorktrees = worktrees
        func select(_ path: String) async throws {
            state.select(hostID: state.selectedHostId, worktreePath: path, paneID: nil)
            try await awaitCommittedLayout("\(path) is in Back history") { state.worktreeHistory.recentTargets.contains(path) }
        }
        try await select("/repo/a")
        try await select("/repo/b")
        for (command, path) in [(WorktreeArrowCommand.back, "/repo/a"), (.forward, "/repo/b")] {
            try #require(field.becomeFirstResponder())
            let key = try #require(split.keyCommands?.first { $0.propertyList as? String == command.rawValue })
            split.performArrowCommand(key)
            #expect(state.selectedWorktreePath == path)
        }
    }

    @Test("Tapping a notification gives up the row waiting to open before its worktree is found", .timeLimit(.minutes(1)))
    func tappingANotificationGivesUpThePendingRow() async throws {
        // Without a host there is no sidebar list to replace the rows set below.
        let fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: false)
        defer { fixture.cleanUp() }
        await fixture.unlock()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .regular
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController = UIHostingController(rootView: fixture.root)
        window.makeKeyAndVisible()
        let host = try #require(window.rootViewController)
        try await awaitCommittedLayout("The split view is on screen") { firstSplitView(in: host)?.viewIfLoaded?.window === window }

        let worktrees = ["a", "b", "c"].map { name in
            WorktreePanes(path: "/repo/" + name, displayName: name, repoDisplayName: "repo", displayBranch: name, state: .running,
                          isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: nil)
        }
        let rows = MergedWorktreeList.build(rows: worktrees, availability: { _ in .reachable }, projectIsOnSeveralHosts: false)
            .temporary.map { WorktreeStepRow(projectID: "p", row: $0) }
        try #require(rows.count == 3)
        let controller = SidebarStepController(clock: VirtualClock())
        controller.source = .init(rows: { rows }, selectedID: { rows[0].row.id }, currentHold: { WorktreeActivitySections().hold },
                                  highlight: { _ in }, returnTo: { _ in }, open: { _ in })
        fixture.state.stepController = controller
        for _ in 0..<2 { controller.step(forward: true) }
        #expect(controller.highlightedID == rows[2].row.id)

        let route = MobileStopNotificationRoute(hostID: UUID(), worktreePath: "/repo/d", worktreeID: nil, originDeviceID: nil, paneID: nil)
        let tap = MobileAgentNotifications.request(for: MobileStopNotification(identifier: "stop", pushDelivery: nil,
            timestamp: Date(), title: "", subtitle: "", body: "", route: route))
        for _ in 0..<200 where controller.highlightedID != nil {
            // With no host to open, the app's check at launch can discard a tap before the view sees it.
            fixture.notifications.open(tap)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(controller.highlightedID == nil)
        #expect(controller.hold == nil)
    }

    private func firstSplitView(in controller: UIViewController) -> UISplitViewController? {
        (controller as? UISplitViewController) ?? controller.children.lazy.compactMap { firstSplitView(in: $0) }.first
    }

    @Test("@spec IPAD-1.28: When the regular-width mobile sidebar is collapsed or has no host content, the application shall preserve the remembered expanded sidebar width through the persistence debounce.", arguments: [true, false], [true, false])
    func remembersExpandedSidebarWidth(sidebarShown: Bool, hasHost: Bool) async throws {
        let fixture = try SplitLayoutFixture(sidebarShown: sidebarShown, hasHost: hasHost)
        defer { fixture.cleanUp() }
        // Above the split view's maximum, so the visible case must persist
        // a new measurement rather than pass with the preseeded value.
        fixture.state.sidebarWidth = 900
        let debounce = ManualSidebarWidthDebounce()
        fixture.debounce = debounce
        await fixture.unlock()
        let window = try await mountRegularWidth(fixture, publishesSidebarWidth: hasHost)
        defer { window.isHidden = true; window.rootViewController = nil }
        debounce.elapse()
        print("706 debounce: shown=\(sidebarShown) hasHost=\(hasHost) scheduled=\(debounce.scheduled) remembered=\(fixture.state.sidebarWidth)")
        if !sidebarShown || !hasHost {
            #expect(debounce.scheduled == 0)
            #expect(fixture.state.sidebarWidth == 900)
            #expect(MobileAppModel(defaults: fixture.defaults).sidebarWidth == 900)
        } else {
            #expect(fixture.state.sidebarWidth >= 220 && fixture.state.sidebarWidth < 900)
            #expect(MobileAppModel(defaults: fixture.defaults).sidebarWidth == fixture.state.sidebarWidth)
        }
    }

    @Test("@spec IPAD-1.29: While a measured regular-width mobile sidebar width waits in the persistence debounce, the application shall keep the remembered width until the debounce elapses.")
    func holdsMeasuredSidebarWidthUntilDebounceElapses() async throws {
        let fixture = try SplitLayoutFixture(sidebarShown: true, hasHost: true)
        defer { fixture.cleanUp() }
        fixture.state.sidebarWidth = 900
        let debounce = ManualSidebarWidthDebounce()
        fixture.debounce = debounce
        await fixture.unlock()
        let window = try await mountRegularWidth(fixture, publishesSidebarWidth: true)
        defer { window.isHidden = true; window.rootViewController = nil }
        #expect(debounce.pendingCount == 1)
        #expect(fixture.state.sidebarWidth == 900)
        #expect(MobileAppModel(defaults: fixture.defaults).sidebarWidth == 900)
        debounce.elapse()
        #expect(fixture.state.sidebarWidth >= 220 && fixture.state.sidebarWidth < 900)
        #expect(MobileAppModel(defaults: fixture.defaults).sidebarWidth == fixture.state.sidebarWidth)
    }

    /// Mounts the root with regular-width landscape traits. With host
    /// content, wait for a measured width. A hostless sidebar can stay at its
    /// initial width through the persistence debounce (#706).
    /// Detach after 24 layout passes to bound cold-mount storms (#704).
    private func mountRegularWidth(_ fixture: SplitLayoutFixture, publishesSidebarWidth: Bool) async throws -> UIWindow {
        let appeared = XCTestExpectation(description: "The regular-width root appeared")
        appeared.assertForOverFulfill = false
        let delivered = XCTestExpectation(description: "The split view resolved its sidebar width")
        delivered.assertForOverFulfill = false
        let host = LayoutPassHost(rootView: fixture.root
            .onAppear { appeared.fulfill() }
            .backgroundPreferenceValue(SidebarWidthKey.self) { width in
                // A hostless sidebar can start and stay at the default zero.
                Color.clear.onChange(of: width, initial: true) { _, width in
                    if width > 0 || !publishesSidebarWidth { delivered.fulfill() }
                }
            })
        host.limit = 24
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1194, height: 834))
        window.traitOverrides.horizontalSizeClass = .regular
        window.traitOverrides.verticalSizeClass = .compact
        host.onLimit = { [weak window] in window?.isHidden = true; window?.rootViewController = nil }
        window.rootViewController = host
        window.makeKeyAndVisible()
        do {
            let result = await XCTWaiter.fulfillment(of: [appeared, delivered], timeout: 10)
            try #require(result == .completed)
            try #require(abs(fixture.state.navigationWindowWidth - host.view.safeAreaLayoutGuide.layoutFrame.width) < 1)
        } catch {
            window.isHidden = true
            window.rootViewController = nil
            throw error
        }
        return window
    }
}
#endif
