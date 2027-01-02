import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers

/// How a host finds the servers of its worktrees.
public struct WorktreeListeners: Sendable {
    public struct Running: Sendable {
        /// Stays the same while the worktree exists. A worktree created later at the same path has another one.
        public let worktreeID: UUID
        public let bindings: [PortBinding]
        public init(worktreeID: UUID, bindings: [PortBinding]) {
            self.worktreeID = worktreeID
            self.bindings = bindings
        }
    }

    /// Scans now. `nil` if the worktree doesn't run.
    public var find: @Sendable (_ worktree: String) async -> Running?
    /// Asks the person at the host about a server that also accepts network connections. `nil` if nobody answered.
    public var confirmNetworkServer: @Sendable (TrustedPeer, _ worktree: String) async -> Bool?

    public init(find: @escaping @Sendable (String) async -> Running?,
                confirmNetworkServer: @escaping @Sendable (TrustedPeer, String) async -> Bool? = { _, _ in nil }) {
        self.find = find
        self.confirmNetworkServer = confirmNetworkServer
    }
}

/// The pages that devices have open, and what each page may connect to.
public final class WorktreePageAccessStore: Sendable {
    public static let shared = WorktreePageAccessStore()

    /// A server that a page may connect to now.
    public struct Connection: Sendable {
        public let destination: BrowserDestination
        let access: UUID
        let server: ListeningServer
        let worktreePIDs: Set<Int32>
    }

    fileprivate enum NetworkPermission { case notAsked, asking, allowed, refused }

    fileprivate struct Access {
        let device: RemoteDeviceID
        let fingerprint: RemoteIdentityFingerprint
        var worktree: String
        let worktreeID: UUID
        var lastUse: Date
        /// The server that the page first reached at each address.
        var servers: [BrowserDestination: ListeningServer] = [:]
        var networkPermission = NetworkPermission.notAsked
        var question: Task<Void, Never>?
        var connections: [UUID: @Sendable () -> Void] = [:]

        func isExpired(at now: Date) -> Bool {
            connections.isEmpty && now.timeIntervalSince(lastUse) >= WorktreePageAccessStore.longestPause
        }
    }

    private struct State {
        var accesses: [UUID: Access] = [:]
        var revisions: [RemoteDeviceID: UInt64] = [:]
    }

    private struct Found {
        let worktreeID: UUID
        let server: ListeningServer
        let worktreePIDs: Set<Int32>
    }

    private static let longestPause: TimeInterval = 24 * 60 * 60

    private let state = NIOLockedValueBox(State())
    private let servers: ListeningServerReader
    private let everyListener: SharedNextRun<[LsofOutputParser.Row]>
    private let protectedPorts: ChromeDebugPortRegistry

    public convenience init() { self.init(servers: .live) }

    init(servers: ListeningServerReader, protectedPorts: ChromeDebugPortRegistry = .shared) {
        self.servers = servers
        everyListener = SharedNextRun(servers.everyListener)
        self.protectedPorts = protectedPorts
    }

    public func open(worktree: String, port: UInt16, host: String, reusing: UUID?, by peer: TrustedPeer,
                     listeners: WorktreeListeners, now: Date = Date()) async -> Result<WorktreePageAccess, PageRefusal> {
        guard peer.capabilities.portTunnel != .disabled else { return .failure(.disabled) }
        guard let destination = destination(host: host, port: port) else { return .failure(.outsideWorktree) }
        let revision = state.withLockedValue { $0.revisions[peer.id, default: 0] }
        let found: Found
        switch await find(destination, in: worktree, listeners: listeners) {
        case .success(let server): found = server
        case .failure: return .failure(.stopped)
        }
        let opened = state.withLockedValue { state -> (id: UUID, mustAsk: Bool)? in
            guard state.revisions[peer.id, default: 0] == revision else { return nil }
            state.accesses = state.accesses.filter { !$0.value.isExpired(at: now) }
            var id = UUID()
            var access = Access(device: peer.id, fingerprint: peer.fingerprint, worktree: worktree,
                                worktreeID: found.worktreeID, lastUse: now)
            if let reusing, let current = state.accesses[reusing], current.belongs(to: peer),
               current.worktreeID == found.worktreeID {
                (id, access) = (reusing, current)
                access.worktree = worktree
                access.lastUse = now
                if access.networkPermission == .refused { access.networkPermission = .notAsked }
            }
            access.servers[destination] = found.server
            let mustAsk = access.startsAsking(about: found.server, for: peer)
            state.accesses[id] = access
            return (id, mustAsk)
        }
        guard let opened else { return .failure(.disabled) }
        if opened.mustAsk { ask(for: opened.id, worktree: worktree, peer: peer, listeners: listeners) }
        return .success(WorktreePageAccess(id: opened.id))
    }

