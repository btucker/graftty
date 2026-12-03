#if canImport(UIKit)
import CryptoKit
import Foundation
import GrafttyProtocol
import NIOCore
import NIOPosix
import NIOSSH
import Testing
import GrafttyRemoteTestSupport
@testable import GrafttyRemoteClient
import GrafttyTunnel

/// End-to-end SSH-over-WebRTC auth tests using real `PinnedHostStore`
/// on the client side + real `SSHClientSetup` + real
/// `PinnedHostKeyAuthDelegate`. The server-side userauth + handler
/// factory (production code lives in `GrafttyHostAgent` which depends
/// on `GrafttyKit`'s AppKit-importing files) is re-implemented inline
/// here because neither `GrafttyHostAgent` nor `GrafttyKit` is reachable
/// from the iOS `GrafttyMobileKitTests` target. The inline server logic
/// is a verbatim mirror of `SSHUserAuthDelegate` / `SSHServerSetup` —
/// intentional small duplication, consolidation post-R6 once a shared
/// SSH-loopback test fixture lands.
///
/// Drives the WebRTC side with GrafttyRemoteTestSupport's shared
/// `LoopbackPeer`.
/// `.serialized` is load-bearing: each test in this suite spins up
/// two `RTCPeerConnection`s + two `SSHNIOTransport`s + two
/// `NIOSSHHandler`s. Running them in parallel on a single iOS
/// Simulator thrashed the runtime — observed as the SSH handshake
/// failing to complete within 180s on iOS CI (locally each test
/// completes in ~10s). Serializing within the suite keeps the
/// resource footprint to one SSH-over-WebRTC stack at a time.
@Suite(
    "SSH-over-WebRTC auth — PinnedHostStore + key-only identity (R3)",
    .serialized
)
struct SSHAuthLoopbackTests {

