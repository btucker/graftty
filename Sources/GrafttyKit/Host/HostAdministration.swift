import Foundation
import GrafttyProtocol
import NIO
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum HostAdminRequest: Codable, Sendable, Equatable {
    case status
    case doctor
    case registerRepository(path: String)
    case tailcatEndpoint
    case createInvite
}

public struct HostStatus: Codable, Sendable, Equatable {
    public let running: Bool
    public let socketPath: String
    public let stateDirectory: String
    public let repositoryCount: Int
    public let paneCount: Int
    public let sshPort: Int
    public let httpPort: Int
    public let drain: HostDrainRecord?
    public let interruptionObservedAt: Date?
    public let interruptionError: String?
    /// Whether the Tailcat listener is up; nil from a runner that predates it.
    /// The address is a secret and never appears here.
    public let tailcat: Bool?
    public init(running: Bool, configuration: HostConfiguration, repositoryCount: Int, paneCount: Int, drain: HostDrainRecord? = nil,
                interruptionObservedAt: Date? = nil, interruptionError: String? = nil, tailcat: Bool? = nil) {
        self.running = running; socketPath = configuration.socketPath
        stateDirectory = configuration.stateDirectory.path
        self.repositoryCount = repositoryCount; self.paneCount = paneCount
        sshPort = configuration.sshPort; httpPort = configuration.httpPort
        self.drain = drain
        self.interruptionObservedAt = interruptionObservedAt; self.interruptionError = interruptionError
        self.tailcat = tailcat
    }
}

public enum HostAdminResponse: Codable, Sendable, Equatable {
    case status(HostStatus)
    case doctor(HostToolAvailability)
    case repository(RepoEntry)
    case error(String)
    case tailcatEndpoint(TailcatEndpoint?)
    case invite(RunnerInvite)
    case ok
}

/// Private Unix-domain transport for executable administration. The ordinary
/// graftty CLI continues to use SocketServer's existing wire protocol.
public final class HostAdministrationServer {
    public typealias Handler = @Sendable (HostAdminRequest) async -> HostAdminResponse
    private let socketPath: String
    private let handler: Handler
    private let maxClients: Int
    private let readTimeout: TimeAmount
    private var group: MultiThreadedEventLoopGroup?
    private var channel: Channel?
    private var clients: ClientLimit?
    public convenience init(configuration: HostConfiguration, handler: @escaping Handler) {
        self.init(configuration: configuration, maxClients: 32, readTimeout: .seconds(5), handler: handler)
    }

