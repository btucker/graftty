#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

/// The exchange a device on the same network runs with a Mac to ask for
/// pairing. Nothing here touches a socket or a store, so the only parser a
/// stranger can reach is tested on every platform.
///
/// Both sides commit to a random nonce before either reveals one, and the
/// code covers every field both sent. Someone relaying between them cannot
/// choose a nonce after seeing the other's, so has one chance in a million
/// per attempt of making both screens match.
public enum NearbyPairing {
    public static let serviceType = "_graftty-pair._tcp"
    public static let protocolVersion = 1
    public static let maxMessageBytes = 4096
    static let maxNameBytes = 256
    static let maxDeviceIDBytes = 128
    static let commitmentLength = 32
    static let keyLength = 32

    /// Message 1, device to host.
    public struct Hello: Codable, Equatable, Sendable {
        public var version: Int
        public var deviceID: String
        public var displayName: String
        public var deviceKind: RemoteDeviceKind
        public var identityKey: Data
        public var agreementKey: Data
        public var nonceCommitment: Data
    }

    /// Message 2, host to device.
    public struct HostHello: Codable, Equatable, Sendable {
        public var identityKey: Data
        public var nonceCommitment: Data
    }

    /// Messages 3 and 4: each side's nonce.
    public struct Reveal: Codable, Equatable, Sendable {
        public var nonce: Data
    }

    /// Message 6, sent once a person has decided.
    public enum Outcome: Codable, Equatable, Sendable {
        case declined
        case accepted(sealedInvite: Data)
    }

    public enum Failure: Error, Equatable {
        case malformed, tooLarge, unexpected, badCommitment, unsupportedVersion, badKey
    }

    /// Splits a byte stream into message bodies. Each body follows a four-byte
    /// big-endian length.
    public struct Framer {
        private var buffer = Data()
        public init() {}

        /// The complete bodies now available. Throws as soon as a length
        /// prefix is over the cap, before any of that body is buffered.
        public mutating func append(_ bytes: Data) throws -> [Data] {
            buffer.append(bytes)
            var bodies: [Data] = []
            while buffer.count >= 4 {
                let length = buffer.prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard length > 0 else { throw Failure.malformed }
                guard length <= NearbyPairing.maxMessageBytes else { throw Failure.tooLarge }
                guard buffer.count >= 4 + length else { break }
                bodies.append(Data(buffer.dropFirst(4).prefix(length)))
                buffer = Data(buffer.dropFirst(4 + length))
            }
            return bodies
        }

        public static func frame(_ body: Data) -> Data {
            var framed = Data()
            withUnsafeBytes(of: UInt32(body.count).bigEndian) { framed.append(contentsOf: $0) }
            framed.append(body)
            return framed
        }
    }

    public static func commitment(to nonce: Data) -> Data { Data(SHA256.hash(data: nonce)) }

    /// What a Mac says about itself in its Bonjour record. Anyone on the
    /// network can read and copy it, so it carries nothing secret and proves
    /// nothing: the code a person compares is what ties a request to a device.
    ///
    /// @spec REMOTE-35.13
    /// The nearby pairing advertisement shall carry the protocol version, device ID, display name, device kind and identity key fingerprint of the host, and nothing else.
    public struct Advertisement: Equatable, Sendable {
        static let maxValueBytes = 200
        public let deviceID: String
        public let displayName: String
        public let kind: RemoteDeviceKind
        /// Lowercase hex of the SHA-256 of the host's identity key.
        public let fingerprint: String

        public init(deviceID: String, displayName: String, kind: RemoteDeviceKind, key: RemoteIdentityPublicKey) {
            self.deviceID = deviceID
            // One TXT entry holds 255 bytes, key included.
            var name = displayName
            while name.utf8.count > Self.maxValueBytes { name.removeLast() }
            self.displayName = name
            self.kind = kind
            fingerprint = NearbyPairing.fingerprint(of: key)
        }

