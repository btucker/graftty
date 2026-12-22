#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import Observation

/// CRUD store for saved hosts, persisted as a single JSON file in the
/// app's Application Support directory. File-backed rather than
/// Keychain-backed because:
///   1. Hosts don't contain secrets — URL + user label + timestamps;
///   2. iOS-simulator Keychain access is contingent on a code-sign
///      context that the simulator refuses to grant to ad-hoc builds
///      without a DEVELOPMENT_TEAM, making Keychain a dev-workflow
///      foot-gun here.
/// If a future field does store a secret (token, cookie), it should be
/// split into a keyed Keychain item keyed by Host.id and fetched
/// separately — not mixed into this store.
@Observable
@MainActor
public final class HostStore {

    public enum StoreError: Error, Equatable {
        case io(String)
    }

    public var hosts: [Host] { list.elements }

    /// Distinguishes "loaded, zero hosts" from "load not yet completed",
    /// so the picker can suppress its empty-state copy during the brief
    /// pre-load window.
    public var hasLoaded: Bool { list.hasLoaded }

    /// What storage is known to hold. Only `empty` may open the app without
    /// authentication, so a failed read never counts as having no hosts.
    enum Contents { case loading, empty, saved, unreadable }

    var contents: Contents {
        if !hosts.isEmpty { return .saved }
        if list.readFailed { return .unreadable }
        return hasLoaded ? .empty : .loading
    }

    private let list: ObservableListStore<Host>

    public init(storeURL: URL = HostStore.defaultStoreURL()) {
        // No I/O here. `init` runs at `@State` construction on the iOS
        // launch path; eager file read would block first-frame commit.
        list = ObservableListStore(
            // `hosts.json` has always used Foundation's default `Date` coding.
            file: JSONFileStore(fileURL: storeURL, outputFormatting: [.prettyPrinted, .sortedKeys]),
            corruptFile: .discard,
            // Protocol v2 deliberately invalidates every prior pairing while
            // preserving manual/unpaired host records.
            isLoadable: {
                $0.remoteDeviceID == nil
                    || $0.pairingProtocolVersion == RemoteAccessProtocol.version
            },
            areInIncreasingOrder: { ($0.lastUsedAt ?? $0.addedAt) > ($1.lastUsedAt ?? $1.addedAt) }
        )
    }

