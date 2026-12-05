import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The exact signed bytes are carried inside HPKE, avoiding JSON canonicalization
/// differences between the publishing Mac and the notification extension.
public struct SignedPushNotification: Codable, Sendable, Equatable {
    public let payload: Data
    public let hostPublicKey: Data
    public let signature: Data
    private static let domain = Data("graftty.push.signature.v1\0".utf8)

    public enum Failure: Error, Equatable { case untrustedHost, invalidSignature, invalidOrigin }

    public init(event: RemoteNotificationEvent, signingKey: Data) throws {
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: signingKey)
        hostPublicKey = key.publicKey.rawRepresentation
        try Self.validateOrigin(event, publicKey: hostPublicKey)
        payload = try JSONEncoder().encode(event)
        signature = try key.signature(for: Self.domain + payload)
    }

    public func verifiedEvent(pinnedHostKeys: [Data]) throws -> RemoteNotificationEvent {
        guard pinnedHostKeys.contains(hostPublicKey) else { throw Failure.untrustedHost }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: hostPublicKey)
        guard key.isValidSignature(signature, for: Self.domain + payload) else { throw Failure.invalidSignature }
        let event = try JSONDecoder().decode(RemoteNotificationEvent.self, from: payload)
        try Self.validateOrigin(event, publicKey: hostPublicKey)
        return event
    }

    private static func validateOrigin(_ event: RemoteNotificationEvent, publicKey: Data) throws {
        let fingerprint = RemoteIdentityFingerprint(of: try RemoteIdentityPublicKey(rawRepresentation: publicKey))
        guard event.originFingerprint == fingerprint, event.origin.relayDepth == 0,
              event.timestamp.timeIntervalSinceReferenceDate.isFinite, !event.worktreeID.isEmpty else {
            throw Failure.invalidOrigin
        }
    }
}

/// Shared by the host publisher and connected-session notifications on the phone.
public enum PushNotificationIdentity {
    public static func eventID(originDeviceID: RemoteDeviceID, worktreeID: String,
        paneID: String?, kind: RemoteNotificationEvent.Kind, timestamp: Date) -> UUID {
        let fields = [originDeviceID.value, worktreeID,
            paneID.map { "pane:" + $0 } ?? "no-pane", kind.rawValue,
            String(timestamp.timeIntervalSinceReferenceDate.bitPattern)]
        let data = Data(("graftty.push.event.v1:" + fields.map { "\($0.utf8.count):\($0)" }.joined()).utf8)
        var bytes = Array(SHA256.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

/// A versioned HPKE recipient key signed by the mobile device's pairing key.
/// Graftty-server stores and returns these opaque registration bytes.
public struct PushRecipientKey: Sendable {
    private static let domain = Data("graftty.push.recipient.v1\0".utf8)
    public let rawRepresentation: Data

    public init(publicKey: Data, signingKey: Curve25519.Signing.PrivateKey, enabledAt: Date = .distantPast) throws {
        guard publicKey.count == 32 else { throw Failure.invalidKey }
        let timestamp = enabledAt.timeIntervalSinceReferenceDate.bitPattern.bigEndian
        let record = publicKey + signingKey.publicKey.rawRepresentation + withUnsafeBytes(of: timestamp) { Data($0) }
        rawRepresentation = record + (try signingKey.signature(for: Self.domain + record))
    }

    public enum Failure: Error { case invalidKey, unpairedRecipient }

    public static func recipient(_ record: Data, pairedKeys: Set<Data>) throws -> (publicKey: Data, enabledAt: Date) {
        guard record.count == 136 else { throw Failure.invalidKey }
        let identity = Data(record.dropFirst(32).prefix(32))
        guard pairedKeys.contains(identity) else { throw Failure.unpairedRecipient }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: identity)
        guard key.isValidSignature(Data(record.suffix(64)), for: domain + record.prefix(72))
        else { throw Failure.invalidKey }
        let bits = record.dropFirst(64).prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        let time = Double(bitPattern: bits)
        guard time.isFinite else { throw Failure.invalidKey }
        return (Data(record.prefix(32)), Date(timeIntervalSinceReferenceDate: time))
    }
}

/// Selects APNs only after both ends of a paired route have enabled it on the
/// same relay account. The dates preserve local delivery for older occurrences.
public struct PushDeliveryScope: Codable, Sendable, Hashable {
    public let account: String
    public let enabledAt: Date

    public init(account: String, enabledAt: Date) {
        self.account = account
        self.enabledAt = enabledAt
    }

    public func selectsPush(for receiver: Self?, occurredAt: Date) -> Bool {
        guard let receiver, receiver.account == account else { return false }
        return occurredAt >= max(enabledAt, receiver.enabledAt)
    }
}
