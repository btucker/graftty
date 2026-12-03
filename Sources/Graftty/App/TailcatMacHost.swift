import AppKit
import Foundation
import GrafttyHostAgent
import GrafttyKit
import GrafttyProtocol
import GrafttyTailcat
import Network
import os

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
    private(set) var endpoint: TailcatEndpoint? {
        didSet { if (oldValue == nil) != (endpoint == nil) { onInviteReadinessChanged?() } }
    }
    /// Called when this Mac becomes able, or unable, to issue an invite.
    var onInviteReadinessChanged: (() -> Void)?
    /// This Mac's public identity as an invite states it, once the host is configured.
    var hostIdentity: LinuxHostIdentity? { configuration?.identityProvider?() }
    var canIssueInvite: Bool { endpoint != nil && hostIdentity != nil }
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

    /// An invite only this key and device ID can redeem, issued once a person
    /// has accepted that device's nearby request. Nil until Tailcat is listening.
    func makeApprovedInvite(for key: RemoteIdentityPublicKey, deviceID: String) -> HostInvite? {
        guard let endpoint,
              let identity = configuration?.identityProvider?() else { return nil }
        let issued = inviteBook.issueApproved(for: key, deviceID: deviceID)
        return HostInvite(identity: identity, endpoint: endpoint, secret: issued.secret,
                          expiresAt: issued.expiresAt, hostKind: .mac)
    }

    /// Asks a person to accept a device that presents an unexpired invite, and
    /// trusts it only if they do. Never replaces the key of a trusted device ID.
    ///
    /// @spec REMOTE-34.3
    /// When a device the Mac does not trust redeems an invite, the application shall enroll it only after a person accepts the request on the Devices pane.
    nonisolated static func inviteEnrollment(
        book: RunnerInviteBook,
        trustedPeerStore: TrustedPeerStore,
        hostKey: RemoteIdentityPublicKey,
        isAccepting: @escaping @Sendable () -> Bool,
        approve: @escaping @Sendable (PairingRequest) async -> PairingDecision,
        withdraw: @escaping @Sendable (UUID) -> Void,
        onEnrolled: @escaping @Sendable () -> Void = {}
    ) -> InviteEnrollment {
        // One request at a time per invite, so a copied invite cannot fill the queue.
        let pendingSecrets = OSAllocatedUnfairLock(initialState: Set<Data>())
        return { token, key in
            let request = LinuxHostTrustRequest(
                deviceID: token.deviceID,
                displayName: token.displayName,
                publicKey: key.rawRepresentation.base64EncodedString()
            )
            let id = RemoteDeviceID(value: token.deviceID)
            // REMOTE-34.8: refuse a changed identity before the invite is touched.
            // A trusted key never reaches this hook, so a known ID here has another key.
            let idIsTrusted: Bool
            do { idIsTrusted = try trustedPeerStore.get(id: id) != nil } catch { return .refused }
            // REMOTE-35.5: a person already accepted this exact device over the local
            // network, so its invite enrolls without a second request, and whether or
            // not the pane is still open. For anyone else that invite is refused.
            switch book.approval(of: token.secret, key: key, deviceID: token.deviceID) {
            case .approvedForAnother: return .refused
            case .approved:
                guard (try? request.validate()) != nil, !idIsTrusted,
                      book.redeemApproved(token.secret, key: key, deviceID: token.deviceID),
                      let enrolled = enrollPeer(token: token, key: key, in: trustedPeerStore) else { return .refused }
                onEnrolled()
                return .enrolled(enrolled)
            case .none: break
            }
            // Refused here, before the connection is given longer to wait.
            guard isAccepting(),
                  (try? request.validate()) != nil,
                  let nonce = token.nonce,
                  !idIsTrusted,
                  book.isOutstanding(token.secret),
                  pendingSecrets.withLock({ $0.insert(token.secret).inserted }) else { return .refused }
            let pairing = PairingRequest(
                id: UUID(), deviceID: id, displayName: token.displayName, kind: token.effectiveDeviceKind,
                publicKey: key, origin: .invite,
                code: PairingVerificationCode.invite(hostKey: hostKey, deviceKey: key, secret: token.secret, nonce: nonce))
            // Set when the requesting connection ends; nothing is enrolled after that.
            let left = OSAllocatedUnfairLock(initialState: false)
            return .pending(decision: {
                defer { pendingSecrets.withLock { _ = $0.remove(token.secret) } }
                guard !left.withLock({ $0 }) else { return nil }
                switch await approve(pairing) {
                case .accepted:
                    // The device may have left, or the invite expired or been spent, while the request waited.
                    guard !left.withLock({ $0 }), book.redeem(token.secret) else { return nil }
                    guard let enrolled = enrollPeer(token: token, key: key, in: trustedPeerStore) else { return nil }
                    onEnrolled()
                    return enrolled
                case .declined:
                    // REMOTE-34.4: a declined invite is treated as leaked.
                    _ = book.redeem(token.secret)
                    return nil
                case .expired, .unavailable:
                    return nil
                }
            }, cancel: {
                left.withLock { $0 = true }
                withdraw(pairing.id)
            })
        }
    }

    /// Trusts the device a token names, never replacing a key already trusted for its ID.
    private nonisolated static func enrollPeer(token: HostEnrollmentToken, key: RemoteIdentityPublicKey,
                                               in store: TrustedPeerStore) -> TrustedPeer? {
        let id = RemoteDeviceID(value: token.deviceID)
        let peer = TrustedPeer(
            id: id, kind: token.effectiveDeviceKind, publicKey: key, displayName: token.displayName,
            capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil)
        guard (try? store.enrollWithoutReplacingIdentity(peer)) != nil else { return nil }
        return try? store.get(id: id)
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
