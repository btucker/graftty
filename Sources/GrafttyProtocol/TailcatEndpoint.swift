import Foundation

/// Delivered only over a paired SSH channel or invite. The address contains a shared secret.
public struct TailcatEndpoint: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let address: String
    public let port: UInt16
    public var description: String { "TailcatEndpoint(redacted)" }
    public var debugDescription: String { description }

    public init(address: String, port: UInt16) {
        self.address = address
        self.port = port
    }
}
