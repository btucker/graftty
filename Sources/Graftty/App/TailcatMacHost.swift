import AppKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyTailcat
import Network

@MainActor
final class TailcatMacHost {
    /// Same account and JSON shape as the listener entry saved before the
    /// listener moved into GrafttyTailcat, so a Mac keeps its address.
    private struct KeychainListenerStore: TailcatListenerStateStore {
        let account: String
        func load() throws -> TailcatListenerState? { try TailcatCredentials.load(TailcatListenerState.self, account: account) }
        func save(_ state: TailcatListenerState) throws { try TailcatCredentials.save(state, account: account) }
    }

    typealias ListenerRunner = @Sendable (
        _ store: any TailcatListenerStateStore,
        _ port: UInt16,
        _ accept: @escaping TailcatSSHListener.Accept,
        _ onReady: @escaping @Sendable (TailcatEndpoint) async -> Void
    ) async throws -> Void

    typealias Sleep = @Sendable (Duration) async throws -> Void

    private struct Configuration {
        let makeServer: @Sendable () async -> DirectSSHHostServer
        let store: any TailcatListenerStateStore
        let identityProvider: (@Sendable () -> LinuxHostIdentity?)?
    }

    let inviteBook: RunnerInviteBook
    private let initialRetryDelay: Duration
    private let maxRetryDelay: Duration
    private let runListener: ListenerRunner
    private let sleep: Sleep
    private let observeSystemEvents: Bool

    private var task: Task<Void, Never>?
    /// True only while the loop sleeps between failed attempts.
    private var isWaitingToRetry = false
    private var wakeObserver: NSObjectProtocol?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSatisfied: Bool?
    private var configuration: Configuration?
    private var generation = UUID()
    private(set) var endpoint: TailcatEndpoint?
    /// Why the Tailcat host never started, shown where the user asks for an invite.
    private(set) var startupFailure: StartupFailure?

    struct StartupFailure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    init(
        inviteBook: RunnerInviteBook = RunnerInviteBook(),
        initialRetryDelay: Duration = .seconds(2),
        maxRetryDelay: Duration = .seconds(60),
        runListener: ListenerRunner? = nil,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        observeSystemEvents: Bool = true
    ) {
        self.inviteBook = inviteBook
        self.initialRetryDelay = initialRetryDelay
        self.maxRetryDelay = maxRetryDelay
        self.runListener = runListener ?? { store, port, accept, onReady in
            let listener = TailcatSSHListener(store: store, port: port, accept: accept)
            try await listener.run(onReady: onReady)
        }
        self.sleep = sleep
        self.observeSystemEvents = observeSystemEvents
    }

    func start(
        makeServer: @escaping @Sendable () async -> DirectSSHHostServer,
        fingerprint: RemoteIdentityFingerprint,
        identityProvider: (@Sendable () -> LinuxHostIdentity?)? = nil
    ) {
        start(
            makeServer: makeServer,
            store: KeychainListenerStore(account: "listener-" + fingerprint.display),
            identityProvider: identityProvider
        )
    }

    func start(
        makeServer: @escaping @Sendable () async -> DirectSSHHostServer,
        store: any TailcatListenerStateStore,
        identityProvider: (@Sendable () -> LinuxHostIdentity?)? = nil
    ) {
        stop()
        startupFailure = nil
        configuration = Configuration(
            makeServer: makeServer,
            store: store,
            identityProvider: identityProvider
        )
        if observeSystemEvents {
            installSystemObservers()
        }
        launchLoop()
    }

    func stop() {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
        wakeObserver = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathSatisfied = nil
        configuration = nil
        retireLoop()
    }

    func recordStartupFailure(_ message: String) {
        startupFailure = StartupFailure(message: message)
    }

    /// Cancels any active listener or backoff wait and starts a fresh listener immediately.
    func restart() {
        guard configuration != nil else { return }
        retireLoop()
        launchLoop()
    }

    private func retireLoop() {
        generation = UUID()
        endpoint = nil
        isWaitingToRetry = false
        task?.cancel()
        task = nil
    }

    /// Triggered after macOS wakes from sleep so the Tailcat/DERP socket re-registers immediately.
    func handleSystemWake() {
        restart()
    }

