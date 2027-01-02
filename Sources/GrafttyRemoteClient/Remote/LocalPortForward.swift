#if canImport(Network)
import Foundation
import Network
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOSSH
import GrafttyTunnel

/// Owns a loopback TCP listener forwarding to one fixed destination on a paired host.
public final class LocalPortForward: Sendable {
    public let localPort: UInt16
    private let listener: LocalForwardListener

    private init(localPort: UInt16, listener: LocalForwardListener) {
        self.localPort = localPort
        self.listener = listener
    }
    public func refreshIdleTimeout() -> Bool { listener.refreshIdleTimeout() }
    public func stop() { listener.stop() }
    deinit { listener.stop() }

    static func start(transport: SSHSocketTransport, host: String, port: Int) async throws -> LocalPortForward {
        try Task.checkCancellation()
        // Verify host policy and target reachability before the caller opens a browser.
        let probe = try await transport.openPageChannel(host: host, port: port) { child in
            child.setOption(ChannelOptions.autoRead, value: false)
        }
        try? await probe.close().get()
        try Task.checkCancellation()
        let listener = try LocalForwardListener { socket in
            try await transport.bridge(socket, host: host, port: port, handshakeReply: Data())
        }
        transport.parent.closeFuture.whenComplete { [weak listener] _ in listener?.stop() }
        do {
            let port = try await listener.start()
            try Task.checkCancellation()
            guard transport.parent.isActive else { throw ChannelError.ioOnClosedChannel }
            return LocalPortForward(localPort: port, listener: listener)
        } catch { listener.stop(); throw error }
    }
}

/// NIOSSHHandler is accessed by openChildChannel only on its parent's event loop.
struct SSHSocketTransport: @unchecked Sendable {
    let parent: Channel
    let handler: NIOSSHHandler
    /// Whether to try a refused connection again. Throws if the page must be opened again.
    let askAgain: @Sendable (_ host: String, _ port: Int) async throws -> Bool

    /// A page can stay open longer than the host allows connections without hearing from it.
    func openPageChannel(host: String, port: Int,
                         initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws -> Channel {
        do { return try await openChannel(host: host, port: port, initializer: initializer) }
        // A channel that timed out can still open, and would then close the socket that a retry uses.
        catch let error where !(error is SSHChildChannelOpenError) {
            try Task.checkCancellation()
            guard parent.isActive else { throw error }
            guard try await askAgain(host, port) else { throw error }
            return try await openChannel(host: host, port: port, initializer: initializer)
        }
    }

    func openChannel(host: String, port: Int,
                     initializer: @escaping @Sendable (Channel) -> EventLoopFuture<Void>) async throws -> Channel {
        guard !host.isEmpty, host.utf8.count <= 253, (1...65535).contains(port) else {
            throw ChannelError.inappropriateOperationForState
        }
        return try await openChildChannel(parentChannel: parent, parentHandler: handler,
            channelType: .directTCPIP(.init(targetHost: host, targetPort: port,
                originatorAddress: try SocketAddress(ipAddress: "127.0.0.1", port: 0))),
            closeParentOnTimeout: false) { child, _ in initializer(child) }
    }

    func bridge(_ socket: NWConnection, host: String, port: Int, handshakeReply: Data) async throws -> Channel {
        let latest = NIOLockedValueBox<SSHTCPBridge?>(nil)
        // The server can answer and close before this task resumes, so each channel gets its bridge before it opens.
        let child = try await openPageChannel(host: host, port: port) { channel in
            let bridge = SSHTCPBridge(connection: socket, startsConnection: false)
            latest.withLockedValue { $0 = bridge }
            return channel.setOption(ChannelOptions.autoRead, value: false).flatMap { channel.pipeline.addHandler(bridge) }
        }
        do {
            try Task.checkCancellation()
            if !handshakeReply.isEmpty {
                try await BrowserProxy.send(handshakeReply, to: socket)
            }
            try await child.eventLoop.submit { latest.withLockedValue { $0 }?.activate() }.get()
            try Task.checkCancellation()
            return child
        } catch { child.close(promise: nil); socket.cancel(); throw error }
    }
}

/// All mutable state is confined to queue; tasks return results through that queue.
final class LocalForwardListener: @unchecked Sendable {
    private let queue = DispatchQueue(label: "graftty.local-port-forward")
    private let listener: NWListener
    private let connect: @Sendable (NWConnection) async throws -> Channel
    private var ready: CheckedContinuation<UInt16, Error>?
    private var sockets: [UUID: NWConnection] = [:]
    private var channels: [UUID: Channel] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var stopped = false
    private let idleTimeout: DispatchTimeInterval
    private var idleTimer: DispatchSourceTimer?

