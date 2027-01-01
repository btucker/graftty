#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import SwiftASN1
import X509

public struct WebLocalIdentity: Codable, Sendable {
    public let rootDER: Data
    private let certificate: Data
    private let key: Data
    public let expiry: Date

    public func provider() throws -> WebTLSContextProvider {
        try WebTLSContextProvider(initial: WebTLSCertFetcher.buildContext(certPEM: certificate, keyPEM: key))
    }

    public static func load(address: String, directory: URL) throws -> Self {
        let bytes = try addressBytes(address)
        let file = directory.appendingPathComponent(bytes.map { String(format: "%02x", $0) }.joined() + ".json")
        if FileManager.default.fileExists(atPath: file.path) {
            let existing = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
            if existing.expiry > Date() { return existing }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Discard the issuing key after signing this one address. A copied
        // server key must never be able to sign another site's certificate.
        let authority = P256.Signing.PrivateKey()
        let leaf = P256.Signing.PrivateKey()
        let issuer = try DistinguishedName { CommonName("Graftty LAN " + UUID().uuidString) }
        let start = Date().addingTimeInterval(-300)
        let expiry = start.addingTimeInterval(365 * 86400)
        let identifier = ArraySlice(SHA256.hash(data: authority.publicKey.derRepresentation))
        let root = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(authority.publicKey),
            notValidBefore: start, notValidAfter: expiry, issuer: issuer, subject: issuer,
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true))
                SubjectKeyIdentifier(keyIdentifier: identifier)
            }, issuerPrivateKey: .init(authority))
        let server = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: .init(leaf.publicKey),
            notValidBefore: start, notValidAfter: expiry, issuer: issuer,
            subject: DistinguishedName { CommonName(address) },
            extensions: Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([.ipAddress(ASN1OctetString(contentBytes: bytes[...]))])
                AuthorityKeyIdentifier(keyIdentifier: identifier)
            }, issuerPrivateKey: .init(authority))
        let identity = try Self(rootDER: Data(root.serializeAsPEM().derBytes),
                                certificate: Data(server.serializeAsPEM().pemString.utf8),
                                key: Data(leaf.pemRepresentation.utf8), expiry: expiry)
        try JSONEncoder().encode(identity).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return identity
    }

    private static func addressBytes(_ address: String) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 16)
        if inet_pton(AF_INET, address, &bytes) == 1 { return Array(bytes.prefix(4)) }
        if inet_pton(AF_INET6, address, &bytes) == 1 { return bytes }
        throw URLError(.badURL)
    }
}
#endif
