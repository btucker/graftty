import Foundation

/// Coalesces small outbound PTY writes before compression and SSH framing.
///
/// Rapid TUI updates (15–30 Hz agent spinners, progress bars, cursor moves)
/// otherwise emit dozens of tiny 10–300 B `writeAndFlush` calls per second,
/// each forcing a `Z_SYNC_FLUSH` and an SSH packet + AEAD tag. Batching over
/// a short window (`defaultWindow = 14 ms`) collapses spinner bursts into far
/// fewer packets while flushing immediately on:
///   - synchronized-output end (`ESU`: `\x1b[?2026l`, including when split
///     across adjacent reads),
///   - reaching `maxBatchBytes` (32 KiB), or
///   - an explicit ordering barrier (checkpoint, page, grid, exit, EOF).
public struct TerminalOutputCoalescer: Sendable {
    /// Synchronized-output end sequence: `ESC [ ? 2 0 2 6 l`.
    public static let esuSequence: [UInt8] = [0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C]
    public static let defaultWindow: Duration = .milliseconds(14)
    public static let defaultMaxBatchBytes: Int = 32 * 1024

    public let maxBatchBytes: Int
    private var buffer = Data()
    /// Up to 7 trailing bytes from the previous chunk so an ESU sequence split
    /// across chunk boundaries still triggers an immediate flush.
    private var esuTail: [UInt8] = []

    public init(maxBatchBytes: Int = defaultMaxBatchBytes) {
        self.maxBatchBytes = max(1, maxBatchBytes)
    }

    public var isEmpty: Bool { buffer.isEmpty }
    public var bufferedBytes: Int { buffer.count }

    public enum EnqueueResult: Equatable, Sendable {
        /// Bytes are buffered; caller should schedule a timer flush if none is active.
        case buffered
        /// Batch hit the size threshold or observed ESU; caller should emit immediately.
        case flushNow(Data)
    }

    /// Appends `bytes` and returns `.flushNow(batch)` if the batch reached
    /// `maxBatchBytes` or contains synchronized-output ESU (`\x1b[?2026l`).
    public mutating func append(_ bytes: Data) -> EnqueueResult {
        guard !bytes.isEmpty else { return .buffered }
        let sawESU = containsESU(in: bytes)
        buffer.append(bytes)
        if sawESU || buffer.count >= maxBatchBytes {
            return .flushNow(takeBatch())
        }
        return .buffered
    }

    /// Drains any buffered bytes (used on timer expiry or ordering barriers).
    public mutating func flush() -> Data? {
        guard !buffer.isEmpty else { return nil }
        return takeBatch()
    }

    /// Clears buffered bytes and ESU carry state (e.g. when entering hidden/paused mode).
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        esuTail.removeAll(keepingCapacity: true)
    }

    private mutating func takeBatch() -> Data {
        let out = buffer
        buffer = Data()
        return out
    }

    private mutating func containsESU(in chunk: Data) -> Bool {
        let needle = Self.esuSequence
        let carryLen = needle.count - 1
        var found = false

        if !esuTail.isEmpty {
            let prefixLen = min(chunk.count, carryLen)
            var combined = esuTail
            combined.append(contentsOf: chunk.prefix(prefixLen))
            if Self.containsSubsequence(needle, in: combined) {
                found = true
            }
        }
        if !found && chunk.count >= needle.count {
            if chunk.withUnsafeBytes({ raw -> Bool in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
                let count = raw.count
                let limit = count - needle.count
                var i = 0
                while i <= limit {
                    if base[i] == needle[0] {
                        var matched = true
                        for j in 1..<needle.count where base[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        if matched { return true }
                    }
                    i += 1
                }
                return false
            }) {
                found = true
            }
        }

        if chunk.count >= carryLen {
            esuTail = Array(chunk.suffix(carryLen))
        } else {
            esuTail.append(contentsOf: chunk)
            if esuTail.count > carryLen {
                esuTail.removeFirst(esuTail.count - carryLen)
            }
        }
        return found
    }

    private static func containsSubsequence(_ needle: [UInt8], in haystack: [UInt8]) -> Bool {
        guard haystack.count >= needle.count else { return false }
        let limit = haystack.count - needle.count
        for i in 0...limit {
            var matched = true
            for j in 0..<needle.count where haystack[i + j] != needle[j] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }
}
