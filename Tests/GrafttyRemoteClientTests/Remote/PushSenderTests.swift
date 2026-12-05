import CryptoKit
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyRemoteClient

struct PushSenderTests {
    @Test("@spec NOTIF-1.13: When an agent requests input while GrafttyMobile is suspended or terminated, the application shall send an encrypted APNs alert through Graftty-server to the paired device and route activation to its authenticated host, worktree, and pane.")
    func sendAndOpenThroughRelayContract() async throws {
        let mac = Curve25519.Signing.PrivateKey()
        let phone = Curve25519.Signing.PrivateKey()
        let unpaired = Curve25519.Signing.PrivateKey()
        let encryption = Curve25519.KeyAgreement.PrivateKey()
        let registered = try PushRecipientKey(publicKey: encryption.publicKey.rawRepresentation, signingKey: phone)
        let unrelated = try PushRecipientKey(publicKey: encryption.publicKey.rawRepresentation, signingKey: unpaired)
        let future = try PushRecipientKey(publicKey: encryption.publicKey.rawRepresentation, signingKey: phone,
                                          enabledAt: .distantFuture)
        let recorder = RelayRecorder(status: try JSONSerialization.data(withJSONObject: ["phones": [
            ["device_id": "paired", "display_name": "Phone", "hpke_pub": registered.rawRepresentation.base64EncodedString()],
            ["device_id": "unpaired", "display_name": "Other", "hpke_pub": unrelated.rawRepresentation.base64EncodedString()],
            ["device_id": "later", "display_name": "Later", "hpke_pub": future.rawRepresentation.base64EncodedString()]
        ]]))
        let api = try PushRelayClient(baseURL: #require(URL(string: "https://notifications.example.test")),
            transport: { try await recorder.respond($0) })
        let macKey = try RemoteIdentityPublicKey(rawRepresentation: mac.publicKey.rawRepresentation)
        let deviceID = RemoteDeviceID(value: "test-mac")
        let event = RemoteNotificationEvent(id: UUID(), kind: .agentStop,
            origin: .init(deviceID: deviceID, deviceLabel: "Mac", relayDepth: 0),
            originFingerprint: .init(of: macKey), worktreeID: "worktree", paneID: "slot",
            title: "Needs input", body: "Confirm?", timestamp: Date())
        let response = try await api.publish(event, deviceToken: "test-token", signingKey: mac,
                                            pairedKeys: [phone.publicKey.rawRepresentation])
        #expect(response.map(\.status) == [.delivered])
        let requests = await recorder.requests
        #expect(requests.map(\.url?.path) == ["/v1/status", "/v1/push"])
        let data = try #require(requests.last?.httpBody)
        let push = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(push["clientEventId"] as? String == event.id.uuidString)
        let targets = try #require(push["targets"] as? [[String: String]])
        #expect(targets.map { $0["phoneDeviceId"] } == ["paired"])
        let receipt: [AnyHashable: Any] = ["encrypted": [
            "encap": try #require(targets.first?["hpkeEncap"]),
            "ciphertext": try #require(targets.first?["ciphertext"])
        ]]
        #expect(try PushNotificationReceiver.open(receipt, privateKey: encryption.rawRepresentation,
            hosts: [.init(deviceID: deviceID, publicKey: mac.publicKey.rawRepresentation)]) == event)
    }

    private actor RelayRecorder {
        let status: Data
        private(set) var requests: [URLRequest] = []

        init(status: Data) { self.status = status }

        func respond(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            if url.path == "/v1/status" { return (status, response) }
            let body = #"{"status":"PUSH_STATUS_DELIVERED","todayCount":1,"tier":"TIER_1_NORMAL","plan":"PLAN_FREE"}"#
            return (Data(body.utf8), response)
        }
    }
}
