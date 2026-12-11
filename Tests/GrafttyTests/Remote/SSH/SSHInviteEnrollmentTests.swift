import CryptoKit
import Foundation
@testable import GrafttyHostAgent
@testable import GrafttyKit
import GrafttyProtocol
import NIOCore
import NIOEmbedded
import NIOPosix
import NIOSSH
import Testing

/// NIOSSH verifies a public-key signature, which covers the username, before
/// it calls the delegate, and answers unsigned key queries itself
/// (UserAuthenticationStateMachine). These tests pin the delegate's side:
/// only a signed public-key request from an unknown key reaches enrollment.
@Suite("@spec REMOTE-33.10: If an enrollment request is not a signed public-key request, then the runner shall not enroll its key.")
struct SSHInviteEnrollmentTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [RunnerEnrollmentToken] = []
        var tokens: [RunnerEnrollmentToken] { lock.withLock { stored } }
        func record(_ token: RunnerEnrollmentToken) { lock.withLock { stored.append(token) } }
    }

    private static let token = RunnerEnrollmentToken(secret: Data(repeating: 5, count: 32), deviceID: "mac", displayName: "Mac")

    private static func outcome(_ method: NIOSSHUserAuthenticationRequest.Request, username: String = token.username,
                                store: TrustedPeerStore = SSHUserAuthTestSupport.makeStore(prefix: "enroll"),
                                calls: Calls, enrolled: TrustedPeer? = nil) throws -> NIOSSHUserAuthenticationOutcome {
        let loop = EmbeddedEventLoop()
        defer { try! loop.syncShutdownGracefully() }
        let delegate = SSHUserAuthDelegate(store: store, enroll: { token, _ in calls.record(token); return enrolled.map { .enrolled($0) } ?? .refused })
        let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
        delegate.requestReceived(request: .init(username: username, serviceName: "ssh-connection", request: method),
                                 responsePromise: promise)
        return try promise.futureResult.wait()
    }

    @Test func passwordAndNoneNeverEnroll() throws {
        let calls = Calls()
        #expect(SSHUserAuthTestSupport.isFailure(try Self.outcome(.password(.init(password: "x")), calls: calls)))
        #expect(SSHUserAuthTestSupport.isFailure(try Self.outcome(.none, calls: calls)))
        #expect(calls.tokens.isEmpty)
    }

    @Test func unknownKeyWithoutATokenNeverEnrolls() throws {
        let calls = Calls()
        let key = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
        #expect(SSHUserAuthTestSupport.isFailure(try Self.outcome(.publicKey(.init(publicKey: key)), username: "graftty", calls: calls)))
        #expect(calls.tokens.isEmpty)
    }

    @Test func refusedEnrollmentFails() throws {
        let calls = Calls()
        let key = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
        #expect(SSHUserAuthTestSupport.isFailure(try Self.outcome(.publicKey(.init(publicKey: key)), calls: calls)))
        #expect(calls.tokens == [Self.token])
    }

    @Test func acceptedEnrollmentSucceeds() throws {
        let calls = Calls()
        let private_ = Curve25519.Signing.PrivateKey()
        let peer = SSHUserAuthTestSupport.makePeer(key: private_, kind: .mac)
        let outcome = try Self.outcome(.publicKey(.init(publicKey: NIOSSHPrivateKey(ed25519Key: private_).publicKey)),
                                       calls: calls, enrolled: peer)
        #expect(SSHUserAuthTestSupport.isSuccess(outcome))
    }

    @Test func knownKeyIgnoresTheToken() throws {
        let calls = Calls()
        let private_ = Curve25519.Signing.PrivateKey()
        let store = SSHUserAuthTestSupport.makeStore(prefix: "enroll-known")
        try store.upsertAfterPairing(SSHUserAuthTestSupport.makePeer(key: private_, kind: .mac))
        let outcome = try Self.outcome(.publicKey(.init(publicKey: NIOSSHPrivateKey(ed25519Key: private_).publicKey)),
                                       store: store, calls: calls)
        #expect(SSHUserAuthTestSupport.isSuccess(outcome))
        #expect(calls.tokens.isEmpty)
    }
}

