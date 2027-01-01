#if os(macOS)
import CryptoKit
import Darwin
import Foundation

public enum HelperSocketError: Error { case signatureUnreadable, refusedByHelper }

/// Carries newline-delimited messages between a helper and the Graftty app.
public final class HelperSocket: @unchecked Sendable {
    public typealias ConnectionHandler = @Sendable (HelperSocketConnection) async -> Void

    private static let maxConnections = 32

    private let path: String
    private let helperBundle: URL
    private let helperSignature: GrafttyAppIdentity.HelperSignature
    private let onConnection: ConnectionHandler
    let acceptQueue = DispatchQueue(label: "com.graftty.chat-helper.accept")
    private let lock = NSLock()
    private var listener: DispatchSourceRead?
    private var socketFileNumber: UInt64?
    private var connections: [ObjectIdentifier: HelperSocketConnection] = [:]

    public convenience init(
        sessionID: String,
        helperBundle: URL,
        stateDirectory: URL = AppState.defaultDirectory,
        onConnection: @escaping ConnectionHandler
    ) {
        self.init(
            sessionID: sessionID, helperBundle: helperBundle, stateDirectory: stateDirectory,
            helperSignature: GrafttyAppIdentity.ownSignature(), onConnection: onConnection)
    }

    init(
        sessionID: String,
        helperBundle: URL,
        stateDirectory: URL,
        helperSignature: GrafttyAppIdentity.HelperSignature,
        onConnection: @escaping ConnectionHandler
    ) {
        path = Self.path(sessionID: sessionID, stateDirectory: stateDirectory)
        self.helperBundle = helperBundle
        self.helperSignature = helperSignature
        self.onConnection = onConnection
    }

    /// This can run on a connection's queue, where waiting would never end.
    deinit { closeEverything() }

    public static func path(sessionID: String, stateDirectory: URL = AppState.defaultDirectory) -> String {
        let key = SHA256.hash(data: Data(sessionID.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return stateDirectory.appendingPathComponent("chat/\(key).sock").path
    }

    public func start() throws {
        guard helperSignature != .unreadable else { throw HelperSocketError.signatureUnreadable }
        try lock.withLock {
            guard listener == nil else { return }
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = try withSocketFileLocked {
                let fd = try LocalIPC.makeUnixListener(path: path, backlog: 16)
                socketFileNumber = currentSocketFileNumber()
                return fd
            }
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in self?.accept(from: fd) }
            source.setCancelHandler { Darwin.close(fd) }
            listener = source
            source.resume()
        }
    }

    /// The process can exit once this returns: queued messages are sent, unless
    /// the app stopped reading, and no socket file is left.
    public func stop() {
        for connection in closeEverything() { connection.waitUntilClosed() }
    }

    @discardableResult
    private func closeEverything() -> [HelperSocketConnection] {
        let open = lock.withLock { () -> [HelperSocketConnection] in
            guard let listener else { return Array(connections.values) }
            listener.cancel()
            self.listener = nil
            try? withSocketFileLocked {
                let wasReplaced = currentSocketFileNumber() != socketFileNumber
                if !wasReplaced { unlink(path) }
            }
            return Array(connections.values)
        }
        for connection in open { connection.close() }
        return open
    }

    private var directory: String { (path as NSString).deletingLastPathComponent }

    /// Without this, a helper that stops can remove the socket of one that
    /// replaces it at the same moment.
    private func withSocketFileLocked<T>(_ body: () throws -> T) throws -> T {
        let fileLock = try ExclusiveFileLock(url: URL(fileURLWithPath: directory + ".lock"))
        return try withExtendedLifetime(fileLock, body)
    }

    private func currentSocketFileNumber() -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.systemFileNumber] as? UInt64
    }

    private func accept(from listeningFD: Int32) {
        guard let fd = HelperSocketConnection.accept(from: listeningFD) else { return }
        let connection = HelperSocketConnection(fd: fd) { [weak self] in self?.forget($0) }
        let isAdmitted = lock.withLock { () -> Bool in
            guard listener != nil, connections.count < Self.maxConnections else { return false }
            connections[ObjectIdentifier(connection)] = connection
            return true
        }
        guard isAdmitted else { return connection.close() }
        connection.start(
            directory: directory,
            isGrafttyApp: { [helperBundle, helperSignature] in
                GrafttyAppIdentity.isGrafttyApp($0, helperBundle: helperBundle, helperSignature: helperSignature)
            },
            onGreeted: { [onConnection] connection in Task { await onConnection(connection) } })
    }

    private func forget(_ connection: HelperSocketConnection) {
        lock.withLock { _ = connections.removeValue(forKey: ObjectIdentifier(connection)) }
    }
}

