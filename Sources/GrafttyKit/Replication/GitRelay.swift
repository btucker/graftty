import Foundation
import GrafttyProtocol

public enum GitRelayService: String, Codable, Sendable {
    case fetch = "git-upload-pack"
    case push = "git-receive-pack"
}

/// One Git connection carried from a host to the Mac that launched its work.
/// Offsets make a repeated request harmless when its reply was lost.
public enum GitRelayRequest: Codable, Sendable, Equatable {
    case open(id: UUID, service: GitRelayService, origin: String)
    case read(id: UUID, offset: Int)
    case write(id: UUID, offset: Int, data: Data, end: Bool)
    case close(id: UUID)
}

public enum GitRelayResponse: Codable, Sendable, Equatable {
    case ok
    /// Nothing changed. Send the same request again.
    case retry
    case data(Data, end: Bool)
    case error(String)
}

public enum GitRelay {
    public static let maximumChunkBytes = 256 * 1024
    /// Chunks shrink to this on a slow connection, where a larger one would miss every reply deadline.
    static let minimumChunkBytes = 32 * 1024

    /// Carries a request over the host's team channel to the parent Mac.
    public static func forward(_ request: GitRelayRequest, send: (Data) async throws -> Data) async -> ResponseMessage {
        do {
            let reply = try await send(JSONEncoder().encode(RemoteTeamRequest.gitRelay(request)))
            switch try JSONDecoder().decode(RemoteTeamResponse.self, from: reply) {
            case .gitRelay(let response): return .gitRelay(response)
            case .error(let message): return .error(message)
            default: return .error("Update Graftty on the Mac that launched this worktree.")
            }
        } catch TeamRPCSession.SessionError.timedOut {
            return .gitRelay(.retry)
        } catch {
            return .error("The connection to the Mac that launched this worktree was lost.")
        }
    }
}

/// A bounded byte queue between a blocking process pipe and polled requests.
final class GitRelayBuffer: @unchecked Sendable {
    private let condition = NSCondition()
    private let capacity: Int
    private var bytes = Data()
    /// Stream position of the first retained byte.
    private var start = 0
    private var ended = false
    private var closed = false
    /// Stream positions of the last chunk read.
    private var lastRead = 0..<0
    private var readLimit = GitRelay.maximumChunkBytes

    init(capacity: Int = 4 * GitRelay.maximumChunkBytes) { self.capacity = capacity }

    /// Blocks while the queue is full. Returns false once closed.
    func append(_ data: Data) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while bytes.count >= capacity, !closed { condition.wait() }
        guard !closed else { return false }
        bytes.append(data)
        condition.broadcast()
        return true
    }

    func finish() { condition.withLock { ended = true; condition.broadcast() } }
    func close() { condition.withLock { closed = true; bytes = Data(); condition.broadcast() } }

    /// Blocks for the next chunk. Returns nil at the end.
    func next() -> Data? {
        condition.lock()
        defer { condition.unlock() }
        while bytes.isEmpty, !ended, !closed { condition.wait() }
        guard !closed, !bytes.isEmpty else { return nil }
        let chunk = bytes
        start += chunk.count
        bytes = Data()
        condition.broadcast()
        return chunk
    }

    /// Reading at an offset acknowledges everything before it.
    func read(offset: Int) -> GitRelayResponse {
        condition.lock()
        defer { condition.unlock() }
        guard !closed, offset >= start, offset <= start + bytes.count else { return .error("The Git transfer lost its place.") }
        bytes = Data(bytes.dropFirst(offset - start))
        start = offset
        condition.broadcast()
        if !lastRead.isEmpty {
            // A repeated read means that the last reply was lost or too slow.
            readLimit = offset == lastRead.lowerBound
                ? max(readLimit / 2, GitRelay.minimumChunkBytes)
                : min(readLimit + GitRelay.minimumChunkBytes / 4, GitRelay.maximumChunkBytes)
        }
        let chunk = Data(bytes.prefix(readLimit))
        lastRead = offset..<(offset + chunk.count)
        return .data(chunk, end: ended && chunk.count == bytes.count)
    }

    func write(_ data: Data, offset: Int, end: Bool) -> GitRelayResponse {
        condition.lock()
        defer { condition.unlock() }
        let received = start + bytes.count
        guard offset >= 0, data.count <= GitRelay.maximumChunkBytes else { return .error("Invalid Git transfer.") }
        // The process can exit before Git finishes sending, such as after a refused push.
        if closed { return .ok }
        // The host chooses the offset, so check it before adding to it.
        guard offset <= received else { return .error("The Git transfer lost its place.") }
        if offset + data.count < received || (offset + data.count == received && (ended || !end)) { return .ok }
        guard !ended else { return .error("The Git transfer lost its place.") }
        if !data.isEmpty, bytes.count >= capacity { return .retry }
        // A smaller repeat can arrive before its original.
        bytes.append(data.dropFirst(received - offset))
        ended = end
        condition.broadcast()
        return .ok
    }
}
