import Foundation

/// Coalesces small outbound PTY writes before compression and SSH framing.
///
/// Rapid TUI updates (15–30 Hz agent spinners, progress bars, cursor moves)
/// otherwise emit dozens of tiny 10–300 B `writeAndFlush` calls per second,
/// each forcing a `Z_SYNC_FLUSH` and an SSH packet + AEAD tag. Leading-edge
/// and recent-input flushing preserves 0 ms interactive echo latency while
/// batching rapid follow-up chunks over a short window (`defaultWindow = 14 ms`).
///
/// Flushes immediately on:
///   - zero coalesce window (e.g. relayed streams whose upstream host already coalesced),
///   - leading edge after being idle for at least `window` since the last flush,
///   - recent PTY input within `recentInputWindow` (`defaultRecentInputWindow = 80 ms`),
///   - synchronized-output end (`ESU`: `\x1b[?2026l`, including when split across adjacent reads),
///   - reaching `maxBatchBytes` (32 KiB), or
///   - an explicit ordering barrier (checkpoint, page, grid, exit, EOF).
public struct TerminalOutputCoalescer: Sendable {
    /// Synchronized-output end sequence: `ESC [ ? 2 0 2 6 l`.
    public static let esuSequence: [UInt8] = [0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C]
    public static let defaultWindow: Duration = .milliseconds(14)
    public static let defaultRecentInputWindow: Duration = .milliseconds(80)
    public static let defaultMaxBatchBytes: Int = 32 * 1024

    public let window: Duration
    public let recentInputWindow: Duration
    public let maxBatchBytes: Int

    private var buffer = Data()
    /// Up to 7 trailing bytes from the previous chunk so an ESU sequence split
    /// across chunk boundaries still triggers an immediate flush.
    private var esuTail: [UInt8] = []
    private var lastFlushInstant: ContinuousClock.Instant?

    public init(
        window: Duration = defaultWindow,
        recentInputWindow: Duration = defaultRecentInputWindow,
        maxBatchBytes: Int = defaultMaxBatchBytes
    ) {
        self.window = window
        self.recentInputWindow = recentInputWindow
        self.maxBatchBytes = max(1, maxBatchBytes)
        self.esuTail.reserveCapacity(Self.esuSequence.count - 1)
    }

    public var isEmpty: Bool { buffer.isEmpty }
    public var bufferedBytes: Int { buffer.count }

    public enum EnqueueResult: Equatable, Sendable {
        /// Bytes are buffered; caller should schedule a timer flush if none is active.
        case buffered
        /// Batch hit leading-edge, recent input, size threshold, or ESU; emit immediately.
        case flushNow(Data)
    }

    /// Appends `bytes` and returns `.flushNow(batch)` if the stream should emit
    /// immediately (zero window, leading-edge idle `>= window`, recent PTY input
    /// within `recentInputWindow`, synchronized-output ESU, or `maxBatchBytes`).
    public mutating func append(
        _ bytes: Data,
        now: ContinuousClock.Instant = .now,
        lastInputInstant: ContinuousClock.Instant? = nil
    ) -> EnqueueResult {
        guard !bytes.isEmpty else { return .buffered }

        if window <= .zero {
            lastFlushInstant = now
            return .flushNow(bytes)
        }

        let isIdle = lastFlushInstant.map { $0.duration(to: now) >= window } ?? true
        let hasRecentInput: Bool
        if let lastInputInstant, recentInputWindow > .zero {
            hasRecentInput = lastInputInstant.duration(to: now) <= recentInputWindow
        } else {
            hasRecentInput = false
        }
        let immediateWithoutESU = isIdle || hasRecentInput || buffer.count + bytes.count >= maxBatchBytes
        if immediateWithoutESU {
            // Skip full-chunk ESU scan when already flushing immediately, but keep
            // the 7-byte ESU carry tail current for the next chunk if it buffers.
            updateESUTail(with: bytes)
            lastFlushInstant = now
            if buffer.isEmpty {
                return .flushNow(bytes)
            }
            buffer.append(bytes)
            return .flushNow(takeBatch())
        }

        if containsESU(in: bytes) {
            lastFlushInstant = now
            if buffer.isEmpty {
                return .flushNow(bytes)
            }
            buffer.append(bytes)
            return .flushNow(takeBatch())
        }

        buffer.append(bytes)
        return .buffered
    }

    /// Drains any buffered bytes (used on timer expiry or ordering barriers).
    public mutating func flush(now: ContinuousClock.Instant = .now) -> Data? {
        guard !buffer.isEmpty else { return nil }
        lastFlushInstant = now
        return takeBatch()
    }

    /// Clears buffered bytes, ESU carry state, and idle baseline (e.g. when entering hidden/paused mode).
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        esuTail.removeAll(keepingCapacity: true)
        lastFlushInstant = nil
    }

    private mutating func takeBatch() -> Data {
        let out = buffer
        buffer = Data()
        return out
    }

    private mutating func containsESU(in chunk: Data) -> Bool {
        let needle = Self.esuSequence
        let needleLen = needle.count
        let tailCount = esuTail.count

        let found: Bool = chunk.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            let count = raw.count

            // Check any ESU sequence split across (esuTail, chunk) without heap allocation.
            if tailCount > 0 {
                let prefixLen = min(count, needleLen - 1)
                let virtualLen = tailCount + prefixLen
                if virtualLen >= needleLen {
                    let maxStart = min(tailCount - 1, virtualLen - needleLen)
                    for start in 0...maxStart {
                        var matched = true
                        for j in 0..<needleLen {
                            let idx = start + j
                            let byte = idx < tailCount ? esuTail[idx] : base[idx - tailCount]
                            if byte != needle[j] {
                                matched = false
                                break
                            }
                        }
                        if matched { return true }
                    }
                }
            }

            // Check wholly within chunk.
            if count >= needleLen {
                let limit = count - needleLen
                var i = 0
                while i <= limit {
                    if base[i] == needle[0] {
                        var matched = true
                        for j in 1..<needleLen where base[i + j] != needle[j] {
                            matched = false
                            break
                        }
                        if matched { return true }
                    }
                    i += 1
                }
            }
            return false
        }

        updateESUTail(with: chunk)
        return found
    }

    private mutating func updateESUTail(with chunk: Data) {
        let carryLen = Self.esuSequence.count - 1
        chunk.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            if count >= carryLen {
                esuTail.removeAll(keepingCapacity: true)
                let start = count - carryLen
                for i in start..<count {
                    esuTail.append(base[i])
                }
            } else {
                let overflow = (esuTail.count + count) - carryLen
                if overflow > 0 {
                    esuTail.removeFirst(overflow)
                }
                for i in 0..<count {
                    esuTail.append(base[i])
                }
            }
        }
    }
}
