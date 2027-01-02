#if canImport(UIKit)
import CoreFoundation
@testable import GrafttyProtocol
import SwiftUI
import Testing
import UIKit
import XCTest
@testable import GrafttyMobileKit

let layoutObservationTimeout = 10

@MainActor
final class LayoutPassHost<Content: View>: UIHostingController<Content> {
    var passes = 0
    var limit = 24
    var layoutDeadline: ContinuousClock.Instant?
    var shouldStopAtPassLimit: (() -> Bool)?
    var onLimit: (() -> Void)?
    var onTransitionComplete: (() -> Void)?
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        passes += 1
        if let layoutDeadline, ContinuousClock.now >= layoutDeadline {
            self.layoutDeadline = nil
            onLimit?()
        } else if passes == limit + 1, shouldStopAtPassLimit?() ?? true {
            onLimit?()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            let callback = self?.onTransitionComplete
            self?.onTransitionComplete = nil
            callback?()
        }
    }
}

@MainActor
final class SplitLayoutFixture {
    private let suite = "ipad-layout-\(UUID())"
    private let storeURL: URL
    let defaults: UserDefaults
    let store: HostStore
    let state: MobileAppModel
    let gate = BiometricGate(authenticator: UnlockedAuthenticator())
    let notifications: MobileAgentNotifications
    /// Replaces the real sidebar-width persistence debounce when set.
    var debounce: ManualSidebarWidthDebounce?

    init(sidebarShown: Bool, hasHost: Bool) throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        storeURL = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".json")
        store = HostStore(storeURL: storeURL)
        // The sidebar lists every paired host, so no host content means none saved.
        let host = hasHost ? try store.add(Host(label: "mac", baseURL: URL(string: "http://127.0.0.1:9")!)) : nil
        state = MobileAppModel(defaults: defaults)
        state.select(hostID: host?.id, worktreePath: nil, paneID: nil)
        state.columnVisibility = sidebarShown ? .all : .detailOnly
        notifications = MobileAgentNotifications(defaults: defaults)
    }

    func unlock() async {
        gate.applicationWillEnterForeground()
        await gate.authenticateOnActivation()
    }

    var root: some View {
        RootView(hostStore: store, gate: gate, notifications: notifications,
            appState: state, notificationIO: .init(fetch: { _ in [] }, reopen: { _, _ in }))
            .environment(\.scenePhase, .active)
            .defaultAppStorage(defaults)
            .environment(\.sidebarWidthDebounce, debounce?.debounce ?? .standard)
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: storeURL)
    }

    private struct UnlockedAuthenticator: BiometricAuthenticator {
        func authenticate(reason: String) async -> Result<Void, Error> { .success(()) }
    }
}

/// Stands in for the 250ms sidebar-width persistence debounce. Records each
/// write synchronously, inside the preference delivery that scheduled it, and
/// runs the uncancelled ones only when the test elapses it.
@MainActor
final class ManualSidebarWidthDebounce {
    private(set) var scheduled = 0
    private var pending: [Int: @MainActor () -> Void] = [:]
    var pendingCount: Int { pending.count }

    // Weak: a pending write captures the persister, whose environment holds
    // this debounce.
    var debounce: SidebarWidthDebounce {
        SidebarWidthDebounce { [weak self] write in
            guard let self else { return {} }
            scheduled += 1
            let id = scheduled
            pending[id] = write
            return { [weak self] in self?.pending[id] = nil }
        }
    }

    /// Runs the still-pending writes in the order they were scheduled.
    func elapse() {
        for id in pending.keys.sorted() {
            pending.removeValue(forKey: id)?()
        }
    }
}

/// Check the layout after UIKit's commit observers have run. The timeout
/// bounds a missing condition while allowing delayed layout to reach it.
@MainActor
func awaitCommittedLayout(_ description: String, until matches: @escaping @MainActor () -> Bool) async throws {
    let ready = XCTestExpectation(description: description)
    let observer = CFRunLoopObserverCreateWithHandler(
        kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max
    ) { observer, _ in
        MainActor.assumeIsolated {
            guard matches() else { return }
            CFRunLoopObserverInvalidate(observer)
            ready.fulfill()
        }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    defer { CFRunLoopObserverInvalidate(observer) }
    let result = await XCTWaiter.fulfillment(of: [ready], timeout: TimeInterval(layoutObservationTimeout))
    try #require(result == .completed && matches(), "\(description)")
}

/// Sample after UIKit's ordinary commit observers. Keep a synchronous counter
/// in the host, since an observer cannot interrupt a commit that never finishes.
@MainActor
func observeNaturalLayouts(passes: @escaping @MainActor () -> Int) async throws -> [Int] {
    let sampler = LayoutFrameSampler(passes: passes)
    sampler.start()
    defer { sampler.stop() }
    let result = await XCTWaiter.fulfillment(of: [sampler.finished], timeout: 10)
    try #require(result == .completed)
    return sampler.counts
}

@MainActor
private final class LayoutFrameSampler: NSObject {
    let finished = XCTestExpectation(description: "Twelve rendered layout frames")
    var counts: [Int] = []
    private let passes: @MainActor () -> Int
    private var sampleDue = false
    private var displayLink: CADisplayLink?
    private var observer: CFRunLoopObserver?
    private var firstSampleAt: ContinuousClock.Instant?

    init(passes: @escaping @MainActor () -> Int) { self.passes = passes }

    func start() {
        observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault,
            CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        displayLink = CADisplayLink(target: self, selector: #selector(frame))
        displayLink?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
        displayLink?.add(to: .main, forMode: .common)
    }

    @objc private func frame() { sampleDue = true }

    private func sample() {
        guard sampleDue else { return }
        sampleDue = false
        let now = ContinuousClock.now
        if firstSampleAt == nil { firstSampleAt = now }
        counts.append(passes())
        // Include the initial 250ms sidebar-width persistence debounce. Frame
        // rate is a hint, so check elapsed observation too. The synchronous
        // host counter, rather than this observation interval, detects storms.
        if counts.count >= 12, let firstSampleAt,
           firstSampleAt.duration(to: now) >= .milliseconds(300) {
            stop()
            finished.fulfill()
        }
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        if let observer { CFRunLoopObserverInvalidate(observer) }
        observer = nil
    }
}
#endif