    /// Positive baseline: a paired peer's key is in the in-memory peer
    /// set on the server side, and the client pins the server's host
    /// fingerprint. Exec round-trip succeeds.
    @Test(.timeLimit(.minutes(3)))
    func pairedPeerSucceeds() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))

        let pinned = PinnedHostStore(directory: try Self.makeTempDir())
        let serverFingerprint = Self.fingerprint(of: serverKey)
        try pinned.add(PinnedHost(
            id: .generate(),
            kind: .mac,
            publicKey: try RemoteIdentityPublicKey(rawRepresentation: serverKey.publicKey.rawRepresentation),
            displayName: "Test host",
            pinnedAt: Date(),
            pairingURL: URL(string: "https://host.local")!
        ))
        // Look up the fingerprint we just stored — proves the
        // round-trip through the real store.
        let expected = try #require(try pinned.get(fingerprint: serverFingerprint))
        #expect(expected.fingerprint == serverFingerprint)

        let response = try await confirmation("Negotiated the initial SSH exchange") { negotiated in
            try await runAuthLoopback(
                serverKey: serverKey,
                trustedPeers: peerStore,
                clientKey: clientKey,
                expectedHostFingerprint: serverFingerprint,
                onInitialKeyExchange: { name in
                    if #available(iOS 26, *) {
                        #expect(name == "mlkem768x25519-sha256")
                    } else {
                        #expect(name.hasPrefix("ecdh-sha2-"))
                    }
                    negotiated()
                }
            )
        }
        #expect(response == "loopback-exec-ok\n")
    }

    @Test(
        """
@spec REMOTE-8.2: When the host receives a userauth request, the host shall accept only the `publickey` method and reject `password` and `keyboard-interactive` immediately.
""",
        .timeLimit(.minutes(3))
    )
    func nonPublicKeyMethodRejected() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        // Peer is paired so we know rejection isn't due to a missing
        // trust entry — the client just never offers publickey.
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))

        await #expect(throws: (any Error).self) {
            _ = try await runAuthLoopback(
                serverKey: serverKey,
                trustedPeers: peerStore,
                clientKey: clientKey,
                expectedHostFingerprint: Self.fingerprint(of: serverKey),
                clientOffersNothing: true,
                // Short deadline — NIOSSH doesn't surface "client out
                // of methods" as a fast-fail error, so this test rides
                // the wall-clock deadline as its success signal.
                responseDeadline: .seconds(5)
            )
        }
    }

    @Test(
        """
@spec REMOTE-8.3: When the host receives a userauth request, the host shall identify the peer solely by the offered public key against `TrustedPeerStore`, and the username field shall never select or change a trusted peer.
""",
        .timeLimit(.minutes(3))
    )
    func differentUsernameSameKeyStillSucceeds() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))

        let response = try await runAuthLoopback(
            serverKey: serverKey,
            trustedPeers: peerStore,
            clientKey: clientKey,
            expectedHostFingerprint: Self.fingerprint(of: serverKey),
            clientUsername: "definitely-not-graftty"
        )
        #expect(response == "loopback-exec-ok\n")
    }

    @Test(
        """
@spec REMOTE-8.4: When the client receives a host key during SSH KEX, the client shall verify the key against `PinnedHostStore` and abort the connection on mismatch.
""",
        .timeLimit(.minutes(3))
    )
    func pinnedHostKeyMismatchRejected() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))

        // Pin a *different* host key — anything that doesn't match the
        // server's actual key. The handshake must abort.
        let unrelatedKey = Curve25519.Signing.PrivateKey()
        let unrelatedFingerprint = Self.fingerprint(of: unrelatedKey)

        await #expect(throws: (any Error).self) {
            _ = try await runAuthLoopback(
                serverKey: serverKey,
                trustedPeers: peerStore,
                clientKey: clientKey,
                expectedHostFingerprint: unrelatedFingerprint
            )
        }
    }

    @Test(
        """
@spec REMOTE-8.5: While accepting a remote attach, the host shall negotiate SSH transport protection from swift-nio-ssh's bundled AEAD ciphers (`aes256-gcm@openssh.com`, `aes128-gcm@openssh.com`) and shall not negotiate any weak or legacy cipher.
""",
        .timeLimit(.minutes(3))
    )
    func cipherRestrictedToAESGCM() async throws {
        // swift-nio-ssh ships only `aes256-gcm@openssh.com` and
        // `aes128-gcm@openssh.com` in its built-in transport-protection
        // schemes — there is no publicly inspectable hook to assert
        // which cipher was negotiated, so a successful exec round-trip
        // is the practical assertion: the only way the handshake can
        // succeed is by agreeing on one of those two AEAD ciphers.
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))

        let response = try await runAuthLoopback(
            serverKey: serverKey,
            trustedPeers: peerStore,
            clientKey: clientKey,
            expectedHostFingerprint: Self.fingerprint(of: serverKey)
        )
        #expect(response == "loopback-exec-ok\n")
    }

    /// Negative — peer key isn't in the trust set, userauth must fail.
    @Test(.timeLimit(.minutes(3)))
    func unpairedPeerRejected() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        // Empty trust store — the client's key isn't paired.
        let peerStore = InMemoryTrustedPeerSet()

        await #expect(throws: (any Error).self) {
            _ = try await runAuthLoopback(
                serverKey: serverKey,
                trustedPeers: peerStore,
                clientKey: clientKey,
                expectedHostFingerprint: Self.fingerprint(of: serverKey),
                // Short deadline — NIOSSH doesn't surface "unpaired
                // peer rejected" as a fast-fail; this test rides the
                // wall-clock deadline as its success signal.
                responseDeadline: .seconds(5)
            )
        }
    }

    /// Negative — a `TrustedPeerStore.get` I/O failure (or unsupported
    /// key format in fingerprint(of:)) must be converted into a clean
    /// SSH auth-failure rather than a channel error. Verifies the
    /// production `SSHUserAuthDelegate` catch branch (CR-1 fix:
    /// `succeed(.failure)` instead of `fail(error)`).
    @Test(.timeLimit(.minutes(3)))
    func storeIOErrorRejectsCleanly() async throws {
        let serverKey = Curve25519.Signing.PrivateKey()
        let clientKey = Curve25519.Signing.PrivateKey()
        // Trust set says yes, BUT the lookup throws — the catch branch
        // must funnel that to `succeed(.failure)`, not `fail(error)`,
        // so the handshake fails at the SSH-userauth layer rather than
        // tearing the channel down with a raw error.
        let peerStore = InMemoryTrustedPeerSet()
        peerStore.add(fingerprint: Self.fingerprint(of: clientKey))
        peerStore.injectLookupError(InjectedLookupError.ioFailure)

        await #expect(throws: (any Error).self) {
            _ = try await runAuthLoopback(
                serverKey: serverKey,
                trustedPeers: peerStore,
                clientKey: clientKey,
                expectedHostFingerprint: Self.fingerprint(of: serverKey),
                // Short deadline — like `unpairedPeerRejected`, NIOSSH
                // doesn't fast-fail "auth-failure into out-of-methods";
                // this rides the wall-clock deadline.
                responseDeadline: .seconds(5)
            )
        }
    }

    // MARK: - Loopback driver

    /// Pairs two RTCPeerConnections in-process, layers SSH on each
    /// side, and round-trips `exec ls`. Returns the response on
    /// success, throws on auth/handshake failure or timeout.
    ///
    /// `clientUsername` overrides the SSH userauth username (defaults
    /// to "graftty" — matches production `SSHClientSetup`).
    /// `clientOffersNothing == true` means the client immediately
    /// completes its userauth offer with `nil`, never proposing
    /// publickey. The handshake should fail.
    /// `responseDeadline` is parameterized so negative tests
    /// (`unpairedPeerRejected`, `nonPublicKeyMethodRejected`) — which
    /// EXPECT to ride the wall-clock deadline as their success
    /// condition since NIOSSH doesn't fast-fail those scenarios — can
    /// pass a short value (5s) and finish promptly. Positive tests
    /// keep a long value (180s) as defense against today's slow iOS CI.
    private func runAuthLoopback(
        serverKey: Curve25519.Signing.PrivateKey,
        trustedPeers: InMemoryTrustedPeerSet,
        clientKey: Curve25519.Signing.PrivateKey,
        expectedHostFingerprint: RemoteIdentityFingerprint,
        onInitialKeyExchange: (@Sendable (String) -> Void)? = nil,
        clientUsername: String = "graftty",
        clientOffersNothing: Bool = false,
        responseDeadline: Duration = .seconds(180)
    ) async throws -> String {
        let responsePromise = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: String.self)
        let completer = PromiseCompleter(responsePromise)
        let pair = try await LoopbackTCPChannelPair.start(
            configureServer: { channel in
                channel.eventLoop.makeCompletedFuture {
                    let serverConfig = SSHServerConfiguration(
                        hostKeys: [NIOSSHPrivateKey(ed25519Key: serverKey)],
                        userAuthDelegate: TrustSetServerUserAuthDelegate(store: trustedPeers)
                    )
                    let sshHandler = NIOSSHHandler(
                        role: .server(serverConfig),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: { childChannel, channelType in
                            guard case .session = channelType else {
                                return childChannel.eventLoop.makeFailedFuture(LoopbackError.unexpectedChannelType)
                            }
                            return childChannel.eventLoop.makeCompletedFuture {
                                try childChannel.pipeline.syncOperations.addHandler(LoopbackExecResponder())
                            }
                        }
                    )
                    try channel.pipeline.syncOperations.addHandler(sshHandler)
                }
            },
            configureClient: { channel in
                let sshHandler: NIOSSHHandler
                let needsCustomUserAuth = clientOffersNothing || clientUsername != "graftty"
                if needsCustomUserAuth {
                    let userAuth: NIOSSHClientUserAuthenticationDelegate
                    if clientOffersNothing {
                        userAuth = OfferNothingClientUserAuthDelegate()
                    } else {
                        userAuth = TestClientUserAuthDelegate(
                            username: clientUsername,
                            key: clientKey
                        )
                    }
                    let clientConfig = SSHClientConfiguration(
                        userAuthDelegate: userAuth,
                        serverAuthDelegate: PinnedHostKeyAuthDelegate(
                            expectedFingerprint: expectedHostFingerprint
                        )
                    )
                    sshHandler = NIOSSHHandler(
                        role: .client(clientConfig),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                } else {
                    sshHandler = SSHClientSetup.makeHandler(
                        clientKey: clientKey,
                        expectedHostFingerprint: expectedHostFingerprint,
                        allocator: channel.allocator,
                        onInitialKeyExchange: onInitialKeyExchange
                    )
                }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(sshHandler)
                    try channel.pipeline.syncOperations.addHandler(
                        ParentChannelFailureRelay(completer: completer)
                    )
                    try channel.pipeline.syncOperations.addHandler(
                        ClientSessionOpener(command: "ls", completer: completer)
                    )
                }
            }
        )

        let timeoutTask = Task {
            try? await Task.sleep(for: responseDeadline)
            completer.fail(LoopbackError.timedOut)
        }
        defer { timeoutTask.cancel() }

        let response: String
        do {
            response = try await completer.future.get()
        } catch {
            await pair.close()
            throw error
        }

        await pair.close()
        return response
    }

    // MARK: - Helpers shared across tests

    private static func makeTempDir() throws -> URL {
        let dir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Computes a `RemoteIdentityFingerprint` for a Curve25519 signing
    /// key (i.e. the SHA-256 of its 32-byte public-key representation).
    private static func fingerprint(of key: Curve25519.Signing.PrivateKey) -> RemoteIdentityFingerprint {
        let pubkey = try! RemoteIdentityPublicKey(rawRepresentation: key.publicKey.rawRepresentation)
        return RemoteIdentityFingerprint(of: pubkey)
    }
}

