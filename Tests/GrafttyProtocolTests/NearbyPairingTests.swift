#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation
import GrafttyProtocol
import Testing

struct NearbyPairingTests {
    /// Fixed inputs, so a failure reproduces. None of these is a real key.
    struct Inputs {
        var deviceID = "device-1"
        var name = "Test Phone"
        var deviceKey = Data(repeating: 1, count: 32)
        var agreementSeed = Data(repeating: 7, count: 32)
        var deviceNonce = Data(repeating: 3, count: 16)
        var hostKey = Data(repeating: 2, count: 32)
        var hostNonce = Data(repeating: 4, count: 16)

        func device() throws -> NearbyPairingDeviceSession {
            NearbyPairingDeviceSession(
                deviceID: deviceID, displayName: name, kind: .iphone,
                identityKey: try RemoteIdentityPublicKey(rawRepresentation: deviceKey),
                agreementKey: try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: agreementSeed),
                nonce: deviceNonce)
        }

        func host() throws -> NearbyPairingHostSession {
            NearbyPairingHostSession(hostIdentityKey: try RemoteIdentityPublicKey(rawRepresentation: hostKey), nonce: hostNonce)
        }

        /// Both codes from an honest run.
        func codes() throws -> (device: String, host: String) {
            var device = try device()
            var host = try host()
            let second = try host.receiveHello(device.hello())
            let third = try device.receiveHostHello(second)
            let revealed = try host.receiveReveal(third)
            return (try device.receiveHostReveal(revealed.reply).code, revealed.code)
        }
    }

    private static func json(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
    }

    private static func fields(_ body: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    @Test("@spec REMOTE-35.1: When a device and a host complete the nearby exchange, the application shall show both the same six-digit code derived from every field of the four messages.")
    func bothSidesDeriveTheSameCode() throws {
        let honest = try Inputs().codes()
        #expect(honest.device == honest.host)
        #expect(honest.host.count == 6)
        #expect(honest.host.allSatisfy { $0.isASCII && $0.isNumber })

        var changed: [Inputs] = []
        for change in 0..<7 {
            var inputs = Inputs()
            switch change {
            case 0: inputs.name = "Another Phone"
            case 1: inputs.deviceID = "device-2"
            case 2: inputs.deviceKey = Data(repeating: 9, count: 32)
            case 3: inputs.agreementSeed = Data(repeating: 8, count: 32)
            case 4: inputs.deviceNonce = Data(repeating: 5, count: 16)
            case 5: inputs.hostKey = Data(repeating: 6, count: 32)
            default: inputs.hostNonce = Data(repeating: 10, count: 16)
            }
            changed.append(inputs)
        }
        for inputs in changed {
            let codes = try inputs.codes()
            #expect(codes.device == codes.host)
            #expect(codes.host != honest.host)
        }
    }

    @Test("@spec REMOTE-35.19: When a nearby pairing message arrives in any encoding of the same fields, the application shall derive the same code, so that no one can steer a code by re-encoding a message.")
    func theCodeDependsOnFieldsNotOnTheirEncoding() throws {
        let inputs = Inputs()
        let honest = try inputs.codes().host
        // The same fields with a new key, another key order and other whitespace.
        func reencoded(_ body: Data, _ junk: String) throws -> Data {
            var fields = try Self.fields(body)
            fields["zz"] = junk
            return try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted])
        }
        // Whoever sends message 4 knows both nonces by then, so could try a
        // million encodings offline until the device showed a chosen code.
        for junk in ["a", "b", "c"] {
            var device = try inputs.device()
            var host = try inputs.host()
            let second = try host.receiveHello(try reencoded(device.hello(), junk))
            let third = try device.receiveHostHello(try reencoded(second, junk))
            let revealed = try host.receiveReveal(try reencoded(third, junk))
            let shown = try device.receiveHostReveal(try reencoded(revealed.reply, junk))
            #expect(revealed.code == honest)
            #expect(shown.code == honest)
            // The seal is bound to the same fields, so it still opens.
            let sealed = try NearbyPairing.seal("graftty-invite-1:x", to: revealed.request.agreementKey, transcript: host.transcript)
            #expect(try device.openOutcome(try NearbyPairing.encode(NearbyPairing.Outcome.accepted(sealedInvite: sealed))) == "graftty-invite-1:x")
        }
    }

    @Test("@spec REMOTE-35.2: If a revealed nonce does not match the commitment sent before it, then the application shall end the nearby exchange without raising a request.")
    func revealMustMatchCommitment() throws {
        let inputs = Inputs()
        var device = try inputs.device()
        var host = try inputs.host()
        let second = try host.receiveHello(device.hello())
        _ = try device.receiveHostHello(second)
        let lie = try Self.json(["nonce": Data(repeating: 0xEE, count: 16).base64EncodedString()])
        #expect(throws: NearbyPairing.Failure.badCommitment) { try host.receiveReveal(lie) }
        // Nothing more can be drawn from a session that failed.
        #expect(throws: NearbyPairing.Failure.unexpected) { try host.receiveReveal(lie) }

        var honestDevice = try inputs.device()
        var honestHost = try inputs.host()
        let third = try honestDevice.receiveHostHello(try honestHost.receiveHello(honestDevice.hello()))
        _ = try honestHost.receiveReveal(third)
        #expect(throws: NearbyPairing.Failure.badCommitment) { try honestDevice.receiveHostReveal(lie) }
    }

    @Test("@spec REMOTE-35.3: If a nearby pairing message is oversized, malformed, out of order or repeated, then the application shall reject it.")
    func rejectsBadInput() throws {
        let inputs = Inputs()
        let hello = try inputs.device().hello()

        // Framing survives any chunking.
        var stream = NearbyPairing.Framer.frame(hello)
        stream.append(NearbyPairing.Framer.frame(Data("{}".utf8)))
        var framer = NearbyPairing.Framer()
        var bodies: [Data] = []
        for byte in stream { bodies += try framer.append(Data([byte])) }
        #expect(bodies == [hello, Data("{}".utf8)])

        var atLimit = NearbyPairing.Framer()
        #expect(try atLimit.append(Data([0, 0, 0x10, 0x00])).isEmpty)
        var overLimit = NearbyPairing.Framer()
        #expect(throws: NearbyPairing.Failure.tooLarge) { try overLimit.append(Data([0, 0, 0x10, 0x01])) }
        var empty = NearbyPairing.Framer()
        #expect(throws: NearbyPairing.Failure.malformed) { try empty.append(Data([0, 0, 0, 0])) }

        // Out of order and repeated.
        var early = try inputs.host()
        #expect(throws: NearbyPairing.Failure.unexpected) { try early.receiveReveal(hello) }
        var repeated = try inputs.host()
        _ = try repeated.receiveHello(hello)
        #expect(throws: NearbyPairing.Failure.unexpected) { try repeated.receiveHello(hello) }
        var eagerDevice = try inputs.device()
        #expect(throws: NearbyPairing.Failure.unexpected) { try eagerDevice.receiveHostReveal(hello) }
        #expect(throws: NearbyPairing.Failure.unexpected) { try eagerDevice.openOutcome(hello) }

        // One bad field each.
        let good = try Self.fields(hello)
        let bad: [(String, Any, NearbyPairing.Failure)] = [
            ("version", 2, .unsupportedVersion),
            ("identityKey", Data(repeating: 1, count: 31).base64EncodedString(), .badKey),
            ("agreementKey", Data(repeating: 1, count: 33).base64EncodedString(), .badKey),
            // A point no invite could be sealed to.
            ("agreementKey", Data(count: 32).base64EncodedString(), .badKey),
            ("nonceCommitment", Data(repeating: 1, count: 16).base64EncodedString(), .malformed),
            ("deviceID", "", .malformed),
            ("displayName", "", .malformed),
            ("displayName", String(repeating: "n", count: 257), .malformed),
            ("deviceKind", "toaster", .malformed),
        ]
        for (key, value, failure) in bad {
            var fields = good
            fields[key] = value
            var host = try inputs.host()
            let body = try Self.json(fields)
            #expect(throws: failure, "\(key)") { try host.receiveHello(body) }
        }
        var garbage = try inputs.host()
        #expect(throws: NearbyPairing.Failure.malformed) { try garbage.receiveHello(Data("not json".utf8)) }

        var host = try inputs.host()
        _ = try host.receiveHello(hello)
        let shortNonce = try Self.json(["nonce": Data(repeating: 3, count: 15).base64EncodedString()])
        #expect(throws: NearbyPairing.Failure.malformed) { try host.receiveReveal(shortNonce) }

        var device = try inputs.device()
        let shortHostKey = try Self.json([
            "identityKey": Data(repeating: 2, count: 31).base64EncodedString(),
            "nonceCommitment": NearbyPairing.commitment(to: inputs.hostNonce).base64EncodedString(),
        ])
        #expect(throws: NearbyPairing.Failure.badKey) { try device.receiveHostHello(shortHostKey) }
    }

    @Test("@spec REMOTE-35.4: When a host accepts a nearby request, the application shall seal the invite so that only the device whose key agreement key and exchange produced the accepted code can open it.")
    func sealedInviteOpensOnlyForItsDevice() throws {
        let inputs = Inputs()
        var device = try inputs.device()
        var host = try inputs.host()
        let hello = device.hello()
        let third = try device.receiveHostHello(try host.receiveHello(hello))
        let revealed = try host.receiveReveal(third)
        _ = try device.receiveHostReveal(revealed.reply)

        // Larger than any invite the app issues: it must still fit one message.
        let invite = "graftty-invite-1:" + String(repeating: "A", count: 1800)
        let sealed = try NearbyPairing.seal(invite, to: revealed.request.agreementKey, transcript: host.transcript)
        let outcome = try NearbyPairing.encode(NearbyPairing.Outcome.accepted(sealedInvite: sealed))
        #expect(outcome.count <= NearbyPairing.maxMessageBytes)
        #expect(try device.openOutcome(outcome) == invite)
        #expect(try device.openOutcome(try NearbyPairing.encode(NearbyPairing.Outcome.declined)) == nil)

        let other = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data(repeating: 8, count: 32))
        #expect(throws: (any Error).self) { try NearbyPairing.open(sealed, with: other, transcript: host.transcript) }
        let own = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: inputs.agreementSeed)
        #expect(throws: (any Error).self) { try NearbyPairing.open(sealed, with: own, transcript: Data("another".utf8)) }
        #expect(throws: NearbyPairing.Failure.malformed) { try NearbyPairing.open(Data(count: 20), with: own, transcript: host.transcript) }

        // A relay that puts its own identity key in the request: the two screens
        // disagree, and it holds no key that opens what the host would send.
        var relayedFields = try Self.fields(hello)
        relayedFields["identityKey"] = Data(repeating: 0x55, count: 32).base64EncodedString()
        var victim = try inputs.device()
        var relayedHost = try inputs.host()
        let relayedThird = try victim.receiveHostHello(try relayedHost.receiveHello(try Self.json(relayedFields)))
        let relayedReveal = try relayedHost.receiveReveal(relayedThird)
        let victimCode = try victim.receiveHostReveal(relayedReveal.reply).code
        #expect(victimCode != relayedReveal.code)
        let relayedSeal = try NearbyPairing.seal(invite, to: relayedReveal.request.agreementKey, transcript: relayedHost.transcript)
        #expect(throws: (any Error).self) {
            try victim.openOutcome(try NearbyPairing.encode(NearbyPairing.Outcome.accepted(sealedInvite: relayedSeal)))
        }

        // A relay that substitutes its own key-agreement key could open the
        // payload, so the code must differ there too.
        var swappedFields = try Self.fields(hello)
        swappedFields["agreementKey"] = other.publicKey.rawRepresentation.base64EncodedString()
        var second = try inputs.device()
        var swappedHost = try inputs.host()
        let swappedThird = try second.receiveHostHello(try swappedHost.receiveHello(try Self.json(swappedFields)))
        let swappedReveal = try swappedHost.receiveReveal(swappedThird)
        #expect(try second.receiveHostReveal(swappedReveal.reply).code != swappedReveal.code)
    }

    @Test("@spec REMOTE-35.13: The nearby pairing advertisement shall carry the protocol version, device ID, display name, device kind and identity key fingerprint of the host, and nothing else.")
    func advertisementCarriesOnlyPublicIdentity() throws {
        let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32))
        let advertisement = NearbyPairing.Advertisement(deviceID: "mac-1", displayName: "Studio Mac", kind: .mac, key: key)
        let txt = advertisement.txt
        #expect(Set(txt.keys) == ["v", "id", "name", "kind", "fp"])
        #expect(txt["v"] == "1")
        #expect(txt["id"] == "mac-1")
        #expect(txt["name"] == "Studio Mac")
        #expect(txt["kind"] == "mac")
        #expect(txt["fp"] == NearbyPairing.fingerprint(of: key))
        #expect(txt["fp"]?.count == 64)
        #expect(NearbyPairing.Advertisement(txt: txt) == advertisement)
        // Every entry fits one TXT string, whatever the Mac is called.
        let long = NearbyPairing.Advertisement(deviceID: "mac-1", displayName: String(repeating: "é", count: 400), kind: .mac, key: key)
        #expect(long.txt.allSatisfy { $0.key.utf8.count + 1 + $0.value.utf8.count <= 255 })

        for (field, value) in [("v", "2"), ("id", ""), ("name", ""), ("kind", "toaster"), ("fp", "abc")] {
            var changed = txt
            changed[field] = value
            #expect(NearbyPairing.Advertisement(txt: changed) == nil, "\(field)")
            changed[field] = nil
            #expect(NearbyPairing.Advertisement(txt: changed) == nil, "missing \(field)")
        }
    }
}
