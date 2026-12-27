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

    /// Holds a port the way another program would.
    private final class Holder {
        private let descriptor: Int32
        let port: UInt16
        init(_ port: UInt16 = 0, at address: String = "127.0.0.1") throws {
            let isIPv6 = address.contains(":")
            descriptor = socket(isIPv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
            // Ignore closed connections that the system still remembers, but not a listener.
            var yes: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            if isIPv6 { setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &yes, socklen_t(MemoryLayout<Int32>.size)) }
            var storage = sockaddr_storage()
            var length = socklen_t(isIPv6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &storage) { pointer in
                if isIPv6 {
                    pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                        $0.pointee.sin6_family = sa_family_t(AF_INET6)
                        $0.pointee.sin6_port = port.bigEndian
                        inet_pton(AF_INET6, address, &$0.pointee.sin6_addr)
                    }
                } else {
                    pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_family = sa_family_t(AF_INET)
                        $0.pointee.sin_port = port.bigEndian
                        inet_pton(AF_INET, address, &$0.pointee.sin_addr)
                    }
                }
            }
            let descriptor = descriptor
            let bound = withUnsafeMutablePointer(to: &storage) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(descriptor, $0, length) == 0 && listen(descriptor, 1) == 0 && getsockname(descriptor, $0, &length) == 0
                }
            }
            guard bound else { close(descriptor); throw POSIXError(.EADDRINUSE) }
            self.port = withUnsafePointer(to: &storage) { pointer in
                isIPv6 ? pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin6_port) }
                    : pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt16(bigEndian: $0.pointee.sin_port) }
            }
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

    private static let place = BrowserPlace(device: "This Mac", host: "mini")

    /// The message for a sign-in whose return port can't be forwarded, or `nil` if it can.
    private func failure(_ forwards: SignInForwards, _ link: URL, callbackHost: String = "127.0.0.1", hostID: UUID = UUID()) async -> String? {
        do {
            _ = try await forwards.open(link, callbackHost: callbackHost, hostID: hostID, connect: Self.answer)
            return nil
        } catch { return Self.place.forwardFailure(error) }
    }

    @Test("@spec PORTS-5.92: If this device can't use a sign-in page's return port, then the application shall say whether something on this device is using it, another sign-in or page is using it for a different address, the system reserves it, or the sign-in was cancelled, and shall not forward another port.",
          arguments: ["127.0.0.1", "0.0.0.0", "::"])
    func busyPortIsReported(address: String) async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        let holder = try Holder(at: address)
        for name in address == "::" ? ["localhost"] : ["localhost", "127.0.0.1"] {
            let message = await failure(forwards, try Self.link(name, holder.port))
            #expect(message == "This Mac couldn’t use port \(holder.port). Close anything using that port and try again.", "\(name)")
        }
        #expect(forwards.isEmpty)
        #expect(sleeper.durations.isEmpty)
        holder.release()
        let id = try await forwards.open(Self.link("localhost", holder.port), callbackHost: "::1", hostID: UUID(), connect: Self.answer)
        #expect(await Self.get("127.0.0.1", holder.port) == "::1:\(holder.port)")
        forwards.close(id)
        sleeper.wakeAll()
    }

    @Test func otherPortFailuresKeepTheirCause() async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        let link = try Self.link("localhost", Self.freePort()), port = try #require(WorktreeAuthenticationURL(url: link)).callbackPort
        let id = try await forwards.open(link, callbackHost: "127.0.0.1", hostID: UUID(), connect: Self.answer)
        #expect(await failure(forwards, link) == Self.place.portHeld(Int(port)))
        forwards.close(id)

        func reason(_ cause: any Error) -> String { Self.place.forwardFailure(LoopbackForwards.Failure.port(port, cause)) }
        #expect(reason(NWError.posix(.EACCES)) == Self.place.portReserved(Int(port)))
        #expect(reason(URLError(.unknown)) == Self.place.portFailed(Int(port), reason: URLError(.unknown).localizedDescription))
        #expect(Self.place.forwardFailure(CancellationError()) == Self.place.signInCancelled)
        sleeper.wakeAll()
    }

    @Test("@spec PORTS-5.113: When a localhost page returns to its own port under another localhost address, the application shall forward that port once instead of reporting that the port is in use.",
          arguments: [("localhost", "127.0.0.1"), ("127.0.0.1", "localhost"), ("localhost", "[::1]"), ("localhost", "localhost")])
    func aPageCanReturnToItsOwnPort(page: String, callback: String) async throws {
        let port = try Self.freePort(), forwards = LoopbackForwards()
        defer { forwards.stop() }
        let url = try #require(URL(string: "http://\(page):\(port)/login?redirect_uri=http%3A%2F%2F\(callback)%3A\(port)%2Fcallback"))
        try await forwards.start(url: url, hostID: UUID(), connect: Self.answer)
        #expect(await Self.get("127.0.0.1", port) == "\(page):\(port)")
        #expect(await Self.get("::1", port) == "localhost:\(port)")
    }

    @Test("@spec PORTS-5.114: If this device can't forward every port that a page needs, then the application shall give the reason for the port that failed and name only that port.")
    func onlyTheFailedPortIsNamed() async throws {
        let forwards = LoopbackForwards(), holder = try Holder(), page = try Self.freePort()
        defer { holder.release(); forwards.stop() }
        func reason(page: String, callback: String) async throws -> String? {
            let url = try #require(URL(string: "http://\(page)/login?redirect_uri=http%3A%2F%2F\(callback)%2Fcallback"))
            do { try await forwards.start(url: url, hostID: UUID(), connect: Self.answer); return nil }
            catch { return Self.place.forwardFailure(error) }
        }
        let busy = Self.place.portInUse(Int(holder.port))
        #expect(try await reason(page: "localhost:\(page)", callback: "localhost:\(holder.port)") == busy)
        #expect(try await reason(page: "localhost:\(holder.port)", callback: "localhost:\(page)") == busy)
        // Apple devices have only the standard localhost addresses, so freeing a port wouldn't help.
        #expect(try await reason(page: "localhost:\(page)", callback: "127.0.0.10:4000") == "This Mac can’t open pages at 127.0.0.10.")
        #expect(try await reason(page: "localhost:\(page)", callback: "localhost:\(page)") == nil)
    }

    @Test func namesUnderLocalhostForwardLikeLocalhost() async throws {
        let sleeper = Sleeper(), forwards = SignInForwards(sleep: sleeper.sleep)
        for name in ["app.localhost", "localhost."] {
            let port = try Self.freePort()
            let id = try await forwards.open(Self.link(name, port), callbackHost: "127.0.0.1", hostID: UUID(), connect: Self.answer)
            #expect(await Self.get("127.0.0.1", port) == "127.0.0.1:\(port)")
            #expect(await Self.get("::1", port) == "127.0.0.1:\(port)")
            forwards.close(id)
        }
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