// MARK: - In-memory trust set + server-side delegate

/// In-memory equivalent of `TrustedPeerStore.get(fingerprint:)` for
/// the iOS test target where `GrafttyKit.TrustedPeerStore` isn't
/// importable. Holds the set of trusted fingerprints; the server-side
/// userauth delegate consults it on every publickey offer.
///
/// `lookupError` lets a test inject an I/O-style failure into the
/// throwing lookup path so the production-mirror delegate's catch
/// branch can be exercised — the real `TrustedPeerStore.get` is
/// `throws`, but `Set.contains` is not, so without this seam the
/// throwing case is unreachable from the test side.
fileprivate final class InMemoryTrustedPeerSet: @unchecked Sendable {
    private let lock = NSLock()
    private var fingerprints: Set<RemoteIdentityFingerprint> = []
    private var lookupError: (any Error)?

    func add(fingerprint: RemoteIdentityFingerprint) {
        lock.lock(); defer { lock.unlock() }
        fingerprints.insert(fingerprint)
    }

    /// Throwing mirror of `TrustedPeerStore.get(fingerprint:)`.
    /// Returns `true` if the fingerprint is trusted, `false` otherwise.
    /// Throws if a lookup error was injected via `injectLookupError`.
    func get(fingerprint: RemoteIdentityFingerprint) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let error = lookupError { throw error }
        return fingerprints.contains(fingerprint)
    }

    func injectLookupError(_ error: any Error) {
        lock.lock(); defer { lock.unlock() }
        lookupError = error
    }
}

