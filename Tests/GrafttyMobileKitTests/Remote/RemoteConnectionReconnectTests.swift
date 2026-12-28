#if canImport(UIKit)
import CryptoKit
import Foundation
import GhosttyTerminal
import GrafttyProtocol
import GrafttyRemoteClient
import GrafttyRemoteTestSupport
import NIOCore
import NIOSSH
import Testing
@testable import GrafttyMobileKit

/// Proves the reconnect loop end-to-end at the `RemoteConnectionCoordinator`
/// layer over real `DirectSSHHostConnection` + `LoopbackSSHServer`:
/// connect → invalidate → reconnect completes a second full SSH userauth
/// before opening any channel, and `SessionClient` self-heals when the peer
/// closes the server-side socket.
@MainActor
@Suite(
    "RemoteConnectionCoordinator — reconnect completes a second full SSH userauth",
    .serialized
)
struct RemoteConnectionReconnectTests {
    @Test func suppliedProviderOwnsEveryDial() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir)
        let calls = CallCounter()
        let provider = makeRemoteConnectionProvider(coordinator: nil, host: host, sessionName: "override",
            supplied: { calls.increment(); return nil })
        #expect(calls.count == 0)
        _ = await provider()
        _ = await provider()
        #expect(calls.count == 2)
    }

    @Test("""
@spec IPAD-5.2: When the application foregrounds and the biometric gate is satisfied, the application shall rebuild the DirectSSHHostConnection over Tailcat, completing a fresh SSH userauth before opening any channel.
""", .timeLimit(.minutes(1)))
    func invalidateThenReconnectProducesASecondFullUserauth() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clientKey = try ClientIdentityStore(directory: dir).loadOrGenerateAndPersist()
        let clientFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        )
        let serverKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: serverKey)

        let userauthCounter = CallCounter()
        let negotiationCounter = CallCounter()
        let recorder = TerminalByteRecorder()
        let server = try await LoopbackSSHServer.start(
            hostKey: serverKey,
            userAuthDelegate: {
                CountingServerUserAuthDelegate(
                    trustedFingerprint: clientFingerprint,
                    counter: userauthCounter
                )
            },
            childChannelInitializer: { childChannel, channelType in
                guard case .session = channelType else {
                    return childChannel.eventLoop.makeFailedFuture(LoopbackError.unexpectedChannelType)
                }
                return childChannel.eventLoop.makeCompletedFuture {
                    try childChannel.pipeline.syncOperations.addHandler(
                        TerminalEchoSessionHandler(recorder: recorder)
                    )
                }
            }
        )
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))

        let coordinator = RemoteConnectionCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                negotiationCounter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in endpoint },
            dialEndpoint: { connection, target in
                try await connection.connect(host: target.address, port: Int(target.port))
            },
            wake: { _ in false },
            wakeRetryDelay: {}
        )

        let first = await coordinator.connection(for: host)
        #expect(first != nil, "first dial should succeed")
        #expect(negotiationCounter.count == 1)
        #expect(userauthCounter.count == 1)

        await coordinator.invalidate(host: host)
        #expect(await first?.state == .closed)

        let second = await coordinator.connection(for: host)
        let liveSecond = try #require(second, "reconnect should succeed")
        #expect(liveSecond !== first, "must be a genuinely new connection, not the invalidated one")
        #expect(negotiationCounter.count == 2)
        #expect(userauthCounter.count == 2, "userauth must already be complete before any channel-open is issued")

        let session = try await liveSecond.openTerminalSession(sessionName: "ipad-5-2-order-check")
        let bytes = Data("ipad-5-2\n".utf8)
        try await session.send(.binary(bytes))
        try await RemoteConnectionTestSupport.pollUntil(
            timeout: .seconds(10),
            stage: "echo of order-check bytes after second userauth"
        ) { recorder.contains(bytes) }
        #expect(userauthCounter.count == 2, "opening a channel must not itself trigger another userauth")

        await coordinator.invalidate(host: host)
    }

    @Test(.timeLimit(.minutes(1)))
    func endToEndSSHReconnectSelfHeals() async throws {
        let dir = try RemoteConnectionTestSupport.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clientKey = try ClientIdentityStore(directory: dir).loadOrGenerateAndPersist()
        let clientFingerprint = RemoteIdentityFingerprint(
            of: try RemoteIdentityPublicKey(rawRepresentation: clientKey.publicKey.rawRepresentation)
        )
        let serverKey = Curve25519.Signing.PrivateKey()
        let host = try RemoteConnectionTestSupport.makePairedHost(directory: dir, serverKey: serverKey)

        let userauthCounter = CallCounter()
        let negotiationCounter = CallCounter()
        let recorder = TerminalByteRecorder()
        let server = try await LoopbackSSHServer.start(
            hostKey: serverKey,
            userAuthDelegate: {
                CountingServerUserAuthDelegate(
                    trustedFingerprint: clientFingerprint,
                    counter: userauthCounter
                )
            },
            childChannelInitializer: { childChannel, channelType in
                guard case .session = channelType else {
                    return childChannel.eventLoop.makeFailedFuture(LoopbackError.unexpectedChannelType)
                }
                return childChannel.eventLoop.makeCompletedFuture {
                    try childChannel.pipeline.syncOperations.addHandler(
                        TerminalEchoSessionHandler(recorder: recorder)
                    )
                }
            }
        )
        defer { Task { await server.stop() } }
        let endpoint = TailcatEndpoint(address: "127.0.0.1", port: UInt16(server.port))

        let coordinator = RemoteConnectionCoordinator(
            directory: dir,
            connectionFactory: { key, fp in
                negotiationCounter.increment()
                return DirectSSHHostConnection(clientKey: key, expectedHostFingerprint: fp)
            },
            tailcatEndpoint: { _ in endpoint },
            dialEndpoint: { connection, target in
                try await connection.connect(host: target.address, port: Int(target.port))
            },
            wake: { _ in false },
            wakeRetryDelay: {}
        )

        let clock = VirtualClock()
        let backoffSchedule: [TimeInterval] = [1, 2, 4]
        let client = SessionClient.live(
            sessionName: "e2e-session",
            remoteConnectionProvider: makeRemoteConnectionProvider(
                coordinator: coordinator,
                host: host,
                sessionName: "e2e-session"
            ),
            clock: clock,
            backoffSchedule: backoffSchedule
        )
        defer { client.stop() }
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 80, rows: 24,
            widthPixels: 960, heightPixels: 576,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        client.start()

        try await RemoteConnectionTestSupport.pollUntil(
            timeout: .seconds(10),
            stage: "E2E first dial"
        ) { negotiationCounter.count == 1 && userauthCounter.count >= 1 }

        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { client.isOwner }
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10), stage: "E2E first owner resize") {
            clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow)
        }
        clock.advance(by: SessionClient.ownerResizeQuietWindow)
        let firstBytes = Data("hello-from-client\n".utf8)
        client.session.sendInput(firstBytes)
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { recorder.contains(firstBytes) }

        await server.closeAcceptedClients()

        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) {
            if case .reconnecting = client.connectionState { return true }
            return false
        }

        for delay in backoffSchedule {
            if negotiationCounter.count >= 2 { break }
            clock.advance(by: delay)
            _ = try? await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(5)) { negotiationCounter.count >= 2 }
        }
        #expect(negotiationCounter.count == 2, "a second dial must occur once the coordinator evicts the dead connection")
        try await RemoteConnectionTestSupport.pollUntil(
            timeout: .seconds(10),
            stage: "E2E second userauth"
        ) { userauthCounter.count >= 2 }

        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { client.isOwner }
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10), stage: "E2E second owner resize") {
            clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow)
        }
        clock.advance(by: SessionClient.ownerResizeQuietWindow)
        let secondBytes = Data("hello-after-reconnect\n".utf8)
        client.session.sendInput(secondBytes)
        try await RemoteConnectionTestSupport.pollUntil(timeout: .seconds(10)) { recorder.contains(secondBytes) }

        client.stop()
        await coordinator.invalidate(host: host)
    }
}

