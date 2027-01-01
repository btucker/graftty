import Foundation
import Testing
@testable import GrafttyKit
@testable import Graftty

/// A one-shot gate. Deliberately ignores cancellation so tests can release an
/// obsolete dependency after a newer desired state has already taken effect.
final class WebLifecycleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isOpen: Bool { lock.withLock { opened } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock {
                if opened { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock {
            opened = true
            defer { waiters.removeAll() }
            return waiters
        }
        for waiter in pending { waiter.resume() }
    }
}

@Suite("@spec WEB-1.19: When Web Access is disabled or reconfigured during bring-up or shutdown, the application shall cancel obsolete work, await its listener cleanup before replacement startup, and publish only the latest settings generation.")
@MainActor
struct WebServerControllerLifecycleTests {
    private func certificate() throws -> (cert: Data, key: Data) {
        let fixtures = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("GrafttyKitTests/Web/Fixtures")
        return (
            try Data(contentsOf: fixtures.appendingPathComponent("test-tls-cert.pem")),
            try Data(contentsOf: fixtures.appendingPathComponent("test-tls-key.pem"))
        )
    }

    @Test func rapidToggleDuringCertificateFetchDiscardsObsoleteSuccess() async throws {
        let suite = "WebCertToggle-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        settings.port = 0
        let entered = WebLifecycleGate()
        let release = WebLifecycleGate()
        let pair = try certificate()
        var starts = 0
        let controller = WebServerController(
            settings: settings,
            zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ["127.0.0.1"], dnsName: "host.ts.net"))
            },
            fetchCertificate: { _, _ in
                entered.open()
                await release.wait()
                return pair
            },
            startServer: { server in starts += 1; try await server.startAsync() }
        )
        defer { release.open(); controller.stop() }
        await entered.wait()
        #expect(controller.status == .provisioningCert)
        let oldAttempt = controller.reconcileTaskForTests
        settings.isEnabled = false
        controller.reconcileForTests()
        #expect(controller.status == .stopped)
        settings.isEnabled = true
        controller.reconcileForTests()
        let freshAttempt = controller.reconcileTaskForTests
        release.open()
        await oldAttempt?.value
        await freshAttempt?.value
        #expect(starts == 1)
        #expect(controller.serverHostname == "host.ts.net")
        controller.stop()
        await controller.cleanupTaskForTests?.value
    }

    @Test func obsoleteBindClosesBeforeReplacementAndStopReturnsWhileCleanupIsPending() async throws {
        let suite = "WebBindToggle-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        settings.port = 0
        let binding = WebLifecycleGate()
        let releaseBind = WebLifecycleGate()
        let stopping = WebLifecycleGate()
        let releaseStop = WebLifecycleGate()
        let pair = try certificate()
        var starts = 0
        var stops = 0
        let controller = WebServerController(
            settings: settings,
            zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ["127.0.0.1"], dnsName: "host.ts.net"))
            },
            fetchCertificate: { _, _ in pair },
            startServer: { server in
                starts += 1
                binding.open()
                await releaseBind.wait()
                // Model a dependency that returns success despite cancellation.
                try server.start()
            },
            stopServer: { server in
                stops += 1
                stopping.open()
                await releaseStop.wait()
                await server.stopAsync()
            }
        )
        defer { releaseBind.open(); releaseStop.open(); controller.stop() }
        await binding.wait()
        controller.stop()
        #expect(controller.status == .stopped)
        #expect(controller.serverHostname == nil)
        settings.isEnabled = false
        controller.reconcileForTests()
        settings.isEnabled = true
        controller.reconcileForTests()
        let replacement = controller.reconcileTaskForTests
        releaseBind.open()
        await stopping.wait()
        #expect(starts == 1, "replacement started before obsolete listener cleanup")
        #expect(controller.serverHostname == nil, "obsolete bind published its hostname")
        releaseStop.open()
        await replacement?.value
        #expect(starts == 2)
        #expect(stops == 1)
        #expect(controller.serverHostname == "host.ts.net")
        controller.stop()
        await controller.cleanupTaskForTests?.value
        #expect(stops == 2)
    }

    @Test func providerChangeDuringBindRebuildsTheCapturedConfiguration() async throws {
        let suite = "WebProviderBind-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        settings.port = 0
        let binding = WebLifecycleGate()
        let release = WebLifecycleGate()
        let providerUsed = WebLifecycleGate()
        let pair = try certificate()
        var starts = 0
        let controller = WebServerController(
            settings: settings,
            zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ["127.0.0.1"], dnsName: "host.ts.net"))
            },
            fetchCertificate: { _, _ in pair },
            startServer: { server in
                starts += 1
                binding.open()
                await release.wait()
                _ = await server.config.reposProvider()
                try await server.startAsync()
            }
        )
        defer { release.open(); controller.stop() }
        await binding.wait()
        controller.setReposProvider { providerUsed.open(); return [] }
        release.open()
        await controller.reconcileTaskForTests?.value
        #expect(starts == 2, "provider injection left the pending bind on its old configuration")
        #expect(providerUsed.isOpen)
        controller.stop()
        await controller.cleanupTaskForTests?.value
    }

    @Test func applicationShutdownRejectsSettingsChangesWhileCleanupIsPending() async throws {
        let suite = "WebQuitSettings-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        settings.port = 0
        let stopping = WebLifecycleGate()
        let release = WebLifecycleGate()
        let pair = try certificate()
        var starts = 0
        let controller = WebServerController(
            settings: settings,
            zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ["127.0.0.1"], dnsName: "host.ts.net"))
            },
            fetchCertificate: { _, _ in pair },
            startServer: { server in starts += 1; try await server.startAsync() },
            stopServer: { server in
                stopping.open()
                await release.wait()
                await server.stopAsync()
            }
        )
        defer { release.open(); controller.stop() }
        await controller.reconcileTaskForTests?.value
        let shutdown = Task { await controller.shutdown() }
        await stopping.wait()
        settings.isEnabled = false
        controller.reconcileForTests()
        settings.isEnabled = true
        settings.port += 1
        controller.reconcileForTests()
        #expect(controller.reconcileTaskForTests == nil)
        #expect(controller.status == .stopped)
        #expect(starts == 1)
        release.open()
        await shutdown.value
        #expect(controller.serverHostname == nil)
    }

    @Test("@spec WEB-2.14: When Web Access stops or is reconfigured, the application shall invalidate pending invites and end browser sessions.")
    func retireInvites() async throws {
        let suite = "BrowserApproval-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        settings.port = 0
        let pair = try certificate()
        let controller = WebServerController(
            settings: settings, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ["127.0.0.1"], dnsName: "localhost"))
            }, fetchCertificate: { _, _ in pair })
        await controller.reconcileTaskForTests?.value
        let gate = try #require(controller.endpoints.first?.approval)
        _ = gate.invite()
        #expect(gate.isInviting)
        settings.isEnabled = false
        controller.reconcileForTests()
        #expect(controller.endpoints.isEmpty)
        #expect(!gate.isInviting)
        await controller.cleanupTaskForTests?.value
    }

    @Test("@spec WEB-1.1: When Web Access is enabled, the application shall bind only selected local and Tailscale addresses on the configured port, defaulting to Tailscale alone before the first selection.")
    func addressSelection() async throws {
        let suite = "WebSelection-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.isEnabled = true
        let pair = try certificate()
        let ips = ["100.64.0.2", "fd7a:115c:a1e0::2"]
        var bindings: [[String]] = []
        let controller = WebServerController(
            settings: settings, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: URL(fileURLWithPath: "/tmp"),
            fetchTailscaleStatus: {
                (TailscaleLocalAPI(socketPath: "/unused"), .init(loginName: "owner", tailscaleIPs: ips, dnsName: "host.ts.net"))
            }, fetchCertificate: { _, _ in pair }, startServer: { server in
                bindings.append(server.bindAddresses)
                throw CancellationError()
            })
        await controller.reconcileTaskForTests?.value
        #expect(bindings == [ips])
        settings.selection = [ips[1]]
        controller.reconcileForTests()
        await controller.reconcileTaskForTests?.value
        #expect(bindings == [ips, [ips[1]]])
        settings.selection = []
        controller.reconcileForTests()
        await controller.reconcileTaskForTests?.value
        #expect(bindings == [ips, [ips[1]]])
        #expect(controller.status == .stopped)
        await controller.shutdown()
    }

    @Test("@spec WEB-1.12: While Web Access is listening, the application shall offer a clickable HTTPS link, Copy URL and Pair Browser for each active endpoint.")
    func endpointLinks() throws {
        let suite = "WebLinks-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        for host in ["host.ts.net", "::1", "192.168.1.1"] {
            let url = WebURLComposer.baseURL(host: host, port: 8799)
            let gate = WebBrowserApproval(registry: .init(store: store), origin: url) { _ in false }
            let endpoint = WebServerController.Endpoint(host: host, port: 8799, approval: gate, rootDER: nil, expiry: nil)
            #expect(URL(string: endpoint.id)?.scheme == "https")
            #expect(endpoint.id == url)
            #expect(!gate.isInviting)
            let invitation = endpoint.invitationLink()
            #expect(invitation.hasPrefix(url + "#pair="))
            #expect(gate.isInviting)
            #expect(endpoint.id == url)
        }
    }

    @Test("@spec WEB-1.23: When only a local address is selected, the application shall serve HTTPS on that address independently of Tailscale.")
    func independentLAN() async throws {
        let suite = "WebLocal-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.port = 0
        settings.selection = ["127.0.0.1"]
        settings.isEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let controller = WebServerController(
            settings: settings, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: directory,
            identityDirectory: directory,
            fetchTailscaleStatus: { Issue.record("unexpected Tailscale probe"); throw CancellationError() },
            startServer: { server in
                try await server.startAsync()
                let gate = try #require(server.browserApproval)
                #expect(gate.origin == nil)
            })
        await controller.localTask?.value
        let endpoint = try #require(controller.endpoints.first)
        #expect(endpoint.host == "127.0.0.1")
        #expect(endpoint.port > 0)
        #expect(endpoint.approval.origin == endpoint.id)
        #expect(endpoint.rootDER != nil)
        await controller.shutdown()
        #expect(controller.endpoints.isEmpty)
    }

    @Test("@spec WEB-1.3: If Tailscale is unavailable, then the application shall keep selected LAN listeners independent of Tailscale startup failures.")
    func mixedSelection() async throws {
        let suite = "WebMixed-\(UUID())"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let settings = WebAccessSettings(store: store)
        settings.port = 0
        settings.selection = ["127.0.0.1", "100.64.0.1"]
        settings.isEnabled = true
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ticks = AsyncStream<Void>.makeStream()
        defer { ticks.continuation.finish() }
        let controller = WebServerController(
            settings: settings, zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: directory,
            identityDirectory: directory,
            fetchTailscaleStatus: { throw TailscaleLocalAPI.Error.socketUnreachable },
            retrySleep: { _ in
                var iterator = ticks.stream.makeAsyncIterator()
                guard await iterator.next() != nil else { throw CancellationError() }
            })
        await controller.reconcileTaskForTests?.value
        await controller.localTask?.value
        let gate = try #require(controller.endpoints.first?.approval)
        _ = gate.invite()
        let retry = try #require(controller.retryTaskForTests)
        ticks.continuation.yield(())
        await retry.value
        await controller.reconcileTaskForTests?.value
        #expect(controller.status == .tailscaleUnavailable)
        #expect(controller.endpoints.first?.approval === gate)
        #expect(gate.isInviting)
        await controller.shutdown()
        #expect(!gate.isInviting)
    }

    @Test("@spec WEB-2.15: While authenticated WebSockets are connected, the Mac shall show Tailscale or LAN Web activity in the window header until the last corresponding socket closes.")
    func breadcrumbReflectsLiveConnectionsOnly() {
        typealias Activity = WebServerController.Activity
        #expect(Activity(enabled: false, privateWeb: true, lan: true) == nil)
        #expect(Activity(enabled: true, privateWeb: false, lan: false) == nil)
        #expect(Activity(enabled: true, privateWeb: true, lan: false) == .privateWeb)
        #expect(Activity(enabled: true, privateWeb: false, lan: true) == .lan)
        #expect(Activity(enabled: true, privateWeb: true, lan: true) == .both)
    }
}

struct WebAddressTests {
    @Test("@spec WEB-1.24: While listing local Web Access addresses, the application shall exclude wildcard, public and scoped link-local addresses and distinguish Tailscale from LAN.")
    func networks() {
        for ip in ["10.2.3.4", "192.168.1.1", "172.31.2.3", "127.0.0.1", "::1", "fd00::123"] {
            #expect(WebAddress.network(ip) == .local)
        }
        for ip in ["100.64.0.1", "100.127.2.3", "fd7a:115c:a1e0::1"] {
            #expect(WebAddress.network(ip) == .tailscale)
        }
        for ip in ["0.0.0.0", "::", "fe80::1%en0", "8.8.8.8", "172.32.1.2", "bad"] {
            #expect(WebAddress.network(ip) == nil)
        }
    }
}