        public var txt: [String: String] {
            ["v": String(NearbyPairing.protocolVersion), "id": deviceID, "name": displayName, "kind": kind.rawValue,
             "fp": fingerprint]
        }

        /// Nil for another protocol version or a record that is missing a field.
        public init?(txt: [String: String]) {
            guard txt["v"] == String(NearbyPairing.protocolVersion),
                  let deviceID = txt["id"], !deviceID.isEmpty, deviceID.utf8.count <= NearbyPairing.maxDeviceIDBytes,
                  let displayName = txt["name"], !displayName.isEmpty, displayName.utf8.count <= Self.maxValueBytes,
                  let kind = txt["kind"].flatMap(RemoteDeviceKind.init(rawValue:)),
                  let fingerprint = txt["fp"], fingerprint.utf8.count == 64 else { return nil }
            self.deviceID = deviceID
            self.displayName = displayName
            self.kind = kind
            self.fingerprint = fingerprint
        }
    }

    public static func fingerprint(of key: RemoteIdentityPublicKey) -> String {
        RemoteIdentityFingerprint(of: key).rawBytes.map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }

    /// The bytes of a message as sent. Keys are sorted so a session produces
    /// the same bytes each time it is asked.
    public static func encode<Message: Encodable>(_ message: Message) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(message)
    }

    static func decode<Message: Decodable>(_ type: Message.Type, from body: Data) throws -> Message {
        do { return try JSONDecoder().decode(type, from: body) } catch { throw Failure.malformed }
    }

    /// Every field of the four messages in a fixed order, each behind its
    /// length. It is built from the decoded values, never from the bytes
    /// received: JSON has many encodings of one message, and whoever sends
    /// the last message knows both nonces, so could search encodings until
    /// the other side showed a code of its choosing.
    static func transcript(hello: Hello, hostHello: HostHello, deviceNonce: Data, hostNonce: Data) -> Data {
        let fields: [Data] = [
            Data(String(hello.version).utf8), Data(hello.deviceID.utf8), Data(hello.displayName.utf8),
            Data(hello.deviceKind.rawValue.utf8), hello.identityKey, hello.agreementKey, hello.nonceCommitment,
            hostHello.identityKey, hostHello.nonceCommitment, deviceNonce, hostNonce,
        ]
        return fields.reduce(into: Data()) { $0.append(Framer.frame($1)) }
    }

    /// Whether an invite could be sealed to this key. Some 32-byte values are
    /// points that agree to nothing.
    static func isUsableAgreementKey(_ key: Data) -> Bool {
        guard key.count == keyLength,
              let recipient = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: key) else { return false }
        // CryptoKit throws for such a point. swift-crypto on Linux returns an
        // all-zero secret instead, which anyone could derive.
        guard let secret = try? Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: recipient) else {
            return false
        }
        return secret.withUnsafeBytes { $0.contains { $0 != 0 } }
    }

    /// Encrypts an invite to the key-agreement key a device sent in message 1.
    /// The result is a fresh public key followed by the sealed box; the
    /// transcript is bound in, so it opens only inside the same exchange.
    /// The seal does not say who made it. The device relies on the invite
    /// inside naming the host key from message 2, which it then pins.
    public static func seal(_ invite: String, to agreementKey: Data, transcript: Data) throws -> Data {
        guard agreementKey.count == keyLength else { throw Failure.badKey }
        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: agreementKey)
        let key = try sealingKey(
            secret: ephemeral.sharedSecretFromKeyAgreement(with: recipient),
            ephemeralKey: ephemeral.publicKey.rawRepresentation, transcript: transcript)
        return ephemeral.publicKey.rawRepresentation + (try ChaChaPoly.seal(Data(invite.utf8), using: key).combined)
    }

    public static func open(_ sealed: Data, with privateKey: Curve25519.KeyAgreement.PrivateKey,
                            transcript: Data) throws -> String {
        guard sealed.count > keyLength else { throw Failure.malformed }
        let ephemeralKey = Data(sealed.prefix(keyLength))
        let sender = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: ephemeralKey)
        let key = try sealingKey(
            secret: privateKey.sharedSecretFromKeyAgreement(with: sender),
            ephemeralKey: ephemeralKey, transcript: transcript)
        let opened = try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: Data(sealed.dropFirst(keyLength))), using: key)
        guard let invite = String(data: opened, encoding: .utf8) else { throw Failure.malformed }
        return invite
    }

    private static func sealingKey(secret: SharedSecret, ephemeralKey: Data, transcript: Data) throws -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(
            using: SHA256.self, salt: Data("graftty-pair-nearby-seal-1".utf8),
            sharedInfo: ephemeralKey + transcript, outputByteCount: 32)
    }
}

