#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import LocalAuthentication
import SwiftUI
import Testing
import UIKit
import UserNotifications
@testable import GrafttyMobileKit

/// Hosts the real RootView and drives the transitions a first run goes through.
@MainActor
@Suite("First run", .serialized, .timeLimit(.minutes(2)))
struct FirstRunTests {
    final class ManualClock: GrafttyMobileKit.Clock, @unchecked Sendable {
        var now = Date(timeIntervalSince1970: 1_000)
        func sleep(for duration: TimeInterval) async throws {}
    }

    final class Authenticator: BiometricAuthenticator, @unchecked Sendable {
        var error: Error?
        var prompts = 0
        var deviceHasPasscode = true
        init(error: Error? = LAError(.userCancel)) { self.error = error }
        func authenticate(reason: String) async -> Result<Void, Error> {
            prompts += 1
            return error.map { .failure($0) } ?? .success(())
        }
    }

    @Observable
    final class Scene { var phase = ScenePhase.active }

    struct Content: View {
        let scene: Scene
        let root: RootView
        var body: some View { root.environment(\.scenePhase, scene.phase) }
    }

    /// One launch of the app over a saved-host file that outlives it.
    @MainActor
    final class Launch {
        let store: HostStore
        let gate: BiometricGate
        let auth: Authenticator
        let clock = ManualClock()
        let scene = Scene()
        let notifications: MobileAgentNotifications
        let appState: MobileAppModel
        let window: UIWindow
        private let suite = "first-run-\(UUID())"
        private let defaults: UserDefaults

        init(_ url: URL, auth: Authenticator = Authenticator(), sizeClass: UserInterfaceSizeClass = .compact,
             seed: @MainActor (MobileAppModel) -> Void = { _ in }) throws {
            self.auth = auth
            store = HostStore(storeURL: url)
            gate = BiometricGate(clock: clock, authenticator: auth)
            defaults = try #require(UserDefaults(suiteName: suite))
            appState = MobileAppModel(defaults: defaults)
            seed(appState)
            let count = Counter()
            notifications = MobileAgentNotifications(defaults: defaults, askSystem: { count.value += 1 })
            let windowScene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            window = UIWindow(windowScene: windowScene)
            counter = count
            if sizeClass == .regular {
                // UIKit collapses the split view unless its own traits are regular too.
                window.frame = CGRect(x: 0, y: 0, width: 1180, height: 820)
                window.traitOverrides.horizontalSizeClass = .regular
            }
            let root = RootView(hostStore: store, gate: gate, notifications: notifications,
                appState: appState,
                notificationIO: .init(fetch: { _ in [] }, reopen: { _, _ in }))
            window.rootViewController = UIHostingController(rootView: Content(scene: scene, root: root)
                .environment(\.horizontalSizeClass, sizeClass)
                .environment(\.accessibilityEnabled, true)
                .defaultAppStorage(defaults))
            window.makeKeyAndVisible()
        }

        final class Counter { var value = 0 }
        private let counter: Counter
        var asks: Int { counter.value }

        func end() {
            window.isHidden = true
            window.rootViewController = nil
            defaults.removePersistentDomain(forName: suite)
        }

        /// The window that covers sheets while locked.
        var cover: UIWindow? {
            window.windowScene?.windows.first { !$0.isHidden && $0.windowLevel > .alert }
        }
        var alert: UIAlertController? { window.rootViewController?.presentedViewController as? UIAlertController }

        func labels() -> [String] {
            var found: [String] = [], pending: [NSObject] = [window], seen: Set<ObjectIdentifier> = []
            while let object = pending.popLast(), seen.count < 8192 {
                guard seen.insert(ObjectIdentifier(object)).inserted else { continue }
                if let label = object.accessibilityLabel { found.append(label) }
                if let view = object as? UIView { pending.append(contentsOf: view.subviews) }
                pending.append(contentsOf: (object.accessibilityElements ?? []).compactMap { $0 as? NSObject })
                let count = object.accessibilityElementCount()
                if count > 0, count != NSNotFound {
                    for index in 0..<min(count, 512) {
                        if let child = object.accessibilityElement(at: index) as? NSObject { pending.append(child) }
                    }
                }
            }
            return found
        }

