import Foundation
import GrafttyProtocol

/// Bounded byte-sequence ring buffer for a single terminal stream.
///
/// Tracks `(incarnation, mutationEpoch, currentSeq)` and retains the most
/// recent `capacity` bytes of uncompressed live PTY output so a paused or
/// briefly backgrounded client can resume with `resume(incarnation,
/// mutationEpoch, lastSeq)` and receive only the missed bytes (0 bytes if
/// nothing changed) instead of a full checkpoint.
public struct TerminalOutputDeltaBuffer: Sendable {
    public static let defaultCapacity = 256 * 1024

    public let capacity: Int
    public private(set) var incarnation: UInt64
    public private(set) var mutationEpoch: UInt64
    /// Byte sequence corresponding to index 0 of `bytes`.
    public private(set) var startSeq: UInt64 = 0
    /// Byte sequence corresponding to the end of `bytes` (next byte's seq).
    public private(set) var currentSeq: UInt64 = 0
    private var bytes = Data()

    public init(incarnation: UInt64 = 0, mutationEpoch: UInt64 = 0, capacity: Int = defaultCapacity) {
        self.incarnation = incarnation
        self.mutationEpoch = mutationEpoch
        self.capacity = max(1, capacity)
    }

    public var cursor: TerminalResumeCursor {
        TerminalResumeCursor(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: currentSeq)
    }

    /// The currently retained tail bytes (at most `capacity`).
    public var bufferedBytes: Data { bytes }

    /// Anchors the buffer to a fresh checkpoint/incarnation (e.g. after READY
    /// or full checkpoint refresh).
    public mutating func reset(incarnation: UInt64, bumpEpoch: Bool = false) {
        if incarnation != self.incarnation {
            self.incarnation = incarnation
            self.mutationEpoch = 0
        } else if bumpEpoch {
            self.mutationEpoch &+= 1
        }
        self.startSeq = 0
        self.currentSeq = 0
        self.bytes.removeAll(keepingCapacity: true)
    }

    /// Invalidates prior delta continuity when a structural mutation (resize /
    /// grid change / reset) occurs while paused or active.
    public mutating func bumpMutationEpoch() {
        mutationEpoch &+= 1
        startSeq = 0
        currentSeq = 0
        bytes.removeAll(keepingCapacity: true)
    }

    /// Records uncompressed live PTY bytes into the bounded tail window.
    public mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        currentSeq &+= UInt64(chunk.count)
        if chunk.count >= capacity {
            let tail = Data(chunk.suffix(capacity))
            bytes = tail
            startSeq = currentSeq - UInt64(tail.count)
            return
        }
        bytes.append(chunk)
        if bytes.count > capacity {
            let overflow = bytes.count - capacity
            bytes.removeFirst(overflow)
            startSeq &+= UInt64(overflow)
        }
    }

    /// Returns the missed bytes since `cursor.lastSeq` when `cursor` matches
    /// the current `(incarnation, mutationEpoch)` and `lastSeq` falls within
    /// `[startSeq, currentSeq]`. Returns `Data()` when 0 bytes changed, or
    /// `nil` if the client must fall back to a full checkpoint.
    public func delta(for cursor: TerminalResumeCursor) -> Data? {
        guard incarnation != 0,
              cursor.incarnation == incarnation,
              cursor.mutationEpoch == mutationEpoch,
              cursor.lastSeq >= startSeq,
              cursor.lastSeq <= currentSeq else {
            return nil
        }
        if cursor.lastSeq == currentSeq {
            return Data()
        }
        let offset = Int(cursor.lastSeq - startSeq)
        guard offset >= 0, offset <= bytes.count else { return nil }
        return Data(bytes.dropFirst(offset))
    }
}
