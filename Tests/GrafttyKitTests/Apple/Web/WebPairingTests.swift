import GrafttyProtocol
import Security
import CryptoKit
import Foundation
import Testing
@testable import GrafttyKit

struct WebPairingTests {
    @Test func browserComparisonNumber() {
        let transcript = Data(repeating: 1, count: 32) + Data(repeating: 2, count: 32) + Data("my-invite".utf8)
        #expect(PairingVerificationCode.nearby(transcript: transcript) == "305312")
    }

    @Test("@spec WEB-2.16: When a browser presents an invite, the application shall prompt once only after proof of key ownership, persist accepted keys, and reject replay or revoked keys.")
    func invite() async throws {
        let store = UserDefaults(suiteName: "WebPairingTests-\(UUID())")!
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let gate = WebBrowserApproval(registry: .init(store: store), origin: "https://localhost") { request in
            #expect(request.code.count == 6)
            #expect(request.key.rawRepresentation == pub)
            return true
        }
        #expect(gate.challenge(key: pub, invite: nil) == nil)
        let invite = gate.invite()
        #expect(gate.challenge(key: pub, invite: "wrong") == nil)
        let challenge = try #require(gate.challenge(key: pub, invite: invite))
        let signature = try key.signature(for: challenge.message)
        let session = try #require(await gate.authenticate(challenge: challenge.message, signature: signature, name: "Safari"))
        #expect(gate.accepts(["Bearer " + session.token]))
        #expect(await gate.authenticate(challenge: challenge.message, signature: signature, name: "Safari") == nil)
        #expect(gate.challenge(key: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, invite: invite) == nil)
        let other = WebBrowserApproval(registry: .init(store: store), origin: "https://other") { _ in false }
        #expect(other.challenge(key: pub, invite: nil) == nil)
        gate.revoke()
        #expect(!gate.accepts(["Bearer " + session.token]))
        let again = WebBrowserApproval(registry: .init(store: store), origin: "https://localhost") { _ in
            Issue.record("a known key should not prompt")
            return false
        }
        let next = try #require(again.challenge(key: pub, invite: nil))
        let proof = try key.signature(for: next.message)
        let resumed = try #require(await again.authenticate(challenge: next.message, signature: proof, name: "Safari"))
        let extra = again.invite()
        let reload = try #require(again.challenge(key: pub, invite: extra))
        let retry = try key.signature(for: reload.message)
        let active = try #require(await again.authenticate(challenge: reload.message, signature: retry, name: "Safari"))
        #expect(active.token == resumed.token)
        #expect(!again.isInviting)
        again.forget(pub)
        #expect(!again.accepts(["Bearer " + resumed.token]))
        #expect(again.challenge(key: pub, invite: nil) == nil)
    }

    @Test("@spec WEB-2.17: If a browser lacks a valid signature or its request is declined, then the application shall grant no access and refuse replay.")
    func declined() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let gate = WebBrowserApproval(registry: .init(store: UserDefaults(suiteName: "WebPairingTests-\(UUID())")!), origin: "test") { _ in false }
        let invite = gate.invite()
        let bad = try #require(gate.challenge(key: pub, invite: invite))
        #expect(await gate.authenticate(challenge: bad.message, signature: Data(), name: "") == nil)
        let challenge = try #require(gate.challenge(key: pub, invite: invite))
        let proof = try key.signature(for: challenge.message)
        #expect(await gate.authenticate(challenge: challenge.message, signature: proof, name: "") == nil)
        #expect(gate.challenge(key: pub, invite: invite) == nil)
        #expect(gate.paired.isEmpty)
    }

    @Test("@spec WEB-6.4: When a local address is selected, the application shall generate a dedicated TLS identity that survives a restart and export only its public trust certificate.")
    func identity() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try WebLocalIdentity.load(address: "127.0.0.1", directory: directory)
        let next = try WebLocalIdentity.load(address: "127.0.0.1", directory: directory)
        let other = try WebLocalIdentity.load(address: "::1", directory: directory)
        #expect(first.rootDER == next.rootDER)
        #expect(first.rootDER != other.rootDER)
        #expect(!first.rootDER.isEmpty)
        _ = try first.provider()
    }

    @Test("@spec WEB-2.18: When sharing is stopped, the application shall still list remembered browsers and allow revocation before the listener restarts.")
    func offlineRevocation() async throws {
        let store = UserDefaults(suiteName: "WebOffline-\(UUID())")!
        let gate = WebBrowserApproval(registry: .init(store: store), origin: "test") { _ in true }
        let key = Curve25519.Signing.PrivateKey()
        let pub = key.publicKey.rawRepresentation
        let start = try #require(gate.challenge(key: pub, invite: gate.invite()))
        let proof = try key.signature(for: start.message)
        _ = try #require(await gate.authenticate(challenge: start.message, signature: proof, name: "Safari"))
        gate.revoke()
        let registry = WebBrowserRegistry(store: store)
        #expect(registry.paired.first?.key == pub)
        registry.forget(pub, origin: "test")
        let next = WebBrowserApproval(registry: .init(store: store), origin: "test") { _ in false }
        #expect(next.challenge(key: pub, invite: nil) == nil)
    }
}

private final class LANTestClient: NSObject, URLSessionDelegate {
    let certificate: Data

    init(certificate: Data) {
        self.certificate = certificate
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust,
              let anchor = SecCertificateCreateWithData(nil, certificate as CFData),
              SecTrustSetAnchorCertificates(trust, [anchor] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

extension WebPairingTests {
    @Test("@spec WEB-6.5: When a LAN browser trusts the exported certificate, the application shall complete HTTPS for the selected IP and withhold host data until browser approval.")
    func authenticatedTLS() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let address = "127.0.0.1"
        let identity = try WebLocalIdentity.load(address: address, directory: directory)
        let gate = WebBrowserApproval(registry: .init(store: UserDefaults(suiteName: "WebPairingTests-\(UUID())")!),
                                      origin: address) { _ in false }
        let server = WebServer(config: .init(port: 0, expectedHost: address,
                                             zmxExecutable: URL(fileURLWithPath: "/dev/null"), zmxDir: directory),
                               auth: .init { $0 == address }, bindAddresses: [address],
                               tlsProvider: try identity.provider(), localApproval: gate)
        try await server.startAsync()
        defer { server.stop() }
        guard case .listening(_, let port) = server.status else { Issue.record("not listening"); return }
        let client = URLSession(configuration: .ephemeral, delegate: LANTestClient(certificate: identity.rootDER),
                                delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        let url = try #require(URL(string: WebURLComposer.baseURL(host: address, port: port) + "sessions"))
        let (_, response) = try await client.data(from: url)
        #expect((response as? HTTPURLResponse)?.statusCode == 401)
    }
}