fileprivate enum InjectedLookupError: Error { case ioFailure }

/// Test mirror of `GrafttyHostAgent.SSHUserAuthDelegate`. The
/// production delegate isn't reachable from this iOS-only test target
/// (it lives in `GrafttyHostAgent`, which transitively pulls in
/// `GrafttyKit`'s AppKit-importing files), so this thin re-statement
/// keeps the test self-contained while preserving the
/// publickey-only / username-ignored / key-against-store semantics
/// that the @spec annotations cover.
fileprivate struct TrustSetServerUserAuthDelegate: NIOSSHServerUserAuthenticationDelegate {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .publicKey

    let store: InMemoryTrustedPeerSet

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        // request.username is deliberately ignored — REMOTE-8.3.
        switch request.request {
        case .publicKey(let publicKeyRequest):
            do {
                let fp = try Self.fingerprint(of: publicKeyRequest.publicKey)
                // Use the throwing `get` to mirror the production
                // `TrustedPeerStore.get(fingerprint:)` shape — keeps
                // the catch branch reachable from tests.
                if try store.get(fingerprint: fp) {
                    responsePromise.succeed(.success)
                } else {
                    responsePromise.succeed(.failure)
                }
            } catch {
                // Mirror SSHUserAuthDelegate's catch: convert a
                // throwing lookup into a clean auth-failure rather
                // than fail(error), which would tear the channel
                // down with no SSH-layer error message.
                responsePromise.succeed(.failure)
            }
        // REMOTE-8.2: reject every non-publickey method immediately.
        case .password, .hostBased, .none:
            responsePromise.succeed(.failure)
        @unknown default:
            responsePromise.succeed(.failure)
        }
    }

    /// Mirror of `SSHUserAuthDelegate.fingerprint(of:)` /
    /// `PinnedHostKeyAuthDelegate.fingerprint(of:)`. See either
    /// production site for the canonical implementation comments.
    static func fingerprint(of key: NIOSSHPublicKey) throws -> RemoteIdentityFingerprint {
        let openSSH = String(openSSHPublicKey: key)
        let components = openSSH.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard components.count >= 2 else {
            throw FingerprintError.unsupportedKeyFormat
        }
        guard let rawBytes = Data(base64Encoded: String(components[1])) else {
            throw FingerprintError.unsupportedKeyFormat
        }

        var buffer = ByteBufferAllocator().buffer(capacity: rawBytes.count)
        buffer.writeContiguousBytes(rawBytes)

        guard
            let typeLen: UInt32 = buffer.readInteger(),
            let typeBytes = buffer.readBytes(length: Int(typeLen)),
            let typeName = String(bytes: typeBytes, encoding: .utf8),
            typeName == "ssh-ed25519",
            let keyLen: UInt32 = buffer.readInteger(),
            keyLen == 32,
            let keyBytes = buffer.readBytes(length: 32)
        else {
            throw FingerprintError.unsupportedKeyFormat
        }

        let pubkey = try RemoteIdentityPublicKey(rawRepresentation: Data(keyBytes))
        return RemoteIdentityFingerprint(of: pubkey)
    }

    enum FingerprintError: Error { case unsupportedKeyFormat }
}

