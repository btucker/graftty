#if os(macOS)
import Foundation
import GrafttyProtocol
import Network
import Testing
@testable import GrafttyRemoteClient

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SignInForwardsTests {
    /// Every sleep lasts until the test ends it.
    @MainActor
    private final class Sleeper {
        private var pending: [(duration: Duration, wake: CheckedContinuation<Void, Never>)] = []
        var durations: [Duration] { pending.map(\.duration) }
        nonisolated var sleep: SignInForwards.Sleep { { await self.wait($0) } }
        private func wait(_ duration: Duration) async { await withCheckedContinuation { pending.append((duration, $0)) } }
        func wake(_ duration: Duration) {
            let waking = pending.filter { $0.duration == duration }
            pending.removeAll { $0.duration == duration }
            waking.forEach { $0.wake.resume() }
        }
        func wakeAll() { durations.forEach(wake) }
    }

    /// Holds a loopback port the way another program would.
    private final class Holder {
        private let descriptor: Int32
        let port: UInt16
        init(_ port: UInt16 = 0) throws {
            descriptor = socket(AF_INET, SOCK_STREAM, 0)
            // Ignore closed connections that the system still remembers, but not a listener.
            var reuse: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let descriptor = descriptor
            let bound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            guard bound else { close(descriptor); throw POSIXError(.EADDRINUSE) }
            self.port = UInt16(bigEndian: address.sin_port)
        }
        func release() { close(descriptor) }
    }

    private static func freePort() throws -> UInt16 {
        let holder = try Holder()
        defer { holder.release() }
        return holder.port
    }

    private static func link(_ host: String, _ port: UInt16) throws -> URL {
        try #require(URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2F\(host)%3A\(port)%2Fcallback"))
    }

    /// Answers with the host address that the callback was forwarded to.
    private static let answer: LoopbackForwards.Connector = { socket, host, port, reply in
        #expect(reply.isEmpty)
        try await BrowserProxy.send(Data("\(host):\(port)".utf8), to: socket)
        socket.cancel()
    }

    private static func get(_ host: String, _ port: UInt16) async -> String? {
        let socket = NWConnection(host: .init(host), port: .init(rawValue: port)!, using: .tcp)
        defer { socket.cancel() }
        socket.start(queue: DispatchQueue(label: "sign-in-forwards.test"))
        let deadline = Task { try await Task.sleep(for: .seconds(3)); socket.cancel() }
        defer { deadline.cancel() }
        let data: Data? = await withCheckedContinuation { continuation in
            socket.receive(minimumIncompleteLength: 1, maximumLength: 100) { data, _, _, _ in continuation.resume(returning: data) }
        }
        return data.map { String(decoding: $0, as: UTF8.self) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition not met in time")
    }

    @Test("@spec PORTS-5.91: When this device opens a sign-in page for a host, the application shall forward exactly the return address's port, on loopback only and at each address that localhost names, to the return address the host approved.")
    func forwardsTheReturnAddress() async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        let port = try Self.freePort(), host = UUID()
        let id = try await forwards.open(Self.link("localhost", port), callbackHost: "127.0.0.1", hostID: host, connect: Self.answer)
        #expect(await Self.get("127.0.0.1", port) == "127.0.0.1:\(port)")
        #expect(await Self.get("::1", port) == "127.0.0.1:\(port)")
        // A loopback listener leaves the port free on the device's other addresses, where nothing answers.
        forwards.close(id)
        #expect(forwards.isEmpty)
        sleeper.wakeAll()
    }

    @Test("@spec PORTS-5.92: If something on this device already uses a sign-in page's return port, then the application shall report it without forwarding another port.")
    func busyPortIsReported() async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        let holder = try Holder()
        for name in ["localhost", "127.0.0.1"] {
            await #expect(throws: (any Error).self) {
                _ = try await forwards.open(Self.link(name, holder.port), callbackHost: "127.0.0.1", hostID: UUID(), connect: Self.answer)
            }
        }
        #expect(forwards.isEmpty)
        #expect(sleeper.durations.isEmpty)
        holder.release()
        let id = try await forwards.open(Self.link("localhost", holder.port), callbackHost: "::1", hostID: UUID(), connect: Self.answer)
        #expect(await Self.get("127.0.0.1", holder.port) == "::1:\(holder.port)")
        forwards.close(id)
        sleeper.wakeAll()
    }

    @Test("@spec PORTS-5.93: When a sign-in page's return address was last used a minute ago, its host's 15-minute approval ends, or the host disconnects, the application shall stop forwarding that address.")
    func forwardsEnd() async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        let port = try Self.freePort(), host = UUID(), link = try Self.link("127.0.0.1", port)
        func open() async throws {
            _ = try await forwards.open(link, callbackHost: "127.0.0.1", hostID: host, connect: Self.answer)
            try await waitUntil { sleeper.durations.contains(SignInForwards.limit) }
        }
        #expect(SignInForwards.limit == .seconds(900))
        #expect(SignInForwards.grace == .seconds(60))

        try await open()
        #expect(!sleeper.durations.contains(SignInForwards.grace))
        #expect(await Self.get("127.0.0.1", port) != nil)
        try await waitUntil { sleeper.durations.contains(SignInForwards.grace) }
        #expect(!forwards.isEmpty)
        sleeper.wake(SignInForwards.grace)
        try await waitUntil { forwards.isEmpty }
        sleeper.wakeAll()

        try await open()
        sleeper.wake(SignInForwards.limit)
        try await waitUntil { forwards.isEmpty }

        try await open()
        forwards.closeAll(hostID: UUID())
        #expect(!forwards.isEmpty)
        #expect(throws: POSIXError.self) { try Holder(port) }
        forwards.closeAll(hostID: host)
        #expect(forwards.isEmpty)
        sleeper.wakeAll()
        // The port is free again.
        var holder: Holder?
        for _ in 0..<200 where holder == nil {
            holder = try? Holder(port)
            if holder == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        #expect(holder != nil)
        holder?.release()
    }
}
#endif
