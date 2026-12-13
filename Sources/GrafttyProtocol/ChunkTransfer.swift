import Foundation

/// At most one request per endpoint and two chunks in memory. Structured
/// concurrency drains a pending read before the caller can close the handles.
package func transferChunks<Offset: FixedWidthInteger & SignedInteger & Sendable>(
    from start: Offset = 0, size: Offset, limit: Int, invalidChunk: any Error,
    isolation: isolated (any Actor)? = #isolation,
    read: @Sendable (Offset) async throws -> Data,
    append: (Offset, Data) async throws -> Void
) async throws {
    guard start >= 0, start <= size else { throw invalidChunk }
    guard start < size else { return }
    try Task.checkCancellation()
    var offset = start
    var bytes = try await read(offset)
    while true {
        try Task.checkCancellation()
        guard !bytes.isEmpty, bytes.count <= limit,
              let count = Offset(exactly: bytes.count), count <= size - offset else { throw invalidChunk }
        let end = offset + count
        if end == size {
            try await append(offset, bytes)
            return
        }
        async let next = read(end)
        do {
            try await append(offset, bytes)
        } catch {
            // Implicitly cancelling a speculative read closes the source
            // SSH channel, which later conversations may still need.
            _ = try? await next
            throw error
        }
        bytes = try await next
        offset = end
    }
}