    /// Pure URL composition — safe to evaluate at `@State` default-init
    /// time. Parent directory is created lazily on first `write(_:)`.
    public nonisolated static func defaultStoreURL() -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "com.quotably.graftty",
            isDirectory: true
        )
        return dir.appendingPathComponent("hosts.json")
    }

    /// Idempotent. Call from a SwiftUI `.task` so the JSON read runs
    /// after the first frame commits.
    public func loadIfNeeded() async {
        await list.loadIfNeeded()
    }

    /// Sync fallback for mutations that race ahead of the async load.
    /// Without it, the mutation would build `next` from an empty `hosts`
    /// and clobber the persisted file. No-op when already loaded.
    private func ensureLoaded() {
        list.ensureLoaded()
    }

    /// Adds or merges `host` and returns the canonical persisted row.
    ///
    /// Merges preserve the existing row UUID so navigation state remains
    /// stable across re-pairing and Bonjour address changes. Callers that
    /// need to select the saved host must therefore use this return value,
    /// not the transient incoming `host.id`.
    @discardableResult
    public func add(_ host: Host) throws -> Host {
        ensureLoaded()
        var next = hosts
        let canonical: Host
        // A paired Mac is identified by its stable device ID, not its
        // hostname or listener port. Bonjour addresses legitimately change
        // after every host restart, while unrelated Macs can occasionally
        // reuse an address. URL dedupe remains only as a migration path for
        // an old unpaired row being replaced by a newly paired record.
        if let deviceID = host.remoteDeviceID,
           let idx = next.firstIndex(where: { $0.remoteDeviceID == deviceID }) {
            var existing = next[idx]
            existing.discoveredLabel = host.discoveredLabel
            existing.baseURL = host.baseURL
            existing.routes = host.routes
            existing.lastUsedAt = host.lastUsedAt ?? Date()
            existing.remoteDeviceID = deviceID
            existing.pairingProtocolVersion = host.pairingProtocolVersion
            next[idx] = existing
            canonical = existing
        } else if let idx = next.firstIndex(where: {
            Self.sameURL($0.baseURL, host.baseURL)
                && ($0.remoteDeviceID == nil || host.remoteDeviceID == nil)
        }) {
            var existing = next[idx]
            existing.discoveredLabel = host.discoveredLabel
            existing.baseURL = host.baseURL
            existing.routes = host.routes.isEmpty ? existing.routes : host.routes
            existing.lastUsedAt = Date()
            // Adopt the incoming remoteDeviceID (e.g. from a fresh pairing
            // ceremony) but fall back to the prior value when the incoming
            // host doesn't carry one (a manual/plain-URL rescan), so a
            // rescan can never erase an identity a prior pairing recorded.
            existing.remoteDeviceID = host.remoteDeviceID ?? existing.remoteDeviceID
            existing.pairingProtocolVersion =
                host.pairingProtocolVersion ?? existing.pairingProtocolVersion
            next[idx] = existing
            canonical = existing
        } else if let idx = next.firstIndex(where: { $0.id == host.id }) {
            var updated = host
            updated.customLabel = next[idx].customLabel
            next[idx] = updated
            canonical = updated
        } else {
            next.append(host)
            canonical = host
        }
        try write(next)
        return canonical
    }

    /// Refreshes the transient LAN routing hint for an already-paired Mac.
    /// Trust validation happens before this method is called; this store only
    /// applies the identity-keyed persistence mutation.
    public func refreshDiscoveredDevice(
        id: RemoteDeviceID,
        label: String,
        baseURL: URL
    ) throws {
        ensureLoaded()
        guard let index = hosts.firstIndex(where: { $0.remoteDeviceID == id })
        else {
            return
        }
        var next = hosts
        var host = next[index]
        guard host.discoveredLabel != label || host.baseURL != baseURL else { return }
        host.discoveredLabel = label
        host.baseURL = baseURL
        next[index] = host
        try write(next)
    }

    /// URLs compare case-insensitively on scheme/host and pass-through on
    /// path/port. `http://Mac.local:8799/` and `http://mac.local:8799`
    /// address the same server.
    private static func sameURL(_ a: URL, _ b: URL) -> Bool {
        (a.scheme?.lowercased() ?? "") == (b.scheme?.lowercased() ?? "")
            && (a.host?.lowercased() ?? "") == (b.host?.lowercased() ?? "")
            && (a.port ?? -1) == (b.port ?? -1)
    }

    public func update(_ host: Host) throws {
        ensureLoaded()
        var next = hosts
        guard let idx = next.firstIndex(where: { $0.id == host.id }) else {
            throw StoreError.io("no host with id \(host.id)")
        }
        var updated = host
        updated.customLabel = next[idx].customLabel
        next[idx] = updated
        try write(next)
    }

    public func rename(_ id: UUID, name: String) throws {
        let name = try DisplayNameValidationError.normalized(name)
        ensureLoaded()
        var next = hosts
        guard let index = next.firstIndex(where: { $0.id == id }) else {
            throw StoreError.io("no host with id \(id)")
        }
        guard next[index].customLabel != name else { return }
        next[index].customLabel = name
        try write(next)
    }

    public func delete(_ id: UUID) throws {
        ensureLoaded()
        let next = hosts.filter { $0.id != id }
        try write(next)
    }

    public func deleteAll() throws {
        ensureLoaded()
        try write([])
    }

    private func write(_ next: [Host]) throws {
        do {
            // Lazy mkdir keeps `defaultStoreURL()` pure on the launch path.
            try list.write(next)
        } catch {
            throw StoreError.io("\(error)")
        }
    }
}
#endif
