import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Testing
@testable import GrafttyProtocol

struct SignedPushNotificationTests {
    @Test("@spec NOTIF-1.30: When a Mac prepares an encrypted push, the application shall accept recipient keys signed by a currently paired mobile device and reject unsigned or substituted keys.")
    func recipientKeyRequiresCurrentPairing() throws {
        let paired = Curve25519.Signing.PrivateKey()
        let unrelated = Curve25519.Signing.PrivateKey()
        let key = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
        let record = try PushRecipientKey(publicKey: key, signingKey: paired)
        let verified = try PushRecipientKey.recipient(record.rawRepresentation,
            pairedKeys: [paired.publicKey.rawRepresentation]).publicKey
        #expect(verified == key)
        #expect(throws: (any Error).self) {
            try PushRecipientKey.recipient(record.rawRepresentation, pairedKeys: [unrelated.publicKey.rawRepresentation])
        }
        #expect(throws: (any Error).self) {
            try PushRecipientKey.recipient(key, pairedKeys: [paired.publicKey.rawRepresentation])
        }
        var altered = record.rawRepresentation
        altered[altered.startIndex] ^= 1
        #expect(throws: (any Error).self) {
            try PushRecipientKey.recipient(altered, pairedKeys: [paired.publicKey.rawRepresentation])
        }
    }

    @Test("@spec NOTIF-1.31: When receiving an encrypted mobile push, the application shall reveal its content and route only after verifying the current paired host key and device identity.")
    func authenticatedEnvelopeRequiresMatchingPin() throws {
        let sender = Curve25519.Signing.PrivateKey()
        let recipient = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = try RemoteIdentityPublicKey(rawRepresentation: sender.publicKey.rawRepresentation)
        let fingerprint = RemoteIdentityFingerprint(of: publicKey)
        let device = RemoteDeviceID(value: "push-test-mac")
        let event = RemoteNotificationEvent(id: UUID(), kind: .agentStop,
            origin: .init(deviceID: device, deviceLabel: "Mac", relayDepth: 0),
            originFingerprint: fingerprint, worktreeID: "worktree", paneID: "pane-slot",
            title: "Attention", body: "Please respond", timestamp: Date())
        let envelope = try PushRelayEnvelope.seal(event, signingKey: sender,
            publicKey: recipient.publicKey.rawRepresentation)
        let userInfo: [AnyHashable: Any] = ["encrypted": [
            "encap": envelope.encap.base64EncodedString(),
            "ciphertext": envelope.ciphertext.base64EncodedString()
        ]]
        let trusted = PushTrustedHost(deviceID: device, publicKey: publicKey.rawRepresentation)
        #expect(try PushNotificationReceiver.open(userInfo, privateKey: recipient.rawRepresentation, hosts: [trusted]) == event)
        let differentDevice = RemoteDeviceID(value: "other-test-mac")
        #expect(throws: (any Error).self) {
            try PushNotificationReceiver.open(userInfo, privateKey: recipient.rawRepresentation,
                hosts: [.init(deviceID: differentDevice, publicKey: trusted.publicKey)])
        }
    }
}