@Suite("Sign-ins waiting for approval")
struct SSHPendingEnrollmentTests {
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _asked = 0
        private var _cancels: [@Sendable () -> Void] = []
        var asked: Int { lock.withLock { _asked } }
        var cancels: [@Sendable () -> Void] { lock.withLock { _cancels } }
        func ask() { lock.withLock { _asked += 1 } }
        func add(_ cancel: @escaping @Sendable () -> Void) { lock.withLock { _cancels.append(cancel) } }
    }

    @Test("@spec REMOTE-34.17: While a sign-in on a connection waits for approval, the host shall refuse every other sign-in on that connection without asking anyone.")
    func oneUndecidedSignInPerConnection() throws {
        let loop = EmbeddedEventLoop()
        defer { try! loop.syncShutdownGracefully() }
        let recorder = Recorder()
        let (never, release) = AsyncStream<Void>.makeStream()
        let delegate = SSHUserAuthDelegate(
            store: SSHUserAuthTestSupport.makeStore(prefix: "pending"),
            enroll: { _, _ in
                recorder.ask()
                return .pending(decision: { for await _ in never {}; return nil }, cancel: {})
            },
            onEnrollmentPending: { recorder.add($0) })
        let username = RunnerEnrollmentToken(secret: Data(repeating: 5, count: 32), deviceID: "phone", displayName: "Phone",
                                             nonce: Data(repeating: 6, count: 16)).username
        func request() -> EventLoopFuture<NIOSSHUserAuthenticationOutcome> {
            let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
            let key = NIOSSHPrivateKey(ed25519Key: .init()).publicKey
            delegate.requestReceived(request: .init(username: username, serviceName: "ssh-connection",
                                                    request: .publicKey(.init(publicKey: key))), responsePromise: promise)
            return promise.futureResult
        }
        let first = request()
        #expect(recorder.asked == 1)
        // A second sign-in on the same connection is refused at once and raises no request.
        #expect(SSHUserAuthTestSupport.isFailure(try request().wait()))
        #expect(recorder.asked == 1)
        #expect(recorder.cancels.count == 1)
        // The connection ending answers the waiting sign-in, once.
        recorder.cancels.forEach { $0() }
        #expect(SSHUserAuthTestSupport.isFailure(try first.wait()))
        // With that one answered, the connection may ask again.
        _ = request()
        #expect(recorder.asked == 2)
        recorder.cancels.forEach { $0() }
        release.finish()
    }

    @Test("@spec PERF-1.70: When SSHUserAuthDelegate handles a public-key auth request on a cold TrustedPeerStore cache over a live NIO event loop, the host shall execute the blocking store lookup off the event loop and serve subsequent warm lookups from cache without disk reads.", .timeLimit(.minutes(1)))
    func coldLookupRunsOffEventLoopAndWarmLookupHitsCache() async throws {
        let dir = SSHUserAuthTestSupport.tempDir(prefix: "offloop-auth")
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = Curve25519.Signing.PrivateKey()
        let peer = SSHUserAuthTestSupport.makePeer(key: key, kind: .mac)
        try TrustedPeerStore(directory: dir).add(peer)

        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { Task { try? await group.shutdownGracefully() } }
        let loop = group.next()

        final class Probe: @unchecked Sendable {
            private let lock = NSLock()
            private var _reads = 0
            private var _onEventLoop: [Bool] = []
            var reads: Int { lock.withLock { _reads } }
            var onEventLoop: [Bool] { lock.withLock { _onEventLoop } }
            func record(inLoop: Bool) {
                lock.withLock {
                    _reads += 1
                    _onEventLoop.append(inLoop)
                }
            }
        }

        let probe = Probe()
        let store = TrustedPeerStore(directory: dir, readData: { url in
            probe.record(inLoop: loop.inEventLoop)
            return try Data(contentsOf: url)
        })
        let delegate = SSHUserAuthDelegate(store: store)
        let publicKey = NIOSSHPrivateKey(ed25519Key: key).publicKey

        func authenticate() async throws -> NIOSSHUserAuthenticationOutcome {
            let promise = loop.makePromise(of: NIOSSHUserAuthenticationOutcome.self)
            loop.execute {
                delegate.requestReceived(
                    request: .init(username: "graftty", serviceName: "ssh-connection", request: .publicKey(.init(publicKey: publicKey))),
                    responsePromise: promise
                )
            }
            return try await promise.futureResult.get()
        }

        // First auth misses cache and must execute disk read off the NIO EventLoop.
        #expect(SSHUserAuthTestSupport.isSuccess(try await authenticate()))
        #expect(probe.reads == 1)
        #expect(probe.onEventLoop == [false])

        // Second auth hits the stat-validated cache with zero disk reads.
        #expect(SSHUserAuthTestSupport.isSuccess(try await authenticate()))
        #expect(probe.reads == 1)
    }
}
