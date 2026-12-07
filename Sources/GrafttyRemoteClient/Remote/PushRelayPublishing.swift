#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyProtocol

extension PushRelayClient {
    /// The account lists candidate devices, while local pairing authorizes access to each alert.
    public func publish(_ event: RemoteNotificationEvent, deviceToken: String,
                        signingKey: Curve25519.Signing.PrivateKey, pairedKeys: Set<Data>,
                        isCurrent: @Sendable () async -> Bool = { true }) async throws -> [PushRelayResponse] {
        guard !pairedKeys.isEmpty, await isCurrent() else { return [] }
        let account = try await status(deviceToken: deviceToken)
        guard await isCurrent() else { return [] }

        let targets = try account.phones.sorted(by: { $0.deviceID < $1.deviceID }).compactMap {
            phone -> PushRelayRequest.Target? in
            guard let recipient = try? PushRecipientKey.recipient(phone.publicKey, pairedKeys: pairedKeys),
                  event.timestamp >= recipient.enabledAt else { return nil }
            let envelope = try PushRelayEnvelope.seal(event, signingKey: signingKey, publicKey: recipient.publicKey)
            return .init(phoneDeviceId: phone.deviceID, hpkeEncap: envelope.encap, ciphertext: envelope.ciphertext)
        }
        var name = event.origin.deviceLabel
        while name.utf8.count > 64 { name.removeLast() }
        var results: [PushRelayResponse] = []
        for offset in stride(from: 0, to: targets.count, by: 10) {
            guard await isCurrent() else { break }
            let batch = Array(targets[offset..<min(offset + 10, targets.count)])
            let id = event.id.uuidString + (targets.count > 10 ? ":\(offset / 10)" : "")
            let request = try PushRelayRequest(clientEventId: id, sourceDeviceName: name, targets: batch)
            results.append(try await send(request, deviceToken: deviceToken))
        }
        return results
    }
}
