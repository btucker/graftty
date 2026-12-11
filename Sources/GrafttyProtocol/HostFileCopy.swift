import Foundation

/// Each handle belongs to one authenticated management channel. Offsets count
/// raw bytes and allow either endpoint to reject skipped or duplicated chunks.
public enum HostFileRequest: Codable, Equatable, Sendable {
    public static let chunkSize = 128 * 1024

    case openSource(path: String)
    case openDestination(path: String, filename: String, size: Int64)
    case read(UUID, offset: Int64)
    case append(UUID, offset: Int64, bytes: Data)
    case commit(UUID)
    case close(UUID)
}

public enum HostFileReply: Codable, Equatable, Sendable {
    case source(UUID, size: Int64)
    case destination(UUID)
    case bytes(Data)
    case ok
}