    public func connect(access id: UUID, port: UInt16, host: String, by peer: TrustedPeer,
                        listeners: WorktreeListeners, now: Date = Date()) async -> Result<Connection, PageRefusal> {
        guard peer.capabilities.portTunnel != .disabled else { return .failure(.disabled) }
        guard let current = state.withLockedValue({ $0.accesses[id] }), current.belongs(to: peer),
              !current.isExpired(at: now) else { return .failure(.ended) }
        guard let destination = destination(host: host, port: port) else { return .failure(.outsideWorktree) }
        let found: Found
        switch await find(destination, in: current.worktree, listeners: listeners) {
        case .success(let server): found = server
        case .failure(let refusal):
            return .failure(current.servers[destination] == nil ? refusal : .stopped)
        }
        guard found.worktreeID == current.worktreeID else {
            end(where: { key, _ in key == id })
            return .failure(.ended)
        }
        let decision = state.withLockedValue { state -> (refusal: PageRefusal?, mustAsk: Bool) in
            guard var access = state.accesses[id] else { return (.ended, false) }
            if let known = access.servers[destination],
               !found.server.isSameProcess(as: known), !found.server.isRestart(of: known) {
                return (.differentServer, false)
            }
            access.servers[destination] = found.server
            access.lastUse = max(access.lastUse, now)
            let mustAsk = access.startsAsking(about: found.server, for: peer)
            state.accesses[id] = access
            return (access.refusal(of: found.server, for: peer), mustAsk)
        }
        if decision.mustAsk { ask(for: id, worktree: current.worktree, peer: peer, listeners: listeners) }
        if let refusal = decision.refusal { return .failure(refusal) }
        guard let address = BrowserDestination(host: found.server.binding.host, port: Int(port)), address.isLoopback else {
            return .failure(.outsideWorktree)
        }
        return .success(Connection(destination: address, access: id, server: found.server, worktreePIDs: found.worktreePIDs))
    }

    /// Call when the connection is ready, before any byte passes. `close` runs if the access ends first.
    /// `nil` if the access ended, or if another program took the port since `connect`.
    public func attach(_ connection: Connection, now: Date = Date(), close: @escaping @Sendable () -> Void) async -> UUID? {
        let id = UUID()
        let isOpen = state.withLockedValue { state in
            guard state.accesses[connection.access] != nil else { return false }
            state.accesses[connection.access]?.connections[id] = close
            return true
        }
        guard isOpen else { return nil }
        guard await servers.isListening(connection.server),
              await answers(connection.server, orOneOf: connection.worktreePIDs) else {
            detach(id, from: connection, now: now)
            return nil
        }
        return state.withLockedValue { $0.accesses[connection.access]?.connections[id] != nil } ? id : nil
    }

    public func detach(_ id: UUID, from connection: Connection, now: Date = Date()) {
        state.withLockedValue { state in
            guard var access = state.accesses[connection.access],
                  access.connections.removeValue(forKey: id) != nil else { return }
            access.lastUse = max(access.lastUse, now)
            state.accesses[connection.access] = access
        }
    }

    public func close(_ access: UUID, by device: RemoteDeviceID) {
        end(where: { $0 == access && $1.device == device })
    }

    public func removeWorktree(_ path: String) {
        end(where: { $1.worktree == path })
    }

    public func revoke(_ device: RemoteDeviceID) {
        state.withLockedValue { $0.revisions[device, default: 0] &+= 1 }
        end(where: { $1.device == device })
    }

    private func end(where matches: (UUID, Access) -> Bool) {
        let ended = state.withLockedValue { state in
            let ended = state.accesses.filter { matches($0.key, $0.value) }
            for id in ended.keys { state.accesses[id] = nil }
            return ended
        }
        for access in ended.values {
            access.connections.values.forEach { $0() }
            access.question?.cancel()
        }
    }