/// The host's side of one exchange. Feed it message bodies in order; any
/// failure ends the session for good.
public struct NearbyPairingHostSession {
    private enum Stage {
        case awaitingHello
        case awaitingReveal(NearbyPairing.Hello)
        case finished
    }

    private let hostIdentityKey: RemoteIdentityPublicKey
    private let nonce: Data
    private var stage = Stage.awaitingHello
    private var hostHello: NearbyPairing.HostHello?
    public private(set) var transcript = Data()

    public init(hostIdentityKey: RemoteIdentityPublicKey, nonce: Data = RunnerEnrollmentToken.makeNonce()) {
        self.hostIdentityKey = hostIdentityKey
        self.nonce = nonce
    }

    /// Takes message 1 and returns message 2.
    public mutating func receiveHello(_ body: Data) throws -> Data {
        guard case .awaitingHello = stage else { throw fail(.unexpected) }
        struct Probe: Decodable { let version: Int }
        guard let probe = try? NearbyPairing.decode(Probe.self, from: body) else { throw fail(.malformed) }
        guard probe.version == NearbyPairing.protocolVersion else { throw fail(.unsupportedVersion) }
        guard let hello = try? NearbyPairing.decode(NearbyPairing.Hello.self, from: body) else { throw fail(.malformed) }
        guard hello.identityKey.count == NearbyPairing.keyLength,
              NearbyPairing.isUsableAgreementKey(hello.agreementKey) else { throw fail(.badKey) }
        guard hello.nonceCommitment.count == NearbyPairing.commitmentLength,
              !hello.deviceID.isEmpty, hello.deviceID.utf8.count <= NearbyPairing.maxDeviceIDBytes,
              !hello.displayName.isEmpty, hello.displayName.utf8.count <= NearbyPairing.maxNameBytes
        else { throw fail(.malformed) }
        let hostHello = NearbyPairing.HostHello(
            identityKey: hostIdentityKey.rawRepresentation, nonceCommitment: NearbyPairing.commitment(to: nonce))
        self.hostHello = hostHello
        stage = .awaitingReveal(hello)
        return try NearbyPairing.encode(hostHello)
    }

    /// Takes message 3 and returns message 4, the request to show and its code.
    public mutating func receiveReveal(_ body: Data) throws -> (reply: Data, request: NearbyPairing.Hello, code: String) {
        guard case .awaitingReveal(let hello) = stage, let hostHello else { throw fail(.unexpected) }
        guard let reveal = try? NearbyPairing.decode(NearbyPairing.Reveal.self, from: body),
              reveal.nonce.count == RunnerEnrollmentToken.nonceLength else { throw fail(.malformed) }
        guard NearbyPairing.commitment(to: reveal.nonce) == hello.nonceCommitment else { throw fail(.badCommitment) }
        let reply = try NearbyPairing.encode(NearbyPairing.Reveal(nonce: nonce))
        transcript = NearbyPairing.transcript(hello: hello, hostHello: hostHello, deviceNonce: reveal.nonce, hostNonce: nonce)
        stage = .finished
        return (reply, hello, PairingVerificationCode.nearby(transcript: transcript))
    }

    private mutating func fail(_ failure: NearbyPairing.Failure) -> NearbyPairing.Failure {
        stage = .finished
        return failure
    }
}

