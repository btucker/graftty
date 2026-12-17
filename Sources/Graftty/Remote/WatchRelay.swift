import Foundation
import GrafttyKit
import GrafttyTailcat

/// The relay can route ciphertext to this temporary listener. It receives
/// neither the Mac's SSH address nor the grant's payload encryption key.
@MainActor
struct WatchRelay {
    let endpoint: URL
    let connect: @MainActor (UUID, String, Date, @escaping WatchLoopbackServer.Respond) async throws -> Task<Void, Never>

    static func signedIn() -> WatchRelay? {
        let service = MacPushNotifications.service
        guard let endpoint = service.watchRelayEndpoint else { return nil }
        return WatchRelay(endpoint: endpoint) { id, route, expires, respond in
            let peer = try TailcatPeer.server(identity: .generate())
            do {
                let listener = try await peer.listen(port: 8769)
                let address = try await peer.address()
                try Task.checkCancellation()
                try await service.registerWatchRoute(endpoint: endpoint, address: address, route: route,
                                                     grant: id, expires: expires)
                try Task.checkCancellation()
                return Task {
                    try? await listener.serve(maximumPipes: 4, drainWrites: true) { socket in
                        try await WatchLoopbackServer.accept(socket, respond: respond)
                    }
                    await peer.close()
                }
            } catch {
                await peer.close()
                throw error
            }
        }
    }
}
