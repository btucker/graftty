import GrafttyKit
import GrafttyProtocol

/// Maps an authenticated `RemoteDeviceID` to a closable live SSH connection.
/// Single-connection today (`WebRTCHostAgent`), but keyed by peer so a
/// multi-connection host slots in without reshaping callers.
public actor SSHConnectionRegistry {
    /// Opaque identity for one `register` call's entry. `deregister`
    /// carries the token it was handed at registration time and only
    /// removes the stored entry if the token still matches — this is
    /// what keeps a fire-and-forget `deregister` Task (spawned from
    /// `WebRTCHostAgent.close()`) from wiping out a DIFFERENT, newer
    /// registration for the same `RemoteDeviceID` that replaced it in
    /// the meantime (reconnect race — see `SSHConnectionRegistryTests`).
    ///
    /// A monotonic counter rather than a `UUID` — this actor is the only
    /// writer, so a simple increment is enough to make every registration
    /// distinguishable, and it keeps `deregister`'s equality check trivial.
    public struct RegistrationToken: Equatable, Sendable {
        fileprivate let rawValue: UInt64
    }

    private struct Entry {
        let token: RegistrationToken
        let close: @Sendable () async -> Void
    }

    private var entries: [RemoteDeviceID: Entry] = [:]
    private var nextTokenValue: UInt64 = 0

    // Retain the grant after disconnect so a later edit also evicts a parked stream.
    private var observedGrants: [RemoteDeviceID: TrustedPeer] = [:]
    private let monitoredStore: TrustedPeerStore?

    public init(monitoredStore: TrustedPeerStore? = nil) {
        self.monitoredStore = monitoredStore
    }

    /// The direct transport also rechecks its authenticated peer after registration.
    /// Capture the grant here so the runner can detect changes between polling ticks.
    public func closeUnauthorizedTransports() async {
        guard let monitoredStore, !observedGrants.isEmpty else { return }
        let current = (try? monitoredStore.list()) ?? []
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for (deviceID, grant) in observedGrants {
            guard observedGrants[deviceID] == grant,
                  !Self.sameGrant(grant, currentByID[deviceID]) else { continue }
            await revoke(deviceID: deviceID)
        }
    }

    private static func sameGrant(_ peer: TrustedPeer, _ other: TrustedPeer?) -> Bool {
        peer.publicKey == other?.publicKey && peer.kind == other?.kind && peer.capabilities == other?.capabilities
    }

    /// Register the peer's connection with a close action (the agent passes
    /// a closure that closes the SSH parent channel / transport). Replacing
    /// an existing entry for the same device installs the NEW entry
    /// synchronously — BEFORE awaiting the old one's close — and only then
    /// closes the superseded connection.
    ///
    /// This ordering matters: `await previous.close()` is a suspension
    /// point, and a `revoke(deviceID:)` landing during that suspension
    /// (this actor is reentrant across awaits) must see the entry that's
    /// actually current. If the new entry were written AFTER the await
    /// (the old, buggy ordering), a concurrent revoke would find the OLD
    /// entry, remove it, and close it — then this call would resume and
    /// unconditionally write the new entry anyway, resurrecting a device
    /// an admin just revoked. Installing first means a concurrent revoke
    /// removes+closes the NEW entry instead (the correct target — revoke
    /// is peer-wide and must kill whatever is current), and this call
    /// writes nothing further once its own await completes.
    ///
    /// The old connection's own (possibly still in-flight) `deregister`
    /// call carries the OLD token and so can't touch the replacement.
    ///
    /// Returns the token identifying THIS registration; callers hold on to
    /// it and pass it back to `deregister(deviceID:token:)`.
    @discardableResult
    public func register(
        deviceID: RemoteDeviceID,
        close: @escaping @Sendable () async -> Void
    ) async -> RegistrationToken {
        let previous = entries[deviceID]
        let token = RegistrationToken(rawValue: nextTokenValue)
        nextTokenValue += 1
        entries[deviceID] = Entry(token: token, close: close)
        var replacedGrant = false
        if let monitoredStore {
            guard let grant = try? monitoredStore.get(id: deviceID) else {
                await revoke(deviceID: deviceID)
                if let previous { await previous.close() }
                return token
            }
            if let old = observedGrants.updateValue(grant, forKey: deviceID) {
                replacedGrant = !Self.sameGrant(old, grant)
            }
        }
        if let previous {
            await previous.close()
        }
        if replacedGrant { await endRetainedAccess(of: deviceID) }
        return token
    }

    /// Remove the peer's entry, but ONLY if it's still the one identified
    /// by `token`. A stale caller (e.g. a connection that already lost a
    /// register-replace race, or was already revoked) holds an old token
    /// and this becomes a no-op rather than clobbering whatever registered
    /// after it.
    public func deregister(deviceID: RemoteDeviceID, token: RegistrationToken) {
        guard entries[deviceID]?.token == token else { return }
        entries[deviceID] = nil
    }

    /// Close and remove the peer's connection if present (idempotent — a
    /// second revoke, or a revoke of a never-connected peer, is a no-op).
    /// Unconditional on token — revocation is peer-wide and must kill
    /// whatever connection is CURRENTLY registered, not a specific
    /// generation of it.
    public func revoke(deviceID: RemoteDeviceID) async {
        observedGrants[deviceID] = nil
        if let entry = entries.removeValue(forKey: deviceID) { await entry.close() }
        await endRetainedAccess(of: deviceID)
    }

    /// Another process can change the trust store, so its changes can't end these in this process.
    private func endRetainedAccess(of deviceID: RemoteDeviceID) async {
        WorktreePageAccessStore.shared.revoke(deviceID)
        await TerminalWarmSessionStore.shared.evict(deviceID: deviceID)
    }

    public var count: Int { entries.count }
}