    /// The default browser doesn't say when a tab closes.
    static let openPageTimeout = DispatchTimeInterval.seconds(8 * 60 * 60)

    var isActive: Bool { queue.sync { !stopped } }

    func refreshIdleTimeout() -> Bool {
        queue.sync {
            guard !stopped else { return false }
            if sockets.isEmpty { scheduleIdleStop() }
            return true
        }
    }

    init(idleTimeout: DispatchTimeInterval = openPageTimeout, connect: @escaping @Sendable (NWConnection) async throws -> Channel) throws {
        self.connect = connect
        self.idleTimeout = idleTimeout
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !stopped else { continuation.resume(throwing: CancellationError()); return }
                    ready = continuation
                    listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            if let port = self.listener.port {
                                self.scheduleIdleStop()
                                self.ready?.resume(returning: port.rawValue)
                                self.ready = nil
                            }
                        case .failed(let error):
                            self.ready?.resume(throwing: error)
                            self.ready = nil
                            self.stopOnQueue()
                        case .cancelled: self.stopOnQueue()
                        default: break
                        }
                    }
                    listener.newConnectionHandler = { [weak self] socket in
                        guard let self else { socket.cancel(); return }
                        self.accept(socket)
                    }
                    listener.start(queue: queue)
                    queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self, self.ready != nil else { return }
                        self.ready?.resume(throwing: ChannelError.connectTimeout(.seconds(10)))
                        self.ready = nil
                        self.stopOnQueue()
                    }
                }
            }
        } onCancel: { self.stop() }
    }

    func stop() { queue.async { self.stopOnQueue() } }
    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        idleTimer?.cancel()
        idleTimer = nil
        ready?.resume(throwing: CancellationError())
        ready = nil
        listener.newConnectionHandler = nil
        listener.stateUpdateHandler = nil
        listener.cancel()
        for id in Array(sockets.keys) { remove(id) }
    }

    private func remove(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        channels.removeValue(forKey: id)?.close(promise: nil)
        if let socket = sockets.removeValue(forKey: id) {
            socket.stateUpdateHandler = nil
            socket.cancel()
            if sockets.isEmpty && !stopped { scheduleIdleStop() }
        }
    }

    private func scheduleIdleStop() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + idleTimeout)
        timer.setEventHandler { [weak self] in
            guard let self, self.sockets.isEmpty else { return }
            self.stopOnQueue()
        }
        idleTimer = timer
        timer.activate()
    }

    private func accept(_ socket: NWConnection) {
        guard !stopped, sockets.count < 32 else { socket.cancel(); return }
        idleTimer?.cancel()
        idleTimer = nil
        let id = UUID()
        sockets[id] = socket
        socket.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed: self?.remove(id)
            default: break
            }
        }
        socket.start(queue: queue)
        tasks[id] = Task { [weak self, connect] in
            do {
                let channel = try await connect(socket)
                guard let self else { channel.close(promise: nil); socket.cancel(); return }
                self.queue.async { [self] in
                    guard !self.stopped, self.sockets[id] != nil else { channel.close(promise: nil); return }
                    self.tasks[id] = nil
                    self.channels[id] = channel
                    channel.closeFuture.whenComplete { [weak self] _ in
                        guard let self else { return }
                        self.queue.async {
                            // The bridge owns graceful TCP EOF after its queued
                            // writes drain. Keep tracking the socket until then.
                            self.channels[id] = nil
                        }
                    }
                }
            } catch {
                socket.cancel()
                guard let self else { return }
                self.queue.async {
                    if error is PageAccess.Ended { self.stopOnQueue() } else { self.remove(id) }
                }
            }
        }
    }
}
#endif