    init(configuration: HostConfiguration, maxClients: Int, readTimeout: TimeAmount, handler: @escaping Handler) {
        socketPath = Self.socketPath(configuration: configuration)
        self.maxClients = maxClients
        self.readTimeout = readTimeout
        self.handler = handler
    }
    public static func socketPath(configuration: HostConfiguration) -> String {
        configuration.runtimeDirectory.appendingPathComponent("host-admin.sock").path
    }
    public func start() throws {
        guard channel == nil else { return }
        let fd = try LocalIPC.makeUnixListener(path: socketPath, backlog: 32)
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let clients = ClientLimit(maxClients: maxClients)
        let handler = handler
        let readTimeout = readTimeout
        do {
            channel = try ServerBootstrap(group: group)
                .serverChannelOption(ChannelOptions.backlog, value: 32)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        let pipeline = channel.pipeline.syncOperations
                        let trusted = try pipeline.withUnsafeTransportIfAvailable(of: Int32.self) { fd in
                            fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && GrafttyPOSIX.peerUserID(fd) == geteuid()
                        }
                        guard trusted == true, let lease = clients.acquire() else {
                            throw HostRuntimeError.busy("Host administration connection rejected")
                        }
                        try pipeline.addHandler(ByteToMessageHandler(HostLineDecoder(maxLength: 65536)))
                        try pipeline.addHandler(RequestHandler(handler: handler, clients: clients, lease: lease, readTimeout: readTimeout))
                    }
                }
                .withBoundSocket(fd).wait()
            self.group = group
            self.clients = clients
        } catch {
            try? group.syncShutdownGracefully()
            unlink(socketPath)
            throw error
        }
    }

    public func stop() {
        guard let channel else { return }
        self.channel = nil
        let clients = self.clients
        self.clients = nil
        let group = self.group
        self.group = nil
        try? channel.close().wait()
        if let clients {
            let (activeChannels, activeTasks) = clients.beginShutdown()
            for task in activeTasks { task.cancel() }
            for child in activeChannels { try? child.close().wait() }
        }
        try? group?.syncShutdownGracefully()
        unlink(socketPath)
    }

    private final class ClientLimit: @unchecked Sendable {
        final class Lease: Sendable {
            private let limit: ClientLimit
            init(limit: ClientLimit) { self.limit = limit }
            deinit { limit.lock.withLock { limit.active -= 1 } }
        }

        private let lock = NSLock()
        private let maxClients: Int
        private var active = 0
        private var stopped = false
        private var channels: [ObjectIdentifier: Channel] = [:]
        private var tasks: [UUID: Task<Void, Never>] = [:]

        init(maxClients: Int) { self.maxClients = maxClients }

        func acquire() -> Lease? {
            lock.withLock {
                guard !stopped, active < maxClients else { return nil }
                active += 1
                return Lease(limit: self)
            }
        }

        func registerChannel(_ channel: Channel) -> Bool {
            lock.withLock {
                guard !stopped else { return false }
                channels[ObjectIdentifier(channel)] = channel
                return true
            }
        }

        func unregisterChannel(_ channel: Channel) {
            lock.withLock {
                _ = channels.removeValue(forKey: ObjectIdentifier(channel))
            }
        }

        func registerTask(id: UUID, _ task: Task<Void, Never>) -> Bool {
            lock.withLock {
                guard !stopped else { return false }
                tasks[id] = task
                return true
            }
        }

        func unregisterTask(id: UUID) {
            lock.withLock {
                _ = tasks.removeValue(forKey: id)
            }
        }

        /// Runs `body` while holding the shutdown gate so off-loop response tasks
        /// cannot enqueue onto an EventLoop once `stop()` begins shutting it down.
        func withOpenEventLoop(_ body: () -> Void) {
            lock.withLock {
                guard !stopped else { return }
                body()
            }
        }

        func beginShutdown() -> (channels: [Channel], tasks: [Task<Void, Never>]) {
            lock.withLock {
                stopped = true
                let activeChannels = Array(channels.values)
                let activeTasks = Array(tasks.values)
                tasks.removeAll()
                return (activeChannels, activeTasks)
            }
        }
    }

    public static func request(_ request: HostAdminRequest, configuration: HostConfiguration) async throws -> HostAdminResponse {
        try await requestWithPeer(request, configuration: configuration, timeout: 35).response
    }

    package static func requestWithPeer(_ request: HostAdminRequest, configuration: HostConfiguration,
                                        timeout: Int = 3) async throws -> (response: HostAdminResponse, pid: pid_t?) {
        let path = socketPath(configuration: configuration)
        let encoded = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try Self.withConnection(path: path, timeout: timeout) { fd in
                        // Darwin loses LOCAL_PEERPID when the server closes after its reply.
                        let pid = GrafttyPOSIX.peerProcessID(fd)
                        return (try Self.exchange(encoded: encoded, fd: fd), pid)
                    }
                })
            }
        }
    }

    package static func controlSocketPeer(configuration: HostConfiguration) -> pid_t? {
        try? withConnection(path: configuration.socketPath, timeout: 3) { GrafttyPOSIX.peerProcessID($0) }
    }

    private static func withConnection<T>(path: String, timeout: Int, body: (Int32) throws -> T) throws -> T {
        var address = try LocalIPC.unixAddress(path)
        let parent = try LocalIPC.openOwnedDirectory((path as NSString).deletingLastPathComponent)
        defer { close(parent) }
        let fd = GrafttyPOSIX.socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = GrafttyPOSIX.close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = GrafttyPOSIX.configureNoSigPipe(fd)
        var sendTimeout = timeval(tv_sec: min(5, timeout), tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        var receiveTimeout = timeval(tv_sec: timeout, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &receiveTimeout, socklen_t(MemoryLayout<timeval>.size))
        while true {
            let rc = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    GrafttyPOSIX.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if rc == 0 { break }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK {
                throw HostRuntimeError.invalid("host administration timed out")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ECONNREFUSED)
        }
        guard GrafttyPOSIX.peerUserID(fd) == geteuid() else { throw POSIXError(.EACCES) }
        return try body(fd)
    }

    private static func exchange(encoded: Data, fd: Int32) throws -> HostAdminResponse {
        var payload = encoded
        payload.append(10)
        do {
            try payload.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                try SocketIO.writeAll(fd: fd, bytes: base, count: bytes.count)
            }
        } catch let error as POSIXError where error.code == .EAGAIN || error.code == .EWOULDBLOCK {
            throw HostRuntimeError.invalid("host administration timed out")
        } catch {
            if errno == EAGAIN || errno == EWOULDBLOCK {
                throw HostRuntimeError.invalid("host administration timed out")
            }
            throw error
        }
        let maxLength = 1_048_576
        var responseBytes = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { GrafttyPOSIX.read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw HostRuntimeError.invalid("host administration timed out")
                }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 {
                throw HostRuntimeError.invalid("host closed administration socket")
            }
            if let newline = chunk[0..<count].firstIndex(of: 10) {
                responseBytes.append(contentsOf: chunk[0..<newline])
                guard responseBytes.count <= maxLength else {
                    throw HostRuntimeError.invalid("administration frame too large")
                }
                return try JSONDecoder().decode(HostAdminResponse.self, from: responseBytes)
            }
            responseBytes.append(contentsOf: chunk[0..<count])
            guard responseBytes.count <= maxLength else {
                throw HostRuntimeError.invalid("administration frame too large")
            }
        }
    }

    private final class RequestHandler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        private enum Mode { case initial, awaitingHTTPHeaders(count: Int), dispatched }
        private let handler: Handler
        private let clients: ClientLimit
        private let lease: ClientLimit.Lease
        private let readTimeout: TimeAmount
        private var readDeadline: Scheduled<Void>?
        private var responseDeadline: Scheduled<Void>?
        private var writeDeadline: Scheduled<Void>?
        private var mode: Mode = .initial

        init(handler: @escaping Handler, clients: ClientLimit, lease: ClientLimit.Lease, readTimeout: TimeAmount) {
            self.handler = handler
            self.clients = clients
            self.lease = lease
            self.readTimeout = readTimeout
        }

        func handlerAdded(context: ChannelHandlerContext) {
            let channel = context.channel
            guard clients.registerChannel(channel) else {
                channel.close(promise: nil)
                return
            }
            readDeadline = channel.eventLoop.scheduleTask(in: readTimeout) { channel.close(promise: nil) }
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            clients.unregisterChannel(context.channel)
            cancelDeadlines()
        }

        private func cancelDeadlines() {
            readDeadline?.cancel()
            readDeadline = nil
            responseDeadline?.cancel()
            responseDeadline = nil
            writeDeadline?.cancel()
            writeDeadline = nil
        }

        private func finishResponse(channel: Channel) {
            cancelDeadlines()
            channel.close(promise: nil)
        }

        private func respond(
            to request: HostAdminRequest,
            context: ChannelHandlerContext,
            encode: @escaping @Sendable (HostAdminResponse) throws -> ByteBuffer
        ) {
            readDeadline?.cancel()
            readDeadline = nil
            let channel = context.channel
            let bound = NIOLoopBound(self, eventLoop: channel.eventLoop)
            responseDeadline = channel.eventLoop.scheduleTask(in: .seconds(40)) { channel.close(promise: nil) }
            let taskID = UUID()
            let clients = self.clients
            let task = Task { [handler, lease] in
                defer {
                    clients.unregisterTask(id: taskID)
                    withExtendedLifetime(lease) {}
                }
                let response = await handler(request)
                guard !Task.isCancelled, let bytes = try? encode(response) else {
                    clients.withOpenEventLoop {
                        channel.eventLoop.execute {
                            bound.value.finishResponse(channel: channel)
                        }
                    }
                    return
                }
                clients.withOpenEventLoop {
                    channel.eventLoop.execute {
                        let handler = bound.value
                        guard channel.isActive else {
                            handler.finishResponse(channel: channel)
                            return
                        }
                        handler.writeDeadline = channel.eventLoop.scheduleTask(in: .seconds(5)) {
                            channel.close(promise: nil)
                        }
                        channel.writeAndFlush(bytes).whenComplete { _ in
                            bound.value.finishResponse(channel: channel)
                        }
                    }
                }
            }
            if !clients.registerTask(id: taskID, task) {
                task.cancel()
            }
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let payload = Data(unwrapInboundIn(data).readableBytesView)
            switch mode {
            case .dispatched:
                return
            case .awaitingHTTPHeaders(let count):
                if payload.isEmpty || payload == Data([0x0D]) {
                    mode = .dispatched
                    respondToHealthProbe(context: context)
                } else if count >= 64 {
                    context.close(promise: nil)
                } else {
                    mode = .awaitingHTTPHeaders(count: count + 1)
                }
                return
            case .initial:
                if Self.isHTTPHealthProbe(payload) {
                    // Wait for the blank line ending HTTP headers so closing the
                    // Unix socket does not race the client's remaining header writes.
                    mode = .awaitingHTTPHeaders(count: 0)
                    return
                }
                if payload == Data("GET /health".utf8) || payload == Data("GET /health\r".utf8) {
                    mode = .dispatched
                    respondToHealthProbe(context: context)
                    return
                }
                mode = .dispatched
                guard let request = try? JSONDecoder().decode(HostAdminRequest.self, from: payload) else {
                    context.close(promise: nil); return
                }
                respond(to: request, context: context) { response in
                    var bytes = try JSONEncoder().encode(response)
                    bytes.append(10)
                    return ByteBuffer(bytes: bytes)
                }
            }
        }
        func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

        private func respondToHealthProbe(context: ChannelHandlerContext) {
            respond(to: .status, context: context) { response in
                let running: Bool
                if case .status(let status) = response { running = status.running } else { running = false }
                let reply = running
                    ? "HTTP/1.0 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    : "HTTP/1.0 503 Service Unavailable\r\nContent-Length: 11\r\nConnection: close\r\n\r\nunavailable"
                return ByteBuffer(string: reply)
            }
        }

        private static func isHTTPHealthProbe(_ payload: Data) -> Bool {
            payload.starts(with: Data("GET /health HTTP/".utf8))
        }
    }
}

private struct HostLineDecoder: ByteToMessageDecoder {
    typealias InboundOut = ByteBuffer
    let maxLength: Int
    mutating func decode(context: ChannelHandlerContext, buffer: inout ByteBuffer) throws -> DecodingState {
        if let newline = buffer.readableBytesView.firstIndex(of: 10) {
            let count = newline - buffer.readerIndex
            guard count <= maxLength else { throw HostRuntimeError.invalid("administration frame too large") }
            if let frame = buffer.readSlice(length: count) { context.fireChannelRead(wrapInboundOut(frame)) }
            buffer.moveReaderIndex(forwardBy: 1)
            return .continue
        }
        guard buffer.readableBytes <= maxLength else { throw HostRuntimeError.invalid("administration frame too large") }
        return .needMoreData
    }
}
