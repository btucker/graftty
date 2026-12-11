#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
#if canImport(GrafttyTailcat)
import GrafttyTailcat
#endif

/// Shared Tailcat + Wake-on-LAN dialing logic for macOS and iOS clients.
/// Attempt deduplication, caching, eviction, and cooldowns stay with each
/// caller.
public enum TailcatHostDialer {
    public enum DialError: Error, LocalizedError, Sendable, Equatable {
        case missingEndpoint

        public var errorDescription: String? {
            switch self {
            case .missingEndpoint:
                // Hosts paired before Tailcat have no saved endpoint and no other way to learn one.
                return "This device has no Tailcat address for the host. Copy a new invite from the host and pair again."
            }
        }
    }

    public typealias EndpointLookup = @Sendable (RemoteIdentityFingerprint) throws -> TailcatEndpoint?
    public typealias Wake = @Sendable ([WakeOnLANTarget]) async -> Bool

    public static let defaultWake: Wake = { await WakeOnLANClient.send($0) }
    /// Progressive per-attempt Tailcat dial timeouts used after sending
    /// Wake-on-LAN magic packets so sleeping hosts do not stall for 30 s per
    /// attempt.
    public static let defaultWakeDialTimeouts: [Duration] = [.seconds(5), .seconds(8), .seconds(15)]

    /// Reads the Tailcat endpoint saved for a host. Nil where Tailcat
    /// Keychain storage is unavailable.
    public static func keychainTailcatEndpoint(
        for fingerprint: RemoteIdentityFingerprint
    ) throws -> TailcatEndpoint? {
        #if canImport(GrafttyTailcat) && canImport(Security)
        try TailcatCredentials.endpoint(for: fingerprint)
        #else
        nil
        #endif
    }

    /// Dials a `DirectHostLink` over Tailcat.
    ///
    /// When `allowsWake` is true and `pinnedHost.wakeOnLAN` verifies under the
    /// host's pinned identity, sends Wake-on-LAN magic packets before dialing
    /// and retries up to 3 attempts with `wakeRetryDelay` so a sleeping Mac
    /// has time to wake. `allowsWake` has no default: background dials must
    /// never wake a sleeping host. A host-key mismatch or a rejected client
    /// key ends the dial without a retry.
    ///
    /// `makeConnection` and `checkpoint` run on the caller's actor, so they
    /// may read its state to stop a superseded attempt.
    public static func dial<Link: DirectHostLink>(
        makeConnection: () -> Link,
        pinnedHost: PinnedHost,
        allowsWake: Bool,
        savedTailcatEndpoint: EndpointLookup = { try keychainTailcatEndpoint(for: $0) },
        dialEndpoint: (Link, TailcatEndpoint) async throws -> Void,
        wake: Wake = TailcatHostDialer.defaultWake,
        wakeRetryDelay: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        wakeDialTimeouts: [Duration] = defaultWakeDialTimeouts,
        connectedAt now: () -> Date = { Date() },
        isolation: isolated (any Actor)? = #isolation,
        checkpoint: () throws -> Void = {}
    ) async throws -> (connection: Link, refreshedPin: PinnedHost) {
        try await dialLink(
            makeConnection: makeConnection,
            closeConnection: { await $0.close() },
            pinnedHost: pinnedHost,
            allowsWake: allowsWake,
            savedTailcatEndpoint: savedTailcatEndpoint,
            dialEndpoint: dialEndpoint,
            wake: wake,
            wakeRetryDelay: wakeRetryDelay,
            wakeDialTimeouts: wakeDialTimeouts,
            connectedAt: now,
            isolation: isolation,
            checkpoint: checkpoint
        )
    }

