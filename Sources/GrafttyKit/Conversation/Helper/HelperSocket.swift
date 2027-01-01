#if os(macOS)
import CryptoKit
import Darwin
import Foundation

/// Carries newline-delimited messages between a helper and the Graftty app.
public final class HelperSocket: @unchecked Sendable {
    public typealias ConnectionHandler = @Sendable (HelperSocketConnection) async -> Void

    private static let maxConnections = 32

    private let path: String
    private let helperBundle: URL
    private let helperSignature = GrafttyAppIdentity.ownSignature()
    private let onConnection: ConnectionHandler
    private let acceptQueue = DispatchQueue(label: "com.graftty.chat-helper.accept")
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var connections: [ObjectIdentifier: HelperSocketConnection] = [:]

    public init(
        sessionID: String,
        helperBundle: URL,
        stateDirectory: URL = AppState.defaultDirectory,
        onConnection: @escaping ConnectionHandler
    ) {
        path = Self.path(sessionID: sessionID, stateDirectory: stateDirectory)
        self.helperBundle = helperBundle
        self.onConnection = onConnection
    }

    deinit { stop() }

    public static func path(sessionID: String, stateDirectory: URL = AppState.defaultDirectory) -> String {
        let key = SHA256.hash(data: Data(sessionID.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return stateDirectory.appendingPathComponent("chat/\(key).sock").path
    }

    public func start() throws {
        try lock.withLock {
            guard listener == nil else { return }
            try FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = try LocalIPC.makeUnixListener(path: path, backlog: 16)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in self?.accept(from: fd) }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source
            source.resume()
        }
    }

    public func stop() {
        let open = lock.withLock { () -> [HelperSocketConnection] in
            guard let listener else { return [] }
            listener.cancel()
            self.listener = nil
            unlink(path)
            return Array(connections.values)
        }
        for connection in open { connection.close() }
    }

    private func accept(from listeningFD: Int32) {
        let fd = Darwin.accept(listeningFD, nil, nil)
        guard fd >= 0 else { return }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, GrafttyPOSIX.configureNoSigPipe(fd) == 0,
              GrafttyPOSIX.peerUserID(fd) == geteuid() else {
            Darwin.close(fd)
            return
        }
        let connection = HelperSocketConnection(fd: fd) { [weak self] in self?.forget($0) }
        let isAdmitted = lock.withLock { () -> Bool in
            guard listener != nil, connections.count < Self.maxConnections else { return false }
            connections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard isAdmitted else { return connection.close() }
        connection.start(
            isGrafttyApp: { [helperBundle, helperSignature] in
                GrafttyAppIdentity.isGrafttyApp($0, helperBundle: helperBundle, helperSignature: helperSignature)
            },
            onGreeted: { [onConnection] connection in Task { await onConnection(connection) } })
    }

    private func forget(_ connection: HelperSocketConnection) {
        lock.withLock { _ = connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }
}

/// The first line in each direction. Only a process that reads the connection
/// after it was checked can return it, so nothing sent earlier counts.
enum HelperSocketGreeting {
    static func line(nonce: [UInt8]) -> Data {
        Data("graftty-chat-helper 1 \(nonce.map { String(format: "%02x", $0) }.joined())".utf8)
    }

    static func random() -> Data {
        line(nonce: (0..<32).map { _ in UInt8.random(in: .min ... .max) })
    }
}

/// One verified connection from the Graftty app.
public final class HelperSocketConnection: @unchecked Sendable {
    private static let maxRequestBytes = 64 * 1024 * 1024
    private static let greetingTimeout: DispatchTimeInterval = .seconds(5)
    private static let sendTimeout: Duration = .seconds(5)

    /// Ends when the connection closes.
    public let requests: AsyncStream<Data>

    private enum Phase { case accepted, greeting(Data), open, closed }

    private let fd: Int32
    private let queue = DispatchQueue(label: "com.graftty.chat-helper.connection")
    private let continuation: AsyncStream<Data>.Continuation
    private let onClosed: @Sendable (HelperSocketConnection) -> Void
    private var onGreeted: (@Sendable (HelperSocketConnection) -> Void)?
    private var phase = Phase.accepted
    private var source: DispatchSourceRead?
    private var peer = audit_token_t()
    private var pending = Data()

    fileprivate init(fd: Int32, onClosed: @escaping @Sendable (HelperSocketConnection) -> Void) {
        self.fd = fd
        self.onClosed = onClosed
        (requests, continuation) = AsyncStream.makeStream()
    }

    /// Queues one message. A peer that stops reading loses its connection.
    public func send(_ message: Data) {
        queue.async { self.write(message) }
    }

    public func close() {
        queue.async { self.finish() }
    }

    fileprivate func start(
        isGrafttyApp: @escaping @Sendable (audit_token_t) -> Bool,
        onGreeted: @escaping @Sendable (HelperSocketConnection) -> Void
    ) {
        queue.async {
            guard case .accepted = self.phase else { return }
            guard let peer = Self.peerToken(self.fd), isGrafttyApp(peer) else { return self.finish() }
            self.peer = peer
            self.onGreeted = onGreeted
            self.beginReading()
            let greeting = HelperSocketGreeting.random()
            self.phase = .greeting(greeting)
            self.write(greeting)
            self.queue.asyncAfter(deadline: .now() + Self.greetingTimeout) {
                if case .greeting = self.phase { self.finish() }
            }
        }
    }

    private func beginReading() {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.read() }
        source.setCancelHandler { [fd] in Darwin.close(fd) }
        self.source = source
        source.resume()
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        let count = recv(fd, &bytes, bytes.count, MSG_DONTWAIT)
        if count < 0, [EAGAIN, EWOULDBLOCK, EINTR].contains(errno) { return }
        guard count > 0, let sender = Self.peerToken(fd), Self.isSameProcess(sender, peer) else { return finish() }
        var unread = bytes[..<count]
        while let newline = unread.firstIndex(of: 10) {
            pending.append(contentsOf: unread[..<newline])
            unread = unread[(newline + 1)...]
            let line = pending
            pending = Data()
            receive(line)
        }
        pending.append(contentsOf: unread)
        if pending.count > Self.maxRequestBytes { finish() }
    }

    private func receive(_ line: Data) {
        switch phase {
        case .greeting(let greeting):
            guard line == greeting else { return finish() }
            phase = .open
            onGreeted?(self)
            onGreeted = nil
        case .open:
            continuation.yield(line)
        case .accepted, .closed:
            break
        }
    }

    private func write(_ message: Data) {
        switch phase {
        case .accepted, .closed: return
        case .greeting, .open: break
        }
        let line = message + [10]
        do {
            try line.withUnsafeBytes { bytes in
                guard let base = bytes.assumingMemoryBound(to: UInt8.self).baseAddress else { return }
                try SocketIO.writeAllSocket(
                    fd: fd, bytes: base, count: bytes.count, deadline: .now.advanced(by: Self.sendTimeout))
            }
        } catch {
            finish()
        }
    }

    private func finish() {
        if case .closed = phase { return }
        phase = .closed
        onGreeted = nil
        pending = Data()
        continuation.finish()
        if let source {
            source.cancel()
        } else {
            Darwin.close(fd)
        }
        source = nil
        onClosed(self)
    }

    /// The kernel looks up the process that used the peer's socket last, at the
    /// time of this call. The answer changes when that process runs another
    /// program or hands the socket on.
    private static func peerToken(_ fd: Int32) -> audit_token_t? {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout.size(ofValue: token))
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout.size(ofValue: token) else { return nil }
        return token
    }

    private static func isSameProcess(_ one: audit_token_t, _ other: audit_token_t) -> Bool {
        withUnsafeBytes(of: one) { one in withUnsafeBytes(of: other) { one.elementsEqual($0) } }
    }
}
#endif