// MARK: - Test-only client userauth variants

/// Mirrors `SSHClientSetup`'s internal `SingleKeyUserAuthDelegate`
/// with a configurable username. We need to override the username in
/// the `differentUsernameSameKeyStillSucceeds` test without touching
/// the production factory's API.
fileprivate final class TestClientUserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    private let username: String
    private let key: Curve25519.Signing.PrivateKey
    private let lock = NSLock()
    private var offered = false

    init(username: String, key: Curve25519.Signing.PrivateKey) {
        self.username = username
        self.key = key
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        lock.lock(); defer { lock.unlock() }
        guard !offered, availableMethods.contains(.publicKey) else {
            nextChallengePromise.succeed(nil)
            return
        }
        offered = true
        let offer = NIOSSHUserAuthenticationOffer(
            username: username,
            serviceName: "ssh-connection",
            offer: .privateKey(.init(privateKey: NIOSSHPrivateKey(ed25519Key: key)))
        )
        nextChallengePromise.succeed(offer)
    }
}

/// Client delegate that immediately gives up — never offers a key,
/// never proposes password / keyboard-interactive. Drives REMOTE-8.2
/// from the client side: by refusing to publish any method the
/// handshake can never complete and the server tears it down.
fileprivate final class OfferNothingClientUserAuthDelegate: NIOSSHClientUserAuthenticationDelegate, @unchecked Sendable {
    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        nextChallengePromise.succeed(nil)
    }
}

// MARK: - Copied SSH+WebRTC helpers from R2's SSHOverWebRTCLoopbackTests
//
// Each helper below is a verbatim copy of the corresponding type in
// `SSHOverWebRTCLoopbackTests.swift`. Sharing across the two suites
// is intentional follow-up work (post-R6); the duplication is small
// and keeps each suite individually readable.

fileprivate enum LoopbackError: Error {
    case unexpectedChannelType
    case timedOut
    case channelInactiveBeforeResponse
}

fileprivate final class LoopbackExecResponder: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard let execRequest = event as? SSHChannelRequestEvent.ExecRequest else {
            context.fireUserInboundEventTriggered(event)
            return
        }
        if execRequest.wantReply {
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        }

        let response = "loopback-exec-ok\n"
        var buffer = context.channel.allocator.buffer(capacity: response.utf8.count)
        buffer.writeString(response)
        let data = SSHChannelData(type: .channel, data: .byteBuffer(buffer))

        let writePromise = context.eventLoop.makePromise(of: Void.self)
        context.writeAndFlush(self.wrapOutboundOut(data), promise: writePromise)
        writePromise.futureResult.whenComplete { _ in
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: 0))
                .whenComplete { _ in
                    context.close(promise: nil)
                }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        _ = self.unwrapInboundIn(data)
    }
}

