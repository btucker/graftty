import Foundation

/// The address is relative to the host running the receiving terminal.
public struct WorktreeReference: Codable, Equatable, Sendable {
    public let path: String
    public let host: RemoteDeviceID?

    public init(path: String, host: RemoteDeviceID?) {
        self.path = path
        self.host = host
    }

    public func address(for terminalHost: RemoteDeviceID?) -> String? {
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        guard let host, host != terminalHost else { return path }
        guard !host.value.isEmpty, !host.value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return Self.qualifiedAddress(host: host, path: path)
    }

    public static let remotePrefix = "graftty-mac://"

    public static func qualifiedAddress(host: RemoteDeviceID, path: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let device = host.value.addingPercentEncoding(withAllowedCharacters: allowed)!
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed.union(CharacterSet(charactersIn: "/")))!
        return remotePrefix + device + encoded
    }
}
