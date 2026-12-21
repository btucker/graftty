import Foundation
import GrafttyProtocol
import Observation

/// @spec REMOTE-13.89
/// When the agent Mac sustains pressure, the application shall offer expansion once per busy period and stop dispatch after sustained recovery or stale measurements.
public struct ComputePressure {
    private var last: Double?
    private var transition: Double?
    private var overloaded = false
    private var declined = false
    public init() {}

    public mutating func observe(cpu: Double?, memoryPressure: Bool, at now: Double) {
        if let last, now < last || now - last > 12 { self = .init() }
        // Missing readings cannot refresh a previous overload indefinitely.
        guard memoryPressure || cpu != nil else { transition = nil; return }
        last = now
        let changing = overloaded ? (!memoryPressure && (cpu ?? 1) < 0.65) : (memoryPressure || (cpu ?? 0) >= 0.9)
        guard changing else { transition = nil; return }
        guard let since = transition else { transition = now; return }
        if now - since >= 15 {
            overloaded.toggle()
            transition = nil
            declined = false
        }
    }

    public mutating func decline() { declined = true }
    public func busy(at now: Double) -> Bool {
        guard let last else { return false }
        return overloaded && now >= last && now - last <= 12
    }
    public func canAsk(at now: Double) -> Bool { busy(at: now) && !declined }
}

/// @spec REMOTE-13.90
/// When a user allows Compute Expansion, the application shall remember the paired identity and approved project across restarts and stop new transfers on revocation or unpairing.
@Observable @MainActor
public final class ComputePermissions {
    public typealias Peer = RemoteMacConnectionSummary.ID
    private struct Entry: Codable {
        var projects: [UUID: String] = [:]
        var revoked = false
    }
    private let defaults: UserDefaults
    private let key: String
    private var entries: [Peer: Entry] {
        didSet { defaults.set(try? JSONEncoder().encode(entries), forKey: key) }
    }
    public init(defaults: UserDefaults = .standard, localIdentity: String = "local") {
        self.defaults = defaults
        key = "computeExpansion.v1." + localIdentity
        entries = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([Peer: Entry].self, from: $0) } ?? [:]
    }
    public func allows(_ peer: Peer, project: UUID, origin: String) -> Bool {
        entries[peer]?.projects[project] == origin && !blocked(peer)
    }
    public func enabled(_ peer: Peer) -> Bool { entries[peer]?.projects.isEmpty == false }
    public func blocked(_ peer: Peer) -> Bool { entries[peer]?.revoked == true }
    public func allow(_ peer: Peer, project: UUID, origin: String) {
        guard !blocked(peer) else { return }
        entries[peer, default: Entry()].projects[project] = origin
    }
    public func revoke(_ peer: Peer) { entries[peer] = Entry(revoked: true) }
    public func forget(_ peer: Peer) { entries[peer] = nil }
}
