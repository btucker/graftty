import Foundation
import GrafttyProtocol

/// Bounded byte-sequence circular ring buffer for a single terminal stream.
///
/// Tracks `(incarnation, mutationEpoch, currentSeq)` and retains the most
/// recent `capacity` bytes of uncompressed live PTY output in an O(chunk.count)
/// circular `[UInt8]` ring buffer (zero `memmove` shifting on wrap) so a paused,
/// previewed, or briefly backgrounded client can resume with
/// `(incarnation, mutationEpoch, lastSeq)` and receive only the missed bytes
/// (0 bytes if nothing changed) instead of a full checkpoint.
public struct TerminalOutputDeltaBuffer: Sendable {
    public static let defaultCapacity = 256 * 1024

    public let capacity: Int
    public private(set) var incarnation: UInt64
    public private(set) var mutationEpoch: UInt64
    /// Byte sequence corresponding to the oldest retained byte in the ring.
    public private(set) var startSeq: UInt64 = 0
    /// Byte sequence corresponding to the end of retained bytes (next byte's seq).
    public private(set) var currentSeq: UInt64 = 0

    /// Backing storage: grows linearly up to `capacity` before first wrap to
    /// avoid allocating 256 KiB for idle panes, then operates as a fixed-size
    /// circular ring (`storage.count == capacity`, `0 <= writeIndex < capacity`).
    private var storage: [UInt8] = []
    private var writeIndex: Int = 0
    private var count: Int = 0

    public init(incarnation: UInt64 = 0, mutationEpoch: UInt64 = 0, capacity: Int = defaultCapacity) {
        self.incarnation = incarnation
        self.mutationEpoch = mutationEpoch
        self.capacity = max(1, capacity)
    }

    public var cursor: TerminalResumeCursor {
        TerminalResumeCursor(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: currentSeq)
    }

    /// Number of retained bytes currently stored (at most `capacity`).
    public var bufferedCount: Int { count }

    /// The currently retained tail bytes in logical chronological order (at most `capacity`).
    public var bufferedBytes: Data {
        copyBytes(offset: 0, length: count)
    }

    /// Anchors the buffer to a fresh checkpoint/incarnation (e.g. after READY
    /// or full checkpoint refresh).
    public mutating func reset(incarnation: UInt64, bumpEpoch: Bool = false) {
        if incarnation != self.incarnation {
            self.incarnation = incarnation
            self.mutationEpoch = 0
        } else if bumpEpoch {
            self.mutationEpoch &+= 1
        }
        clearRing()
    }

    /// Invalidates prior delta continuity when a structural mutation (resize /
    /// grid change / reset) occurs while paused or active.
    public mutating func bumpMutationEpoch() {
        mutationEpoch &+= 1
        clearRing()
    }

    /// Synchronizes `(incarnation, mutationEpoch, currentSeq)` to an upstream
    /// host's authoritative `.streamSync` cursor (for example, on a relay after
    /// an upstream-suppressed `.grid` advanced `mutationEpoch` ahead of the
    /// relay's local counter). Returns `true` when the cursor changed.
    @discardableResult
    public mutating func adoptUpstreamSync(_ synced: TerminalResumeCursor) -> Bool {
        guard synced.incarnation != 0 else { return false }
        if incarnation == synced.incarnation,
           mutationEpoch == synced.mutationEpoch,
           currentSeq == synced.lastSeq {
            return false
        }
        incarnation = synced.incarnation
        mutationEpoch = synced.mutationEpoch
        clearRing()
        startSeq = synced.lastSeq
        currentSeq = synced.lastSeq
        return true
    }

    /// Records uncompressed live PTY bytes into the bounded circular tail window
    /// in O(chunk.count) time with zero byte shifting.
    public mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        let chunkCount = chunk.count
        currentSeq &+= UInt64(chunkCount)

        if chunkCount >= capacity {
            if storage.count != capacity {
                storage = [UInt8](repeating: 0, count: capacity)
            }
            chunk.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let src = base.advanced(by: chunkCount - capacity)
                storage.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: src, count: capacity)
                }
            }
            writeIndex = 0
            count = capacity
            startSeq = currentSeq &- UInt64(capacity)
            return
        }

        if storage.count < capacity {
            let newCount = count + chunkCount
            if newCount <= capacity {
                storage.append(contentsOf: chunk)
                count = newCount
                writeIndex = newCount == capacity ? 0 : newCount
                return
            }
            // Transition once from linear prefix to full-capacity ring storage.
            storage.reserveCapacity(capacity)
            storage.append(contentsOf: repeatElement(0, count: capacity - storage.count))
        }

        let firstPart = min(chunkCount, capacity - writeIndex)
        let secondPart = chunkCount - firstPart
        chunk.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            storage.withUnsafeMutableBufferPointer { dst in
                guard let dstBase = dst.baseAddress else { return }
                dstBase.advanced(by: writeIndex).update(from: base, count: firstPart)
                if secondPart > 0 {
                    dstBase.update(from: base.advanced(by: firstPart), count: secondPart)
                }
            }
        }
        writeIndex = (writeIndex + chunkCount) % capacity
        let total = count + chunkCount
        if total > capacity {
            let overflow = total - capacity
            count = capacity
            startSeq &+= UInt64(overflow)
        } else {
            count = total
        }
    }

    /// Returns the missed bytes from `cursor.lastSeq` up to `upToSeq` (defaults
    /// to `currentSeq`) when `cursor` matches `(incarnation, mutationEpoch)` and
    /// both bounds fall within `[startSeq, currentSeq]` and within `maxBytes`
    /// (when specified). Returns `Data()` when 0 bytes changed, or `nil` if the
    /// client must fall back to a full checkpoint.
    public func delta(
        for cursor: TerminalResumeCursor,
        upToSeq: UInt64? = nil,
        maxBytes: Int? = nil
    ) -> Data? {
        guard incarnation != 0,
              cursor.incarnation == incarnation,
              cursor.mutationEpoch == mutationEpoch else {
            return nil
        }
        let endSeq = upToSeq ?? currentSeq
        guard endSeq >= startSeq,
              endSeq <= currentSeq,
              cursor.lastSeq >= startSeq,
              cursor.lastSeq <= endSeq else {
            return nil
        }
        let missed = endSeq - cursor.lastSeq
        if let maxBytes, missed > UInt64(max(0, maxBytes)) {
            return nil
        }
        if missed == 0 {
            return Data()
        }
        let deltaLen = Int(missed)
        let offset = Int(cursor.lastSeq - startSeq)
        guard offset >= 0, offset + deltaLen <= count else { return nil }
        return copyBytes(offset: offset, length: deltaLen)
    }

    private mutating func clearRing() {
        startSeq = 0
        currentSeq = 0
        writeIndex = 0
        count = 0
        if storage.count < capacity {
            storage.removeAll(keepingCapacity: true)
        }
    }

    private func copyBytes(offset: Int, length: Int) -> Data {
        guard length > 0 else { return Data() }
        if storage.count < capacity {
            return storage.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return Data() }
                return Data(bytes: base.advanced(by: offset), count: length)
            }
        }
        let readIndex = writeIndex >= count ? writeIndex - count : writeIndex + capacity - count
        let start = (readIndex + offset) % capacity
        let firstPart = min(length, capacity - start)
        let secondPart = length - firstPart
        var result = Data()
        result.reserveCapacity(length)
        storage.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            result.append(base.advanced(by: start), count: firstPart)
            if secondPart > 0 {
                result.append(base, count: secondPart)
            }
        }
        return result
    }
}