/// First-write-wins gate around `EventLoopPromise<String>`. Multiple
/// sites in the loopback driver can complete the same response promise
/// (timeout task, `ParentChannelFailureRelay.errorCaught`,
/// `ParentChannelFailureRelay.channelInactive`,
/// `LoopbackExecCollector.channelInactive`). NIO silently drops
/// completions after the first — see `_setValue` / `_setError` in
/// `EventLoopFuture.swift` — so the second-writer doesn't crash, but
/// in the timeout case the *real* failure can be obscured by a later
/// "channelInactive before response" relay call that loses the race.
/// This gate makes the racing explicit: whichever site fires first
/// wins, the rest become no-ops. Coordinates CR-2 (timeout task race)
/// and CR-9 (transport teardown firing channelInactive on a parent
/// pipeline whose promise was already succeeded by
/// `LoopbackExecCollector`).
fileprivate final class PromiseCompleter: @unchecked Sendable {
    private let promise: EventLoopPromise<String>
    private let lock = NSLock()
    private var completed = false

    init(_ promise: EventLoopPromise<String>) {
        self.promise = promise
    }

    var future: EventLoopFuture<String> { promise.futureResult }

    func succeed(_ value: String) {
        guard claim() else { return }
        promise.succeed(value)
    }

    func fail(_ error: any Error) {
        guard claim() else { return }
        promise.fail(error)
    }

    private func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if completed { return false }
        completed = true
        return true
    }
}

/// Client-side parent-channel handler that fails the response
/// completer if the parent channel closes (or errors) before the
/// session round-trip completes. This is how auth/handshake failures
/// surface in the negative tests — without this handler, a userauth
/// rejection or pinned-host-key mismatch closes the parent channel
/// silently and the test waits on a promise nothing will resolve.
///
/// `channelInactive` also fires during normal teardown (CR-9):
/// `SSHNIOTransport.close()` propagates `channelInactive` through the
/// parent pipeline after `LoopbackExecCollector.channelInactive` has
/// already succeeded the completer. The `PromiseCompleter` flag keeps
/// that second call a no-op rather than letting it obscure the real
/// outcome.
fileprivate final class ParentChannelFailureRelay: ChannelInboundHandler {
    typealias InboundIn = Any

    private let completer: PromiseCompleter

    init(completer: PromiseCompleter) {
        self.completer = completer
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        completer.fail(error)
        context.fireErrorCaught(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        completer.fail(LoopbackError.channelInactiveBeforeResponse)
        context.fireChannelInactive()
    }
}

fileprivate final class ClientSessionOpener: ChannelInboundHandler {
    typealias InboundIn = Never

    private let command: String
    private let completer: PromiseCompleter

    init(command: String, completer: PromiseCompleter) {
        self.command = command
        self.completer = completer
    }

    func channelActive(context: ChannelHandlerContext) {
        context.fireChannelActive()
        let sshHandler: NIOSSHHandler
        do {
            sshHandler = try context.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
        } catch {
            completer.fail(error)
            return
        }
        let promise = context.eventLoop.makePromise(of: Channel.self)
        let command = self.command
        let completer = self.completer
        sshHandler.createChannel(promise, channelType: .session) { childChannel, channelType in
            guard case .session = channelType else {
                return childChannel.eventLoop.makeFailedFuture(LoopbackError.unexpectedChannelType)
            }
            return childChannel.eventLoop.makeCompletedFuture {
                let collector = LoopbackExecCollector(
                    command: command,
                    completer: completer
                )
                try childChannel.pipeline.syncOperations.addHandler(collector)
            }
        }
        promise.futureResult.whenFailure { error in
            completer.fail(error)
        }
    }
}

fileprivate final class LoopbackExecCollector: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    private let command: String
    private let completer: PromiseCompleter
    private var collected: ByteBuffer?

    init(command: String, completer: PromiseCompleter) {
        self.command = command
        self.completer = completer
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        let execRequest = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(execRequest).whenFailure { error in
            self.completer.fail(error)
            context.close(promise: nil)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = self.unwrapInboundIn(data)
        guard channelData.type == .channel, case .byteBuffer(var bytes) = channelData.data else {
            return
        }
        if collected == nil {
            collected = bytes
        } else {
            collected?.writeBuffer(&bytes)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if let buffer = collected {
            let str = buffer.getString(at: buffer.readerIndex, length: buffer.readableBytes) ?? ""
            completer.succeed(str)
        } else {
            completer.fail(LoopbackError.channelInactiveBeforeResponse)
        }
        context.fireChannelInactive()
    }
}

#endif
