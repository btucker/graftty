import Foundation

public struct PushTrustedHost: Codable, Sendable, Equatable {
    public let deviceID: RemoteDeviceID
    public let publicKey: Data

    public init(deviceID: RemoteDeviceID, publicKey: Data) {
        self.deviceID = deviceID
        self.publicKey = publicKey
    }
}

public enum PushNotificationReceiver {
    public enum Failure: Error { case invalidEnvelope, unpairedHost }

    public static func envelope(from userInfo: [AnyHashable: Any]) throws -> PushRelayEnvelope {
        guard let encrypted = userInfo["encrypted"] as? [String: Any],
              let encapsulated = encrypted["encap"] as? String, encapsulated.utf8.count <= 44,
              let ciphertext = encrypted["ciphertext"] as? String,
              ciphertext.utf8.count <= ((PushRelayEnvelope.maximumCiphertextBytes + 2) / 3) * 4,
              let key = Data(base64Encoded: encapsulated), key.count == 32,
              let data = Data(base64Encoded: ciphertext),
              data.count >= 16, data.count <= PushRelayEnvelope.maximumCiphertextBytes else {
            throw Failure.invalidEnvelope
        }
        return .init(encap: key, ciphertext: data)
    }

    public static func open(_ userInfo: [AnyHashable: Any], privateKey: Data,
                            hosts: [PushTrustedHost]) throws -> RemoteNotificationEvent {
        let event = try envelope(from: userInfo).openAuthenticated(privateKey: privateKey,
            pinnedHostKeys: hosts.map(\.publicKey))
        guard hosts.contains(where: { host in
            guard host.deviceID == event.origin.deviceID,
                  let key = try? RemoteIdentityPublicKey(rawRepresentation: host.publicKey) else { return false }
            return event.originFingerprint == RemoteIdentityFingerprint(of: key)
        }) else { throw Failure.unpairedHost }
        return event
    }
}