    /// The worktree's own server at this address.
    func server(at address: BrowserDestination, in worktree: String, listeners: WorktreeListeners) async -> ListeningServer? {
        guard let destination = destination(host: address.host, port: address.port),
              case .success(let found) = await find(destination, in: worktree, listeners: listeners) else { return nil }
        return found.server
    }

    private func destination(host: String, port: UInt16) -> BrowserDestination? {
        guard !protectedPorts.contains(port: Int(port)),
              let host = WorktreeAuthenticationURL.canonicalLoopbackHost(host) else { return nil }
        return BrowserDestination(host: host, port: Int(port))
    }

    private func find(_ destination: BrowserDestination, in worktree: String,
                      listeners: WorktreeListeners) async -> Result<Found, PageRefusal> {
        guard let running = await listeners.find(worktree) else { return .failure(.stopped) }
        let bindings = running.bindings.filter { $0.port == destination.port }
        guard let listener = listener(for: destination, among: bindings),
              let binding = bindings.filter({ $0.host == listener.host }).min(by: { $0.pid < $1.pid }) else {
            return .failure(.outsideWorktree)
        }
        // A server can listen on localhost and on a network address at the same time.
        let widest = PortBinding(port: binding.port, scope: listener.scope == .lan ? .lan : .loopback, processName: binding.processName,
                                 pid: binding.pid, host: binding.host, targetHost: binding.targetHost)
        guard let server = servers.read(widest) else { return .failure(.stopped) }
        let worktreePIDs = Set(bindings.map(\.pid))
        guard await answers(server, orOneOf: worktreePIDs) else { return .failure(.outsideWorktree) }
        return .success(Found(worktreeID: running.worktreeID, server: server, worktreePIDs: worktreePIDs))
    }

    private func listener(for destination: BrowserDestination, among bindings: [PortBinding]) -> WorktreePort? {
        if let exact = PortBinding.worktreePorts(from: bindings, requestedHost: destination.host).first { return exact }
        guard destination.host == "127.0.0.1" else { return nil }
        // A server on every IPv6 address normally accepts IPv4 too, but a scan shows only the IPv6 address.
        return PortBinding.worktreePorts(from: bindings.filter { $0.scope == .lan }, requestedHost: "::1").first
    }

    /// Whether a connection reaches the server or another of the worktree's programs, and no program outside the worktree.
    private func answers(_ server: ListeningServer, orOneOf worktreePIDs: Set<Int32>) async -> Bool {
        guard server.binding.scope == .lan else { return true }
        return await everyListener.value().allSatisfy {
            $0.port != server.binding.port || $0.address != server.binding.host || worktreePIDs.contains($0.pid)
        }
    }

    /// The device gets its answer at once, because a person can take longer than its request may last.
    private func ask(for id: UUID, worktree: String, peer: TrustedPeer, listeners: WorktreeListeners) {
        let question = Task {
            let answer = await listeners.confirmNetworkServer(peer, worktree)
            state.withLockedValue { state in
                guard state.accesses[id]?.networkPermission == .asking else { return }
                state.accesses[id]?.networkPermission = answer.map { $0 ? .allowed : .refused } ?? .notAsked
            }
        }
        let isOpen = state.withLockedValue { state in
            state.accesses[id]?.question = question
            return state.accesses[id] != nil
        }
        if !isOpen { question.cancel() }
    }
}

private extension WorktreePageAccessStore.Access {
    func belongs(to peer: TrustedPeer) -> Bool { device == peer.id && fingerprint == peer.fingerprint }

    func needsHostApproval(for server: ListeningServer, peer: TrustedPeer) -> Bool {
        server.binding.scope == .lan && peer.capabilities.portTunnel == .askEachTime
    }

    func refusal(of server: ListeningServer, for peer: TrustedPeer) -> PageRefusal? {
        guard needsHostApproval(for: server, peer: peer) else { return nil }
        switch networkPermission {
        case .allowed: return nil
        case .refused: return .declined
        case .notAsked, .asking: return .needsHostApproval
        }
    }

    mutating func startsAsking(about server: ListeningServer, for peer: TrustedPeer) -> Bool {
        guard needsHostApproval(for: server, peer: peer), networkPermission == .notAsked else { return false }
        networkPermission = .asking
        return true
    }
}
