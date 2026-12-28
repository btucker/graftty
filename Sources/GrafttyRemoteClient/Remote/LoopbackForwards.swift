#if canImport(Network)
import Foundation
import GrafttyProtocol
import Network

extension BrowserPlace {
    /// Why `LoopbackForwards` couldn't forward a page's ports.
    public func forwardFailure(_ error: any Error) -> String {
        switch error {
        case is CancellationError: return signInCancelled
        case LoopbackForwards.Failure.missingAddress(let host): return addressMissing(host)
        case LoopbackForwards.Failure.port(let port, let cause):
            switch cause {
            case is LoopbackListeners.EndpointInUse: return portHeld(Int(port))
            case NWError.posix(.EADDRINUSE), POSIXError.EADDRINUSE: return portInUse(Int(port))
            case NWError.posix(.EACCES), NWError.posix(.EPERM), POSIXError.EACCES: return portReserved(Int(port))
            default: return portFailed(Int(port), reason: cause.localizedDescription)
            }
        default: return error.localizedDescription
        }
    }
}

/// One loopback address and port on this device, and the host address it forwards to.
public struct LoopbackEndpoint: Hashable, Sendable {
    public let host: String
    public let port: UInt16
    public let destinationHost: String

    public init?(url: URL, destinationHost: String? = nil) {
        guard let value = url.host, let host = WorktreeAuthenticationURL.canonicalLoopbackHost(value),
              let port = UInt16(exactly: url.port ?? (url.scheme?.lowercased() == "https" ? 443 : 80)),
              port > 0 else { return nil }
        self.host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        self.port = port
        guard let destinationHost = WorktreeAuthenticationURL.canonicalLoopbackHost(destinationHost ?? host) else { return nil }
        self.destinationHost = destinationHost
    }

    private init(host: String, port: UInt16, destinationHost: String) {
        self.host = host
        self.port = port
        self.destinationHost = destinationHost
    }

    /// Two endpoints at one address need the same listener, wherever each leads.
    func sharesAddress(with other: Self) -> Bool { host == other.host && port == other.port }

    var localBindings: [Self] {
        guard host == "localhost" else { return [self] }
        // Browsers may resolve localhost to either address family. A
        // hostname-bound NWListener alone does not cover both reliably.
        return ["127.0.0.1", "::1"].map {
            Self(host: $0, port: port, destinationHost: destinationHost)
        }
    }
}

/// Loopback ports on this device that lead to the same ports on one host, for as long as one page needs them.
@MainActor
public final class LoopbackForwards {
    public typealias Connector = @Sendable (NWConnection, String, Int, Data) async throws -> Void

    private var operation: UUID?
    private var leases: [LoopbackListeners.Lease] = []

    /// What stopped a page's ports from being forwarded.
    public enum Failure: LocalizedError {
        /// The page uses a loopback address that this device doesn't have.
        case missingAddress(String)
        case port(UInt16, any Error)
        public var errorDescription: String? {
            switch self {
            case .missingAddress: "This device doesn’t have the page’s address."
            case .port(_, let cause): cause.localizedDescription
            }
        }
    }

    public init() {}

    /// Forwards a localhost page's port, or the return address of a sign-in page when `callbackHost` is set.
    /// With `checkedHost`, only the page's own port is forwarded, to that address.
    public func start(url: URL, hostID: UUID, callbackHost: String? = nil,
                      checkedHost: String? = nil, connect: @escaping Connector) async throws {
        // An obsolete invocation must not release a replacement's live leases.
        try Task.checkCancellation()
        stop()
        let operation = UUID()
        self.operation = operation
        var ownedLeases: [LoopbackListeners.Lease] = []
        do {
            var endpoints: [LoopbackEndpoint] = []
            if callbackHost == nil, let endpoint = LoopbackEndpoint(url: url, destinationHost: checkedHost) {
                endpoints += endpoint.localBindings
            }
            if checkedHost != nil && endpoints.isEmpty { throw AgentLink.Failure.unavailable }
            if checkedHost == nil, let authentication = WorktreeAuthenticationURL(url: url),
               let endpoint = LoopbackEndpoint(url: authentication.callbackURL, destinationHost: callbackHost) {
                // A page can return to its own port, which already leads to the host.
                endpoints += endpoint.localBindings.filter { binding in !endpoints.contains { $0.sharesAddress(with: binding) } }
            }
            if callbackHost != nil, WorktreeAuthenticationURL(url: url) == nil || endpoints.isEmpty {
                throw InvalidAuthentication()
            }
            // A listener on an address the device doesn't have waits for it forever.
            if let missing = endpoints.first(where: { !BrowserPlace.deviceHas($0.host) }) { throw Failure.missingAddress(missing.host) }
            for endpoint in endpoints {
                let lease: LoopbackListeners.Lease
                do {
                    lease = try await LoopbackListeners.shared.acquire(.loopback(endpoint), hostID: hostID, connect: connect)
                } catch let error where !(error is CancellationError) {
                    throw Failure.port(endpoint.port, error)
                }
                ownedLeases.append(lease)
                try checkCurrent(operation)
                leases = ownedLeases
            }
            try checkCurrent(operation)
        } catch {
            // Release only this invocation's leases after an asynchronous replacement.
            ownedLeases.forEach { $0.release() }
            if self.operation == operation { self.operation = nil; leases = [] }
            throw error
        }
    }