    /// Triggered when network reachability changes; recovers immediately when connectivity returns
    /// or when the listener is waiting to retry after a failure. The monitor reports the current
    /// path as soon as it starts, so a satisfied report never cancels a listener still coming up.
    func handleNetworkPathSatisfied(_ satisfied: Bool) {
        let previous = lastPathSatisfied
        lastPathSatisfied = satisfied
        guard configuration != nil, satisfied else { return }
        if previous == false || isWaitingToRetry {
            restart()
        }
    }

    /// Issues a one-time Tailcat invite for this Mac host, or nil until Tailcat is listening.
    func makeInvite(lifetime: TimeInterval = 3600) -> HostInvite? {
        guard let endpoint,
              let identity = configuration?.identityProvider?() else { return nil }
        let issued = inviteBook.issue(lifetime: lifetime)
        return HostInvite(
            identity: identity,
            endpoint: endpoint,
            secret: issued.secret,
            expiresAt: issued.expiresAt,
            hostKind: .mac
        )
    }

    /// Trusts an enrolling peer that redeems an unexpired invite secret once.
    /// Never replaces the key of an already-trusted device ID.
    nonisolated static func inviteEnrollment(
        book: RunnerInviteBook,
        trustedPeerStore: TrustedPeerStore
    ) -> InviteEnrollment {
        { token, key in
            let request = LinuxHostTrustRequest(
                deviceID: token.deviceID,
                displayName: token.displayName,
                publicKey: key.rawRepresentation.base64EncodedString()
            )
            guard (try? request.validate()) != nil, book.redeem(token.secret) else { return nil }
            let id = RemoteDeviceID(value: token.deviceID)
            let existing = try? trustedPeerStore.get(id: id)
            let capabilities = existing?.capabilities ?? .defaultsAfterPairing
            let peer = TrustedPeer(
                id: id,
                kind: token.effectiveDeviceKind,
                publicKey: key,
                displayName: token.displayName,
                capabilities: capabilities,
                pairedAt: existing?.pairedAt ?? Date(),
                lastSeenAt: existing?.lastSeenAt
            )
            do {
                try trustedPeerStore.enrollWithoutReplacingIdentity(peer)
            } catch {
                return nil
            }
            return try? trustedPeerStore.get(id: id)
        }
    }

    private func installSystemObservers() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleSystemWake() }
        }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in self?.handleNetworkPathSatisfied(satisfied) }
        }
        monitor.start(queue: DispatchQueue(label: "com.graftty.tailcat-mac-host.path"))
        pathMonitor = monitor
    }

    private func launchLoop() {
        guard let configuration else { return }
        let generation = UUID()
        self.generation = generation
        let makeServer = configuration.makeServer
        let store = configuration.store
        let runListener = self.runListener
        let sleep = self.sleep
        let initialDelay = self.initialRetryDelay
        let maxDelay = self.maxRetryDelay

        let publishEndpoint: @Sendable (TailcatEndpoint) async -> Void = { [weak self] endpoint in
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return }
                self.endpoint = endpoint
            }
        }
        let markStoppedAndCheckReady: @Sendable () async -> Bool = { [weak self] in
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return false }
                let wasReady = self.endpoint != nil
                self.endpoint = nil
                return wasReady
            }
        }
        let setWaitingToRetry: @Sendable (Bool) async -> Bool = { [weak self] waiting in
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return false }
                self.isWaitingToRetry = waiting
                return true
            }
        }
        let finalizeLoop: @Sendable () async -> Void = { [weak self] in
            await MainActor.run { [weak self] in
                guard let self, self.generation == generation else { return }
                self.endpoint = nil
                self.isWaitingToRetry = false
                self.task = nil
            }
        }

        task = Task {
            var delay = initialDelay
            while !Task.isCancelled {
                let ssh = await makeServer()
                do {
                    try await runListener(
                        store,
                        UInt16(DirectSSHHostServer.defaultPort),
                        { file in
                            let closed = try await ssh.accept(input: file, output: file)
                            return { _ = try? await closed.get() }
                        },
                        publishEndpoint
                    )
                } catch {
                    if !Task.isCancelled {
                        NSLog("[Graftty] Tailcat listener unavailable; retrying")
                    }
                }
                await ssh.close()
                let cameUp = await markStoppedAndCheckReady()
                if cameUp { delay = initialDelay }
                guard !Task.isCancelled else { break }
                guard await setWaitingToRetry(true) else { break }
                do {
                    try await sleep(delay)
                } catch {
                    break
                }
                guard await setWaitingToRetry(false) else { break }
                delay = min(delay * 2, maxDelay)
            }
            await finalizeLoop()
        }
    }
}