    public static func dial(
        makeConnection: () -> any DirectHostLink,
        pinnedHost: PinnedHost,
        allowsWake: Bool,
        savedTailcatEndpoint: EndpointLookup = { try keychainTailcatEndpoint(for: $0) },
        dialEndpoint: (any DirectHostLink, TailcatEndpoint) async throws -> Void,
        wake: Wake = TailcatHostDialer.defaultWake,
        wakeRetryDelay: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(2)) },
        wakeDialTimeouts: [Duration] = defaultWakeDialTimeouts,
        connectedAt now: () -> Date = { Date() },
        isolation: isolated (any Actor)? = #isolation,
        checkpoint: () throws -> Void = {}
    ) async throws -> (connection: any DirectHostLink, refreshedPin: PinnedHost) {
        try await dialLink(
            makeConnection: makeConnection,
            closeConnection: { await $0.close() },
            pinnedHost: pinnedHost,
            allowsWake: allowsWake,
            savedTailcatEndpoint: savedTailcatEndpoint,
            dialEndpoint: dialEndpoint,
            wake: wake,
            wakeRetryDelay: wakeRetryDelay,
            wakeDialTimeouts: wakeDialTimeouts,
            connectedAt: now,
            isolation: isolation,
            checkpoint: checkpoint
        )
    }

    private static func dialLink<Link>(
        makeConnection: () -> Link,
        closeConnection: (Link) async -> Void,
        pinnedHost: PinnedHost,
        allowsWake: Bool,
        savedTailcatEndpoint: EndpointLookup,
        dialEndpoint: (Link, TailcatEndpoint) async throws -> Void,
        wake: Wake,
        wakeRetryDelay: @Sendable () async throws -> Void,
        wakeDialTimeouts: [Duration],
        connectedAt now: () -> Date,
        isolation: isolated (any Actor)?,
        checkpoint: () throws -> Void
    ) async throws -> (connection: Link, refreshedPin: PinnedHost) {
        // An unreadable Keychain, such as a locked phone, counts as no endpoint.
        guard let endpoint = try? savedTailcatEndpoint(pinnedHost.fingerprint) else {
            throw DialError.missingEndpoint
        }
        try Task.checkCancellation()
        try checkpoint()

        var sentWake = false
        if allowsWake,
           let wakeOnLAN = pinnedHost.wakeOnLAN,
           wakeOnLAN.isValid(for: pinnedHost.id, using: pinnedHost.publicKey) {
            sentWake = await wake(wakeOnLAN.targets)
        }

        let attemptTimeouts: [Duration?] = sentWake
            ? (wakeDialTimeouts.isEmpty ? Self.defaultWakeDialTimeouts : wakeDialTimeouts).map { Optional($0) }
            : [nil]
        var lastError: (any Error)?
        for (attempt, attemptTimeout) in attemptTimeouts.enumerated() {
            try Task.checkCancellation()
            if attempt > 0 {
                try await wakeRetryDelay()
                try Task.checkCancellation()
                try checkpoint()
            }
            let connection = makeConnection()
            do {
                if sentWake {
                    try await TailcatDialOptions.$current.withValue(
                        TailcatDialOptions(dialTimeout: attemptTimeout, bypassWarmPeer: true)
                    ) {
                        try await dialEndpoint(connection, endpoint)
                    }
                } else {
                    try await dialEndpoint(connection, endpoint)
                }
                try checkpoint()
                var refreshed = pinnedHost
                refreshed.lastConnectedAt = now()
                return (connection, refreshed)
            } catch is CancellationError {
                await closeConnection(connection)
                throw CancellationError()
            } catch let error as PinnedHostKeyError {
                await closeConnection(connection)
                throw error
            } catch DirectSSHHostConnection.ConnectionError.authenticationRejected {
                // The host no longer trusts this client; waiting won't change that.
                await closeConnection(connection)
                throw DirectSSHHostConnection.ConnectionError.authenticationRejected
            } catch {
                await closeConnection(connection)
                lastError = error
            }
        }
        throw lastError ?? DialError.missingEndpoint
    }

    /// Queries the host's signed Wake-on-LAN advertisement over an already
    /// connected authenticated link. Returns nil if the host does not support
    /// Wake-on-LAN or the signature does not match `pinnedHost`.
    public static func queryWakeOnLAN(
        on link: some RemoteHostLink,
        pinnedHost: PinnedHost
    ) async -> WakeOnLANAdvertisement? {
        guard case .wakeOnLAN(let advertisement?) = try? await link.sendWorktreeManagement(.wakeOnLAN),
              advertisement.isValid(for: pinnedHost.id, using: pinnedHost.publicKey) else {
            return nil
        }
        return advertisement
    }

    /// Saves a pin refreshed by a successful connection. A missing or replaced
    /// pin means trust changed while negotiation was in flight, so that error
    /// is rethrown to fail the connection; any other store failure is only
    /// reported, because the connection itself is usable.
    public static func persistRefreshedPin(
        _ pin: PinnedHost,
        using update: (PinnedHost) throws -> Void,
        onFailure: (any Error) -> Void
    ) throws {
        do {
            try update(pin)
        } catch let error as PinnedHostStore.Error where error == .notFound || error == .identityChanged {
            throw error
        } catch {
            onFailure(error)
        }
    }
}
