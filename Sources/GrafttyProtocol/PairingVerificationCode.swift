#if canImport(CryptoKit)
import CryptoKit
#else
@preconcurrency import Crypto
#endif
import Foundation

/// The short code a host and a pairing device both show, so the person
/// accepting can tell the request in front of them came from their device.
///
/// @spec REMOTE-34.1
/// The pairing verification code shall be six digits derived from the host key, the device key, the invite secret and the device nonce.
public enum PairingVerificationCode {
    /// For an invite redeemed on a Mac host. The secret and the nonce travel
    /// only inside the encrypted sign-in, so someone who knows both public
    /// keys still cannot predict the code.
    public static func invite(hostKey: RemoteIdentityPublicKey, deviceKey: RemoteIdentityPublicKey,
                              secret: Data, nonce: Data) -> String {
        digits(salt: "graftty-pair-invite-1", fields: [hostKey.rawRepresentation, deviceKey.rawRepresentation, secret, nonce])
    }

    /// For a request made over the local network. The transcript holds every
    /// byte of the four messages, including a nonce from each side that was
    /// committed to before the other's was known.
    public static func nearby(transcript: Data) -> String {
        digits(salt: "graftty-pair-nearby-1", fields: [transcript])
    }

    /// Six digits in pairs, as shown on both screens.
    public static func display(_ code: String) -> String {
        stride(from: 0, to: code.count, by: 2).map { offset -> String in
            let start = code.index(code.startIndex, offsetBy: offset)
            return String(code[start..<(code.index(start, offsetBy: 2, limitedBy: code.endIndex) ?? code.endIndex)])
        }.joined(separator: " ")
    }

    /// Each field is length-prefixed so no two field lists share an encoding.
    static func digits(salt: String, fields: [Data]) -> String {
        var material = Data()
        for field in fields {
            withUnsafeBytes(of: UInt32(field.count).bigEndian) { material.append(contentsOf: $0) }
            material.append(field)
        }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: material), salt: Data(salt.utf8),
                                         outputByteCount: 8)
        let value = key.withUnsafeBytes { $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
        let code = String(value % 1_000_000)
        return String(repeating: "0", count: 6 - code.count) + code
    }
}