/// The only line on the first connection. It names a socket in the same folder,
/// where the app must connect again to be heard.
enum HelperSocketGreeting {
    private static let prefix = "graftty-chat-helper 1 "

    static func line(returnSocket: String) -> Data { Data((prefix + returnSocket).utf8) }

    static func returnSocket(in line: Data) -> String? {
        let text = String(decoding: line, as: UTF8.self)
        guard text.hasPrefix(prefix) else { return nil }
        let name = String(text.dropFirst(prefix.count))
        return name.wholeMatch(of: #/[0-9a-f]{16}\.sock/#) == nil ? nil : name
    }

    static func randomReturnSocket() -> String {
        (0..<8).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined() + ".sock"
    }
}

/// The app's side of the greeting.
enum HelperSocketClient {
    /// Blocks while the helper checks this process. Keep the connection open
    /// until the helper answers: it drops what it reads after the sender left,
    /// because the kernel no longer says who sent it.
    static func connect(to path: String, patience: Duration = .seconds(30)) throws -> Int32 {
        let first = try open(path)
        defer { Darwin.close(first) }
        var timeout = timeval(tv_sec: Int(patience.components.seconds), tv_usec: 0)
        setsockopt(first, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard let name = HelperSocketGreeting.returnSocket(in: try readLine(first)) else { throw HelperSocketError.refusedByHelper }
        return try open(((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name))
    }

    private static func open(_ path: String) throws -> Int32 {
        var address = try LocalIPC.unixAddress(path)
        let fd = try unsharedSocket()
        let isConnected = GrafttyPOSIX.configureNoSigPipe(fd) == 0
            && withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            } == 0
        guard isConnected else {
            let error = LocalIPC.posixError()
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    /// macOS can't create a socket that is close-on-exec from the start. A
    /// program that starts before it is marked inherits it, and could speak as
    /// the app once it is connected.
    static func unsharedSocket(
        create: () -> Int32 = { Darwin.socket(AF_UNIX, SOCK_STREAM, 0) }
    ) throws -> Int32 {
        for _ in 0..<1_000 {
            let fd = create()
            guard fd >= 0 else { throw LocalIPC.posixError() }
            // The helper refuses a socket that isn't close-on-exec.
            if fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, isHeldOnlyHere(fd) { return fd }
            Darwin.close(fd)
            usleep(1_000)
        }
        throw POSIXError(.EBUSY)
    }

    private static func isHeldOnlyHere(_ fd: Int32) -> Bool {
        guard let socket = DarwinLibprocSocketScanner.socket(ofPID: getpid(), descriptor: fd) else { return false }
        return socket.pfi.fi_status & UInt32(PROC_FP_SHARED) == 0
    }

    private static func readLine(_ fd: Int32) throws -> Data {
        var line = Data()
        var byte: UInt8 = 0
        while line.count < 128 {
            let count = Darwin.recv(fd, &byte, 1, 0)
            guard count >= 0 else { throw errno == EAGAIN ? POSIXError(.ETIMEDOUT) : LocalIPC.posixError() }
            if count == 0 || byte == 10 { break }
            line.append(byte)
        }
        return line
    }
}

/// One verified connection from the Graftty app.
public final class HelperSocketConnection: @unchecked Sendable {
    private static let maxRequestBytes = 64 * 1024 * 1024
    private static let greetingTimeout: DispatchTimeInterval = .seconds(5)
    private static let sendTimeout: Duration = .seconds(5)

    /// Ends when the connection closes.
    public let requests: AsyncStream<Data>

    private enum Phase { case accepted, greeted, open, closed }

    private var fd: Int32
    private let queue = DispatchQueue(label: "com.graftty.chat-helper.connection")
    private let continuation: AsyncStream<Data>.Continuation
    private let onClosed: @Sendable (HelperSocketConnection) -> Void
    private var onGreeted: (@Sendable (HelperSocketConnection) -> Void)?
    private var phase = Phase.accepted
    private var source: DispatchSourceRead?
    private var returnSocket: (path: String, listener: DispatchSourceRead)?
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

    fileprivate func waitUntilClosed() {
        queue.sync {}
    }

    static func accept(from listeningFD: Int32) -> Int32? {
        let fd = Darwin.accept(listeningFD, nil, nil)
        guard fd >= 0 else { return nil }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, GrafttyPOSIX.configureNoSigPipe(fd) == 0,
              GrafttyPOSIX.peerUserID(fd) == geteuid() else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    fileprivate func start(
        directory: String,
        isGrafttyApp: @escaping @Sendable (audit_token_t) -> Bool,
        onGreeted: @escaping @Sendable (HelperSocketConnection) -> Void
    ) {
        queue.async {
            guard case .accepted = self.phase else { return }
            guard let peer = Self.peerToken(self.fd), isGrafttyApp(peer) else { return self.finish() }
            self.peer = peer
            self.onGreeted = onGreeted
            self.greet(directory: directory)
            self.queue.asyncAfter(deadline: .now() + Self.greetingTimeout) {
                if case .greeted = self.phase { self.finish() }
            }
        }
    }

    /// A process can leave this connection to a child and turn into the app,
    /// whose log may go to it. The kernel then names the app as the sender of
    /// what the child wrote. So requests come over a second connection, which
    /// only a socket that the app made itself can open.
    private func greet(directory: String) {
        let name = HelperSocketGreeting.randomReturnSocket()
        let path = (directory as NSString).appendingPathComponent(name)
        guard let listeningFD = try? LocalIPC.makeUnixListener(path: path, backlog: 16) else { return finish() }
        let listener = DispatchSource.makeReadSource(fileDescriptor: listeningFD, queue: queue)
        listener.setEventHandler { [weak self] in self?.acceptReturn(from: listeningFD) }
        listener.setCancelHandler { Darwin.close(listeningFD) }
        returnSocket = (path, listener)
        listener.resume()
        phase = .greeted
        write(HelperSocketGreeting.line(returnSocket: name))
    }

    private func acceptReturn(from listeningFD: Int32) {
        guard let returned = Self.accept(from: listeningFD) else { return }
        guard case .greeted = phase, Self.isOtherEnd(of: returned, madeBy: pid_t(bitPattern: peer.val.5)),
              let sender = Self.peerToken(returned), Self.isSameProcess(sender, peer) else {
            Darwin.close(returned)
            return
        }
        Darwin.close(fd)
        fd = returned
        closeReturnSocket()
        beginReading()
        phase = .open
        onGreeted?(self)
        onGreeted = nil
    }

    private func closeReturnSocket() {
        guard let returnSocket else { return }
        unlink(returnSocket.path)
        returnSocket.listener.cancel()
        self.returnSocket = nil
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
            continuation.yield(pending)
            pending = Data()
        }
        pending.append(contentsOf: unread)
        if pending.count > Self.maxRequestBytes { finish() }
    }

    private func write(_ message: Data) {
        switch phase {
        case .accepted, .closed: return
        case .greeted, .open: break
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
        closeReturnSocket()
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

    /// A process can also leave an unconnected socket to a child and turn into
    /// the app. Once the child connects it, the app's log vouches for the child.
    /// Turning into the app closes every close-on-exec descriptor, so a socket
    /// that the app holds only through such descriptors is its own.
    static func isOtherEnd(of fd: Int32, madeBy pid: pid_t) -> Bool {
        guard let end = DarwinLibprocSocketScanner.socket(ofPID: getpid(), descriptor: fd) else { return false }
        let descriptors = DarwinLibprocSocketScanner.sockets(ofPID: pid)
            .filter { $0.psi.soi_so == end.psi.soi_proto.pri_un.unsi_conn_so }
        return !descriptors.isEmpty && descriptors.allSatisfy { $0.pfi.fi_status & UInt32(PROC_FP_CLEXEC) != 0 }
    }

    private static func isSameProcess(_ one: audit_token_t, _ other: audit_token_t) -> Bool {
        withUnsafeBytes(of: one) { one in withUnsafeBytes(of: other) { one.elementsEqual($0) } }
    }
}
#endif
