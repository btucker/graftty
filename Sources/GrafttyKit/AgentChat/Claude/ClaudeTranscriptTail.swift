import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Follows a growing transcript by byte offset. Only complete lines are
/// returned; a partial last line waits for the rest of its bytes.
final class ClaudeTranscriptTail {
    private var fileID: (dev_t, ino_t)?
    let url: URL
    /// The byte after the last complete line returned.
    private(set) var offset: UInt64
    /// Whether the last read began again at the first line.
    private(set) var hasStartedOver = false

    init(url: URL, startOffset: UInt64 = 0) {
        self.url = url
        offset = startOffset
    }

    func readAvailable() throws -> [Data] {
        let before = offset
        hasStartedOver = false
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var info = stat()
        if fstat(handle.fileDescriptor, &info) == 0 {
            let current = (info.st_dev, info.st_ino)
            if let fileID, fileID != current { offset = 0 }
            fileID = current
        }
        let size = try handle.seekToEnd()
        // A file rewritten shorter is a new file: read it from the start.
        if size < offset { offset = 0 }
        hasStartedOver = offset < before
        try handle.seek(toOffset: offset)
        guard let bytes = try handle.readToEnd(), let lastNewline = bytes.lastIndex(of: 0x0A) else { return [] }
        let complete = bytes[bytes.startIndex..<lastNewline]
        offset += UInt64(complete.count + 1)
        return complete.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
    }
}
