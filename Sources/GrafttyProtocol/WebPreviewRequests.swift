import Foundation

/// `POST /host/previews`: the files a browser may open in a worktree. Answers `[RemoteOpenOffer]`.
public struct WebPreviewListRequest: Codable, Sendable, Equatable {
    public let worktreeID: String
    public init(worktreeID: String) { self.worktreeID = worktreeID }
}

/// `POST /host/previews/read`: one listed file's bytes. A file is named only by its offer ID.
public struct WebPreviewReadRequest: Codable, Sendable, Equatable {
    public let worktreeID: String
    public let id: UUID
    public init(worktreeID: String, id: UUID) {
        self.worktreeID = worktreeID
        self.id = id
    }
}