        func png() throws -> Data {
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }
            return try #require(image.pngData())
        }

        func shows(_ text: String) -> Bool { labels().contains { $0.contains(text) } }

        func wait(_ what: Comment, until ready: () -> Bool) async throws {
            for _ in 0..<150 {
                window.layoutIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            Issue.record("Timed out: \(what). Labels: \(labels())")
            throw CancellationError()
        }

        /// Long enough for the root's queued lifecycle work to have run.
        func settle() async throws {
            for _ in 0..<15 {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func leave(for seconds: TimeInterval) async throws {
            scene.phase = .background
            try await settle()
            clock.now += seconds
            scene.phase = .active
            try await settle()
        }
    }

    private let locked = "Graftty is locked"
    private let pairStep = "Pair your Mac"

    private func withStorage(_ body: (URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("first-run-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try await body(directory.appendingPathComponent("hosts.json"))
    }

    private func mac(_ label: String = "Studio") -> Host {
        Host(label: label, baseURL: URL(string: "https://\(UUID()).invalid")!, remoteDeviceID: .generate())
    }

    @Test("@spec IOS-3.1: While at least one host is saved or the saved hosts cannot be read, the application shall on cold launch display a full-screen lock overlay until device owner authentication succeeds, and shall show no saved host names, session names, or terminal contents while locked. While no host is saved, the application shall open without a lock overlay or an authentication prompt.",
          arguments: ["saved", "malformed", "unreadable"])
    func launchLocksOverStoredHosts(_ storage: String) async throws {
        try await withStorage { url in
            switch storage {
            case "saved": try HostStore(storeURL: url).add(mac())
            case "malformed":
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("{".utf8).write(to: url)
            // Reading a directory as a file fails without being missing.
            default: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            }
            let app = try Launch(url)
            defer { app.end() }
            try await app.wait("authentication prompt") { app.auth.prompts == 1 }
            try await app.settle()
            #expect(app.gate.state == .locked)
            #expect(app.shows(locked))
            #expect(!app.labels().contains("Studio"))
            #expect(app.asks == 0)

            app.auth.error = nil
            await app.gate.authenticate()
            #expect(app.gate.state == .unlocked)
            try await app.wait("lock to clear") { !app.shows(locked) }
        }
    }

    /// The lock overlay looks its logo up in the main bundle, which here is the test host.
    @Test func testHostBundlesTheLockLogo() {
        #expect(UIImage(named: "GrafttyLogo", in: .main, compatibleWith: nil) != nil)
    }

    @Test("@spec IOS-2.7: While no host is saved, the application shall start with a Pair your Mac step that says how to pair and offers its button, and shall hide the notification relay, GitHub sign-in, and Apple Watch settings unless they are already in use.",
          arguments: [UserInterfaceSizeClass.compact, .regular])
    func firstLaunchStartsWithPairing(_ sizeClass: UserInterfaceSizeClass) async throws {
        try await withStorage { url in
            let app = try Launch(url, sizeClass: sizeClass)
            defer { app.end() }
            try await app.wait("pairing step") { app.shows(pairStep) && app.shows("Settings → Devices") }
            try await app.settle()
            #expect(app.gate.state == .unlocked)
            #expect(!app.shows(locked))
            #expect(app.cover == nil)
            #expect(app.auth.prompts == 0)
            #expect(app.asks == 0)
            Attachment.record(try app.png(), named: "first-run-\(sizeClass).png")
            for setting in ["Attention notifications", "Sign in with GitHub", "Apple Watch"] { #expect(!app.shows(setting)) }

            try app.store.add(mac())
            try await app.wait("the pairing step to end") { !app.shows(pairStep) }
        }
    }

    @Test("@spec NOTIF-1.37: When the mobile application is unlocked with a paired host, it shall ask for notification permission, and shall not ask before the first pairing succeeds.")
    func permissionFollowsFirstPairing() async throws {
        try await withStorage { url in
            let app = try Launch(url)
            defer { app.end() }
            try await app.wait("pairing step") { app.shows(pairStep) }
            // A saved address is not a pairing.
            let manual = Host(label: "Manual", baseURL: URL(string: "https://manual.invalid")!)
            try app.store.add(manual)
            try await app.settle()
            #expect(app.asks == 0)
            try app.store.add(mac())
            try await app.wait("permission request") { app.asks == 1 }
            try app.store.add(mac("Laptop"))
            try await app.settle()
            #expect(app.asks == 1)
        }
    }

    @Test("@spec IOS-3.9: When the first host is paired, the application shall keep the current visit open and shall lock on the next cold launch and after the background timeout.")
    func firstPairingArmsTheLock() async throws {
        try await withStorage { url in
            let app = try Launch(url)
            try await app.wait("pairing step") { app.shows(pairStep) }
            // Time away before pairing does not count toward the lock.
            try await app.leave(for: 600)
            #expect(app.gate.state == .unlocked)
            #expect(app.auth.prompts == 0)
            try app.store.add(mac())
            try await app.settle()
            #expect(app.gate.state == .unlocked)
            try await app.leave(for: 60)
            #expect(app.gate.state == .unlocked)
            try await app.leave(for: 300)
            try await app.wait("lock after the timeout") {
                app.gate.state == .locked && app.auth.prompts == 1 && app.shows(locked)
            }
            app.end()

            let relaunched = try Launch(url)
            defer { relaunched.end() }
            try await relaunched.wait("authentication prompt") { relaunched.auth.prompts == 1 }
            #expect(relaunched.gate.state == .locked)
        }
    }

    @Test("@spec IOS-3.10: When the last saved host is removed, the application shall return to the pairing step and stop locking until a host is saved again. The application shall then show no names kept from the removed host.",
          arguments: [UserInterfaceSizeClass.compact, .regular])
    func removingTheLastHostDisarmsTheLock(_ sizeClass: UserInterfaceSizeClass) async throws {
        try await withStorage { url in
            let host = try HostStore(storeURL: url).add(mac())
            let visited = WorktreePanes(path: "/secret-worktree", displayName: "secret-worktree", repoDisplayName: "secret-repo",
                displayBranch: "secret-branch", state: .running, isMainCheckout: false, prBadge: nil, stats: nil,
                attentionText: nil, layout: .leaf(sessionName: "secret-session", title: "secret-title",
                    attentionText: nil, isBusy: false, attentionSource: nil))
            @MainActor func visit(_ state: MobileAppModel) {
                state.recentPanes.record(hostID: host.id, hostLabel: host.label, worktree: visited, sessionName: "secret-session")
            }
            @MainActor func showsNoLeftovers(_ app: Launch) -> Bool {
                !app.appState.recentPanes.entries.isEmpty && !app.shows("secret") && !app.shows(host.label)
            }
            let app = try Launch(url, auth: Authenticator(error: nil), sizeClass: sizeClass, seed: visit)
            try await app.wait("unlock") { app.gate.state == .unlocked && app.store.hasLoaded }
            try app.store.delete(host.id)
            try await app.wait("pairing step") { app.shows(pairStep) }
            try await app.settle()
            #expect(showsNoLeftovers(app))
            app.auth.error = LAError(.userCancel)
            try await app.leave(for: 600)
            #expect(app.gate.state == .unlocked)
            #expect(app.auth.prompts == 1)
            try app.store.add(mac())
            try await app.leave(for: 600)
            try await app.wait("lock after the timeout") { app.gate.state == .locked && app.auth.prompts == 2 }
            try app.store.deleteAll()
            app.end()

            let relaunched = try Launch(url, sizeClass: sizeClass, seed: visit)
            defer { relaunched.end() }
            try await relaunched.wait("pairing step") { relaunched.shows(pairStep) }
            #expect(showsNoLeftovers(relaunched))
            #expect(relaunched.auth.prompts == 0)
        }
    }

    @Test("@spec IOS-3.11: When a notification opens the application while it is locked, the application shall hold the notification until authentication succeeds. If its host is no longer saved, then the application shall say so.")
    func notificationWaitsForTheLock() async throws {
        func tap(_ app: Launch) {
            let route = MobileStopNotificationRoute(hostID: UUID(), worktreePath: "/work", worktreeID: nil,
                                                    originDeviceID: nil, paneID: nil)
            app.notifications.open(MobileAgentNotifications.request(for: .init(identifier: "tap", pushDelivery: nil,
                timestamp: Date(), title: "Agent", subtitle: "", body: "", route: route)))
        }
        let removed = "The host for this notification is no longer paired."
        try await withStorage { url in
            let app = try Launch(url)
            tap(app)
            try await app.wait("the notification to be handled") { app.notifications.pendingRoute == nil }
            try await app.wait("missing-host message") { app.alert?.message == removed }
            #expect(app.gate.state == .unlocked)
            app.end()

            try HostStore(storeURL: url).add(mac())
            let saved = try Launch(url)
            defer { saved.end() }
            tap(saved)
            try await saved.wait("authentication prompt") { saved.auth.prompts == 1 }
            try await saved.settle()
            #expect(saved.notifications.pendingRoute != nil)
            #expect(saved.alert == nil)
            saved.auth.error = nil
            await saved.gate.authenticate()
            try await saved.wait("the held notification to open") { saved.notifications.pendingRoute == nil }
        }
    }

    @Test("@spec IOS-3.12: If the device has no passcode, then the application shall stay locked over saved hosts, say that a passcode is needed, and authenticate again when the user returns from setting one. While no host is saved, the pairing step shall warn that a passcode is needed.")
    func missingPasscodeIsExplained() async throws {
        try await withStorage { url in
            try HostStore(storeURL: url).add(mac())
            let app = try Launch(url, auth: Authenticator(error: LAError(.passcodeNotSet)))
            defer { app.end() }
            try await app.wait("passcode explanation") { app.shows("Set a passcode") }
            #expect(app.gate.state == .locked)
            app.auth.error = nil
            try await app.leave(for: 5)
            try await app.wait("unlock on return") { app.gate.state == .unlocked }
            try await app.wait("lock to clear") { !app.shows("Set a passcode") }
        }
        try await withStorage { url in
            let auth = Authenticator()
            auth.deviceHasPasscode = false
            let app = try Launch(url, auth: auth)
            defer { app.end() }
            try await app.wait("passcode warning") { app.shows(pairStep) && app.shows("Set a passcode") }
            auth.deviceHasPasscode = true
            try await app.leave(for: 5)
            try await app.wait("warning to clear") { !app.shows("Set a passcode") }
        }
    }

    @Test("@spec IOS-3.13: While the application is locked, the lock overlay shall cover sheets and alerts that were already presented.")
    func lockCoversPresentedSheets() async throws {
        try await withStorage { url in
            try HostStore(storeURL: url).add(mac())
            let app = try Launch(url, auth: Authenticator(error: nil))
            defer { app.end() }
            try await app.wait("unlock") { app.gate.state == .unlocked && app.store.hasLoaded }
            let sheet = UIViewController()
            sheet.view.backgroundColor = .systemBackground
            app.window.rootViewController?.present(sheet, animated: false)
            try await app.wait("sheet") { sheet.view.window != nil }
            app.auth.error = LAError(.userCancel)
            try await app.leave(for: 600)
            try await app.wait("cover") { app.gate.state == .locked && app.cover != nil }
            let cover = try #require(app.cover)
            #expect(cover.isKeyWindow)
            #expect(cover.frame == app.window.frame)
            #expect(!sheet.view.isDescendant(of: cover))

            app.auth.error = nil
            await app.gate.authenticate()
            try await app.wait("the cover to go") { app.cover == nil }
            #expect(app.window.isKeyWindow)
            #expect(sheet.view.window != nil)
        }
    }
}
#endif
