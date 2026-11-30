#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
#if canImport(GrafttyTailcat) && canImport(WebRTC)
import GrafttyTailcat
#endif

/// The signed SDP exchange shared by the Mac-to-Mac registry and the mobile
/// coordinator. Attempt tracking, eviction and failure policy stay with each
/// caller.
public enum RemoteHostDialer {
    public enum DialError: Error, Sendable, Equatable {
        case tailcatUnavailable
    }

    /// How long a Tailcat dial may take when WebRTC can still be tried. A
    /// Tailcat-only host keeps the transport's full default.
    public static let tailcatDialTimeoutBeforeFallback: Duration = .seconds(10)

    /// The endpoint to save from a host's reply. A host restarting its
    /// listener answers nil, so nil never deletes the saved endpoint.
    /// Reads the Tailcat endpoint saved for a host. Nil where Tailcat is unavailable.
    public static func keychainTailcatEndpoint(for fingerprint: RemoteIdentityFingerprint) throws -> TailcatEndpoint? {
        #if canImport(GrafttyTailcat) && canImport(WebRTC)
        try TailcatCredentials.endpoint(for: fingerprint)
        #else
        nil
        #endif
    }

    static func learnedTailcatEndpoint(from response: WorktreeManagementResponse?) -> TailcatEndpoint? {
        guard case .tailcatEndpoint(let endpoint?) = response else { return nil }
        return endpoint
    }

    /// Orders routing hints for both native clients. Live discovery appears
    /// before persisted metadata; duplicate URLs retain their first kind.
    public static func routingRoutes(
        pinnedHost: PinnedHost,
        hostRoutes: [RemoteConnectionRoute],
        discoveredBaseURLs: [URL] = [],
        fallbackBaseURL: URL
    ) -> [RemoteConnectionRoute] {
        var candidates = discoveredBaseURLs.map { RemoteConnectionRoute(kind: .lan, baseURL: $0) }
        if let lastSuccessful = pinnedHost.lastSuccessfulRoute {
            candidates.append(lastSuccessful)
        }
        candidates.append(contentsOf: pinnedHost.routes)
        candidates.append(contentsOf: hostRoutes)
        if candidates.isEmpty {
            candidates.append(RemoteConnectionRoute(kind: .lan, baseURL: fallbackBaseURL))
        }
        var seen = Set<URL>()
        return candidates.filter { seen.insert($0.baseURL).inserted }
    }

    /// Creates an offer on `link`, exchanges it with the pinned host over the
    /// first reachable route, and applies the answer. `checkpoint` runs on the
    /// caller's actor after each step so a superseded attempt stops before its
    /// next network round trip.
    ///
    /// `allowsWake` has no default: only something that needs this host may wake
    /// it, so a background connection can't start a sleeping machine by accident.
    ///
    /// Returns the pin refreshed with the routes, winning route and
    /// wake-on-LAN details the host just signed. Nothing is persisted; see
    /// `persistRefreshedPin`.
    public static func negotiate(
        _ link: some WebRTCHostLink,
        signaling: SignalingClient,
        pinnedHost: PinnedHost,
        routes: [RemoteConnectionRoute],
        clientKey: Curve25519.Signing.PrivateKey,
        clientDeviceID: RemoteDeviceID,
        replacingExistingConnection: Bool,
        allowsWake: Bool,
        preferTailcat: Bool = TailcatPreference.isEnabled(),
        savedTailcatEndpoint: (RemoteIdentityFingerprint) throws -> TailcatEndpoint? = keychainTailcatEndpoint(for:),
        connectedAt now: () -> Date,
        isolation: isolated (any Actor)? = #isolation,
        checkpoint: () throws -> Void = {}
    ) async throws -> PinnedHost {
        #if canImport(GrafttyTailcat) && canImport(WebRTC)
        let isTailcatOnly = pinnedHost.pairingURL.scheme?.lowercased() == "tailcat"
        let tailcat = (preferTailcat || isTailcatOnly) ? link as? RemoteHostConnection : nil
        // An unreadable Keychain, such as a locked phone, counts as no endpoint.
        if let tailcat, let endpoint = try? savedTailcatEndpoint(pinnedHost.fingerprint) {
            let connected = try await tailcat.connectTailcat(
                endpoint, timeout: isTailcatOnly ? nil : tailcatDialTimeoutBeforeFallback
            )
            try checkpoint()
            if connected {
                var refreshed = pinnedHost
                refreshed.lastConnectedAt = now()
                return refreshed
            }
        }
        if isTailcatOnly {
            throw DialError.tailcatUnavailable
        }
        #endif
        let offerSDP = try await link.createOfferSDP()
        try checkpoint()
        let exchange = try await signaling.authenticatedExchange(
            routes: routes,
            hostDeviceID: pinnedHost.id,
            hostPublicKey: pinnedHost.publicKey,
            clientDeviceID: clientDeviceID,
            clientKey: clientKey,
            sdp: offerSDP,
            replacesExistingConnection: replacingExistingConnection,
            wakeOnLAN: allowsWake ? pinnedHost.wakeOnLAN : nil
        )
        try checkpoint()
        try await link.applyAnswerSDP(exchange.answer.sdp)
        try checkpoint()
        #if canImport(GrafttyTailcat) && canImport(WebRTC)
        if tailcat != nil {
            // Older hosts reject the optional query. The authenticated link
            // stays usable and the next dial can discover a newly enabled host.
            let response = try? await link.sendWorktreeManagement(.tailcatEndpoint)
            try checkpoint()
            if let endpoint = learnedTailcatEndpoint(from: response) {
                try? TailcatCredentials.saveEndpoint(endpoint, for: pinnedHost.fingerprint)
            }
        }
        #endif
        var refreshed = pinnedHost
        refreshed.routes = exchange.answer.routes
        refreshed.lastSuccessfulRoute = exchange.route
        refreshed.wakeOnLAN = exchange.wakeOnLAN
        refreshed.lastConnectedAt = now()
        return refreshed
    }

    /// Saves a pin refreshed by a successful connection. A missing or replaced pin means
    /// trust changed while negotiation was in flight, so that error is
    /// rethrown to fail the connection; any other store failure is only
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
