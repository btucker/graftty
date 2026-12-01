import Foundation

/// Shared constants for the key-authenticated remote-access protocol.
public enum RemoteAccessProtocol {
    public static let version = 2
}

/// A persisted connection route retained for backward-compatible decoding of
/// saved pins and host entries.
public struct RemoteConnectionRoute: Codable, Sendable, Equatable, Hashable {
    public enum Kind: String, Codable, Sendable, Equatable, Hashable {
        case lan
        case tailscaleDNS
        case tailscaleIP
    }

    public let kind: Kind
    public let baseURL: URL

    public init(kind: Kind, baseURL: URL) {
        self.kind = kind
        self.baseURL = baseURL
    }
}
