import Foundation

/// Only the host resolves provider references. A viewer can request a chat
/// row or an opaque chunk from its current connection, never a path or URL.
public enum CloudPreviewRequest: Codable, Sendable, Equatable {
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