    public func stop() {
        operation = nil
        leases.forEach { $0.release() }
        leases = []
    }

    private func checkCurrent(_ operation: UUID) throws {
        try Task.checkCancellation()
        guard self.operation == operation else { throw CancellationError() }
    }

    private struct InvalidAuthentication: LocalizedError {
        var errorDescription: String? { "This sign-in callback is invalid." }
    }
}

/// Pages from the same host can share its fixed endpoint on this device. A different
/// host cannot take over that endpoint while any page is still using it.
@MainActor
public final class LoopbackListeners {
    public static let shared = LoopbackListeners()

    public enum Key: Hashable {
        case loopback(LoopbackEndpoint)
        case socks(UUID)

        // The local socket identifies a lease. The remote destination is a
        // compatibility check, not a second socket that can bind this address.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.loopback(let lhs), .loopback(let rhs)):
                lhs.sharesAddress(with: rhs)
            case (.socks(let lhs), .socks(let rhs)):
                lhs == rhs
            default:
                false
            }
        }

        public func hash(into hasher: inout Hasher) {
            switch self {
            case .loopback(let endpoint):
                hasher.combine(0)
                hasher.combine(endpoint.host)
                hasher.combine(endpoint.port)
            case .socks(let id):
                hasher.combine(1)
                hasher.combine(id)
            }
        }

        var destinationHost: String? {
            if case .loopback(let endpoint) = self { return endpoint.destinationHost }
            return nil
        }
    }

    public final class Lease {
        let id = UUID()
        public let proxy: BrowserProxy
        public internal(set) var port: UInt16 = 0
        private let releaseAction: (UUID) -> Void
        private var released = false

        init(proxy: BrowserProxy, release: @escaping (UUID) -> Void) {
            self.proxy = proxy
            releaseAction = release
        }
        public func release() {
            guard !released else { return }
            released = true
            releaseAction(id)
        }
    }

    private final class Entry {
        let id: UUID
        let hostID: UUID
        let destinationHost: String?
        let proxy: BrowserProxy
        let start: Task<UInt16, Error>
        var connectors: [(id: UUID, connect: LoopbackForwards.Connector)] = []
        var closing: Task<Void, Never>?

        init(id: UUID, hostID: UUID, destinationHost: String?, proxy: BrowserProxy) {
            self.id = id
            self.hostID = hostID
            self.destinationHost = destinationHost
            self.proxy = proxy
            start = Task { try await proxy.start() }
        }
    }

    private var entries: [Key: Entry] = [:]

    public func acquire(_ key: Key, hostID: UUID,
                 connect: @escaping LoopbackForwards.Connector) async throws -> Lease {
        while let closing = entries[key]?.closing {
            await closing.value
            try Task.checkCancellation()
        }
        let entry: Entry
        if let existing = entries[key] {
            guard existing.hostID == hostID, existing.destinationHost == key.destinationHost else {
                if case .loopback(let endpoint) = key { throw EndpointInUse(port: endpoint.port) }
                throw CancellationError()
            }
            entry = existing
        } else {
            let id = UUID()
            let proxy: BrowserProxy
            switch key {
            case .loopback(let endpoint):
                proxy = try BrowserProxy(forwardingTo: endpoint.destinationHost, port: endpoint.port, localHost: endpoint.host) { [self] socket, host, port in
                    try await forward(socket, host: host, port: port, reply: Data(), key: key, entryID: id)
                }
            case .socks:
                proxy = try BrowserProxy { [self] socket, host, port in
                    try await forward(socket, host: host, port: port, reply: BrowserProxy.socksSuccessReply, key: key, entryID: id)
                }
            }
            entry = Entry(id: id, hostID: hostID, destinationHost: key.destinationHost, proxy: proxy)
            entries[key] = entry
        }
        let lease = Lease(proxy: entry.proxy) { [self] id in release(id, key: key, entry: entry) }
        entry.connectors.append((lease.id, connect))
        do {
            lease.port = try await entry.start.value
            try Task.checkCancellation()
            return lease
        } catch {
            lease.release()
            throw error
        }
    }

    private func forward(_ socket: NWConnection, host: String, port: Int, reply: Data, key: Key, entryID: UUID) async throws {
        guard let entry = entries[key], entry.id == entryID else { throw CancellationError() }
        for connector in entry.connectors.reversed() {
            do {
                try await connector.connect(socket, host, port, reply)
                return
            } catch DirectSSHHostConnection.ConnectionError.notConnected {
                // A background scene can retain its browser lease after its
                // coordinator closes. This error precedes any socket writes.
                continue
            }
        }
        throw DirectSSHHostConnection.ConnectionError.notConnected
    }

    private func release(_ id: UUID, key: Key, entry: Entry) {
        guard let index = entry.connectors.firstIndex(where: { $0.id == id }) else { return }
        entry.connectors.remove(at: index)
        guard entry.connectors.isEmpty else { return }
        entry.closing = Task {
            await entry.proxy.stopAndWait()
            if entries[key] === entry { entries.removeValue(forKey: key) }
        }
    }

    struct EndpointInUse: LocalizedError {
        let port: UInt16
        var errorDescription: String? {
            "Port \(port) is already open through another host or destination. Close that browser and try again."
        }
    }
}
#endif
