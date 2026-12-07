#if canImport(UIKit)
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