/// The asking device's side of one exchange.
public struct NearbyPairingDeviceSession {
    private enum Stage {
        case awaitingHostHello
        case awaitingHostReveal(NearbyPairing.HostHello)
        case awaitingOutcome
        case finished
    }

    private let agreementKey: Curve25519.KeyAgreement.PrivateKey
    private let nonce: Data
    private let helloBody: Data
    /// The identity key the host sent in message 2, once it has.
    public private(set) var hostKey: RemoteIdentityPublicKey?
    private var stage = Stage.awaitingHostHello
    private let ownHello: NearbyPairing.Hello
    private var transcript = Data()

    public init(deviceID: String, displayName: String, kind: RemoteDeviceKind, identityKey: RemoteIdentityPublicKey,
                agreementKey: Curve25519.KeyAgreement.PrivateKey = .init(),
                nonce: Data = RunnerEnrollmentToken.makeNonce()) {
        self.agreementKey = agreementKey
        self.nonce = nonce
        // The host refuses a longer name; a person's device name is theirs to keep otherwise.
        var name = displayName
        while name.utf8.count > NearbyPairing.maxNameBytes { name.removeLast() }
        // Encoding these value types cannot fail.
        ownHello = NearbyPairing.Hello(
            version: NearbyPairing.protocolVersion, deviceID: deviceID, displayName: name, deviceKind: kind,
            identityKey: identityKey.rawRepresentation, agreementKey: agreementKey.publicKey.rawRepresentation,
            nonceCommitment: NearbyPairing.commitment(to: nonce))
        helloBody = (try? NearbyPairing.encode(ownHello)) ?? Data()
    }

    /// Message 1.
    public func hello() -> Data { helloBody }

    /// Takes message 2 and returns message 3.
    public mutating func receiveHostHello(_ body: Data) throws -> Data {
        guard case .awaitingHostHello = stage else { throw fail(.unexpected) }
        guard let hostHello = try? NearbyPairing.decode(NearbyPairing.HostHello.self, from: body) else { throw fail(.malformed) }
        guard let key = try? RemoteIdentityPublicKey(rawRepresentation: hostHello.identityKey) else { throw fail(.badKey) }
        guard hostHello.nonceCommitment.count == NearbyPairing.commitmentLength else { throw fail(.malformed) }
        hostKey = key
        stage = .awaitingHostReveal(hostHello)
        return try NearbyPairing.encode(NearbyPairing.Reveal(nonce: nonce))
    }

    /// Takes message 4 and returns the host's key and the code to show.
    public mutating func receiveHostReveal(_ body: Data) throws -> (hostKey: RemoteIdentityPublicKey, code: String) {
        guard case .awaitingHostReveal(let hostHello) = stage else { throw fail(.unexpected) }
        guard let reveal = try? NearbyPairing.decode(NearbyPairing.Reveal.self, from: body),
              reveal.nonce.count == RunnerEnrollmentToken.nonceLength else { throw fail(.malformed) }
        guard NearbyPairing.commitment(to: reveal.nonce) == hostHello.nonceCommitment else { throw fail(.badCommitment) }
        guard let hostKey else { throw fail(.unexpected) }
        transcript = NearbyPairing.transcript(hello: ownHello, hostHello: hostHello, deviceNonce: nonce, hostNonce: reveal.nonce)
        stage = .awaitingOutcome
        return (hostKey, PairingVerificationCode.nearby(transcript: transcript))
    }

    /// Takes message 6. Returns the invite, or nil when the host declined.
    public func openOutcome(_ body: Data) throws -> String? {
        guard case .awaitingOutcome = stage else { throw NearbyPairing.Failure.unexpected }
        switch try NearbyPairing.decode(NearbyPairing.Outcome.self, from: body) {
        case .declined: return nil
        case .accepted(let sealed):
            return try NearbyPairing.open(sealed, with: agreementKey, transcript: transcript)
        }
    }

    private mutating func fail(_ failure: NearbyPairing.Failure) -> NearbyPairing.Failure {
        stage = .finished
        return failure
    }
}
