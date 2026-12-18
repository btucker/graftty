import Foundation

/// Only the host resolves provider references. A viewer can request a chat
/// row or an opaque chunk from its current connection, never a path or URL.
public enum CloudPreviewRequest: Codable, Sendable, Equatable {
    // Allow the largest collection of 20 sequential 45-second reads,
    // plus profile validation or a delayed file listing on the host.
    package static let prepareTimeout: Duration = .seconds(20 * 45 + 60)
    case prepare(itemID: String)
    case read(id: UUID, offset: Int)
}

public enum CloudPreviewResponse: Codable, Sendable, Equatable {
    case offers([RemoteOpenOffer])
    case chunk(Data)
    case failure(String)
    case unavailable
}

public struct CloudPreviewReference: Codable, Sendable, Equatable {
    public let token: String
    public let digest: String
    public let filename: String
    public var output: String { "graftty-preview-" + token }

    public init(token: String, digest: String, filename: String) {
        self.token = token
        self.digest = digest
        self.filename = filename
    }
}