private struct CountingServerUserAuthDelegate: NIOSSHServerUserAuthenticationDelegate {
    let supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods = .publicKey
    let trustedFingerprint: RemoteIdentityFingerprint
    let counter: CallCounter

    func requestReceived(
        request: NIOSSHUserAuthenticationRequest,
        responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
    ) {
        switch request.request {
        case .publicKey(let publicKeyRequest):
            do {
                let fp = try Self.fingerprint(of: publicKeyRequest.publicKey)
                if fp == trustedFingerprint {
                    counter.increment()
                    responsePromise.succeed(.success)
                } else {
                    responsePromise.succeed(.failure)
                }
            } catch {
                responsePromise.succeed(.failure)
            }
        case .password, .hostBased, .none:
            responsePromise.succeed(.failure)
        @unknown default:
            responsePromise.succeed(.failure)
        }
    }

    static func fingerprint(of key: NIOSSHPublicKey) throws -> RemoteIdentityFingerprint {
        let openSSH = String(openSSHPublicKey: key)
        let components = openSSH.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard components.count >= 2,
              let rawBytes = Data(base64Encoded: String(components[1])) else {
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

private enum LoopbackError: Error {
    case unexpectedChannelType
}

private final class TerminalByteRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var chunks: [Data] = []

    func record(_ data: Data) {
        lock.lock(); chunks.append(data); lock.unlock()
    }

    func contains(_ data: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return chunks.contains(data)
    }
}

private final class TerminalEchoSessionHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private let recorder: TerminalByteRecorder
    private var stdErrDecoder = StdErrControlFraming.Decoder()

    init(recorder: TerminalByteRecorder) {
        self.recorder = recorder
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let subsystem = event as? SSHChannelRequestEvent.SubsystemRequest, subsystem.wantReply {
            context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
            context.close(promise: nil)
            return
        }
        if let shellEvent = event as? SSHChannelRequestEvent.ShellRequest, shellEvent.wantReply {
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let channelData = unwrapInboundIn(data)
        guard case let .byteBuffer(buf) = channelData.data else { return }
        var view = buf
        guard let bytes = view.readBytes(length: view.readableBytes) else { return }
        switch channelData.type {
        case .stdErr:
            ingestControl(Data(bytes), context: context)
        default:
            let payload = Data(bytes)
            recorder.record(payload)
            echo(payload, context: context)
        }
    }

    private func echo(_ payload: Data, context: ChannelHandlerContext) {
        var buffer = context.channel.allocator.buffer(capacity: payload.count)
        buffer.writeBytes(payload)
        context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(buffer))), promise: nil)
    }

    private func ingestControl(_ data: Data, context: ChannelHandlerContext) {
        stdErrDecoder.append(data)
        let (frames, _) = stdErrDecoder.drain()
        for payload in frames {
            guard
                let text = String(data: payload, encoding: .utf8),
                let envelope = try? WebControlEnvelope.parse(Data(text.utf8)),
                case let .hello(clientID, _, _, _, cols, rows, _) = envelope
            else { continue }
            grantOwnership(context: context, clientID: clientID, cols: cols, rows: rows)
        }
    }

    private func grantOwnership(context: ChannelHandlerContext, clientID: DisplayClientID, cols: UInt16, rows: UInt16) {
        do {
            let grid = try DisplayGrid(cols: cols, rows: rows)
            let snapshot = try DisplayOwnershipSnapshot(
                sessionName: "e2e",
                ownerClientID: clientID,
                ownerKind: .ios,
                grid: grid,
                epoch: 1,
                revision: 1
            )
            sendControlFrame(WebControlEnvelope.ownership(snapshot).encoded(), context: context)
        } catch {}
    }

    private func sendControlFrame(_ payload: String, context: ChannelHandlerContext) {
        guard let framed = StdErrControlFraming.encode(payload) else { return }
        var buffer = context.channel.allocator.buffer(capacity: framed.count)
        buffer.writeBytes(framed)
        context.writeAndFlush(wrapOutboundOut(SSHChannelData(type: .stdErr, data: .byteBuffer(buffer))), promise: nil)
    }
}
#endif
