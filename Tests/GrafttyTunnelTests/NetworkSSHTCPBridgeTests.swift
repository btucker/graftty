#if canImport(Network)
import Foundation
import Network
@testable import GrafttyTunnel
import NIOConcurrencyHelpers
import NIOCore
import NIOEmbedded
import NIOSSH
import Testing

struct NetworkSSHTCPBridgeTests {
    @Test("@spec PORTS-5.49: When a direct TCP tunnel uses a localhost name, the application shall connect only to numeric loopback addresses and shall support listeners on either IP family.", .timeLimit(.minutes(1)))
    func localhostReachesIPv6OnlyListener() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "::1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel() }
        let queue = DispatchQueue(label: "bridge-localhost-ipv6-test")
        let channel = NIOAsyncTestingChannel()
        let accepted = channel.eventLoop.makePromise(of: NWConnection.self)
        listener.newConnectionHandler = { socket in
            socket.start(queue: queue)
            accepted.succeed(socket)
        }
        let listening = channel.eventLoop.makePromise(of: Void.self)
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.succeed(()) }
            if case .failed(let error) = state { listening.fail(error) }
        }
        listener.start(queue: queue)
        try await listening.futureResult.get()
        let port = try #require(listener.port?.rawValue)
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()
        try await SSHTCPBridge.connect(host: "localhost", port: Int(port), channel: channel).get()
        let socket = try await accepted.futureResult.get()
        defer { socket.cancel() }
        _ = try await channel.finish()
    }

    @Test("@spec PORTS-5.29: When SSH upload writes fail with EOF after response reads, the TCP bridge shall drain the queued response before closing.", .timeLimit(.minutes(1)))
    func uploadEOFDrainsResponse() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "bridge-eof-test")
        let channel = NIOAsyncTestingChannel()
        let captured = CapturedUpload(loop: channel.eventLoop)
        try await channel.pipeline.addHandler(captured).get()
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()
        let accepted = channel.eventLoop.makePromise(of: NWConnection.self)
        listener.newConnectionHandler = { accepted.succeed($0) }
        let listening = channel.eventLoop.makePromise(of: Void.self)
        listener.stateUpdateHandler = { state in
            if case .ready = state { listening.succeed(()) }
        }
        listener.start(queue: queue)
        try await listening.futureResult.get()
        let peer = NWConnection(host: "127.0.0.1", port: listener.port!, using: .tcp)
        peer.start(queue: queue)
        let socket = try await accepted.futureResult.get()
        let bridge = SSHTCPBridge(connection: socket, startsConnection: false)
        try await channel.pipeline.addHandler(bridge).get()
        socket.start(queue: queue)
        try await channel.eventLoop.submit { bridge.activate() }.get()
        defer { peer.cancel(); socket.cancel(); listener.cancel() }
        let deadline = Task { try? await Task.sleep(for: .seconds(10)); if !Task.isCancelled { peer.cancel() } }
        defer { deadline.cancel() }
        peer.send(content: Data([1]), completion: .contentProcessed { _ in })
        try await captured.received.futureResult.get()
        let payload = Data(repeating: 0x5a, count: 8 * 1024 * 1024)
        try await channel.eventLoop.submit {
            channel.pipeline.fireChannelRead(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(bytes: payload))))
            captured.pending?.fail(ChannelError.eof)
            channel.close(promise: nil)
        }.get()
        var response = Data()
        while true {
            let (data, ended) = await withCheckedContinuation { (continuation: CheckedContinuation<(Data, Bool), Never>) in
                peer.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    continuation.resume(returning: (data ?? Data(), complete || error != nil))
                }
            }
            response.append(data)
            if ended { break }
        }
        #expect(response == payload)
        _ = try? await channel.finish(acceptAlreadyClosed: true)
    }
    @Test("@spec PORTS-5.30: While a TCP bridge drains queued bytes after SSH closes, its tunnel capacity slot shall remain reserved until the TCP connection terminates.", .timeLimit(.minutes(1)))
    func capacityRemainsReservedDuringDrain() async throws {
        let capacity = TunnelCapacity(limit: 1)
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "bridge-capacity-test")
        let channel = NIOAsyncTestingChannel()
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()
        let accepted = channel.eventLoop.makePromise(of: NWConnection.self)
        listener.newConnectionHandler = { accepted.succeed($0) }
        let listening = channel.eventLoop.makePromise(of: Void.self)
        listener.stateUpdateHandler = { state in if case .ready = state { listening.succeed(()) } }
        listener.start(queue: queue)
        try await listening.futureResult.get()
        let connected = SSHTCPBridge.connect(host: "127.0.0.1", port: Int(listener.port!.rawValue), channel: channel, capacity: capacity)
        let peer = try await accepted.futureResult.get()
        peer.start(queue: queue)
        defer { peer.cancel(); listener.cancel() }
        let deadline = Task { try? await Task.sleep(for: .seconds(10)); if !Task.isCancelled { peer.cancel() } }
        defer { deadline.cancel() }
        try await connected.get()
        let payload = Data(repeating: 0x42, count: 8 * 1024 * 1024)
        try await channel.eventLoop.submit {
            channel.pipeline.fireChannelRead(SSHChannelData(type: .channel, data: .byteBuffer(channel.allocator.buffer(bytes: payload))))
            channel.close(promise: nil)
        }.get()
        try await channel.closeFuture.get()
        let prematurelyAvailable = capacity.acquire()
        if prematurelyAvailable { capacity.release() }
        #expect(!prematurelyAvailable)
        var response = Data()
        while true {
            let (data, ended) = await withCheckedContinuation { (continuation: CheckedContinuation<(Data, Bool), Never>) in
                peer.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                    continuation.resume(returning: (data ?? Data(), complete || error != nil))
                }
            }
            response.append(data)
            if ended { break }
        }
        #expect(response == payload)
        var released = false
        for _ in 0..<100 {
            if capacity.acquire() { capacity.release(); released = true; break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(released)
        _ = try? await channel.finish(acceptAlreadyClosed: true)
    }

    @Test(.timeLimit(.minutes(1)))
    func endingAnAdmittedConnectionDoesNotWaitForTheDevice() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let queue = DispatchQueue(label: "bridge-end-test")
        let channel = NIOAsyncTestingChannel()
        let device = UnansweredClose()
        try await channel.pipeline.addHandler(device).get()
        try await channel.connect(to: SocketAddress(ipAddress: "127.0.0.1", port: 1)).get()
        let accepted = channel.eventLoop.makePromise(of: NWConnection.self)
        listener.newConnectionHandler = { accepted.succeed($0) }
        let listening = channel.eventLoop.makePromise(of: Void.self)
        listener.stateUpdateHandler = { state in if case .ready = state { listening.succeed(()) } }
        listener.start(queue: queue)
        try await listening.futureResult.get()
        let end = NIOLockedValueBox<(@Sendable () -> Void)?>(nil)
        let connected = SSHTCPBridge.connect(host: "127.0.0.1", port: Int(listener.port!.rawValue), channel: channel, admit: {
            [loop = channel.eventLoop] stop in
            end.withLockedValue { $0 = stop }
            return loop.makeSucceededVoidFuture()
        })
        let server = try await accepted.futureResult.get()
        server.start(queue: queue)
        defer { server.cancel(); listener.cancel() }
        try await connected.get()
        let endNow = try #require(end.withLockedValue { $0 })
        endNow()
        let expired = NIOLockedValueBox(false)
        let deadline = Task {
            try await Task.sleep(for: .seconds(5))
            expired.withLockedValue { $0 = true }
            server.cancel()
        }
        await withCheckedContinuation { continuation in
            server.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in continuation.resume() }
        }
        deadline.cancel()
        #expect(!expired.withLockedValue { $0 })
        try await channel.pipeline.removeHandler(device).get()
        _ = try? await channel.finish(acceptAlreadyClosed: true)
    }
}

/// A device that never confirms that a channel closed.
private final class UnansweredClose: ChannelOutboundHandler, RemovableChannelHandler, Sendable {
    typealias OutboundIn = SSHChannelData
    func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {}
}

private final class CapturedUpload: ChannelOutboundHandler, @unchecked Sendable {
    typealias OutboundIn = SSHChannelData
    let received: EventLoopPromise<Void>
    var pending: EventLoopPromise<Void>?
    init(loop: EventLoop) { received = loop.makePromise(of: Void.self) }
    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        pending = promise
        received.succeed(())
    }
}
#endif
