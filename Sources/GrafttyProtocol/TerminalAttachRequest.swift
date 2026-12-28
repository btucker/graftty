import Foundation

/// Visibility mode reported by a remote terminal viewer so the host can
/// pause live PTY streaming for hidden panes and throttle preview tiles to
/// compact viewport snapshots.
///
/// @spec TERM-12.83: Terminal viewers shall classify pane visibility as one of `visible`, `preview`, or `hidden`.
public enum TerminalVisibility: String, Codable, Sendable, Equatable {
    case visible
    case preview
    case hidden
}

/// Monotonic position in a terminal stream used for fast pause/resume and
/// cross-reconnect delta catch-up without re-downloading full checkpoints
/// or wiping scrollback.
public struct TerminalResumeCursor: Codable, Sendable, Equatable {
    public let incarnation: UInt64
    public let mutationEpoch: UInt64
    public let lastSeq: UInt64

    public init(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) {
        self.incarnation = incarnation
        self.mutationEpoch = mutationEpoch
        self.lastSeq = lastSeq
    }

    /// Validates an in-channel `.resume` cursor against the last position
    /// already written to that open channel. Returns `lastSent` when the peer's
    /// cursor matches `(incarnation, mutationEpoch)` and is at or behind
    /// `lastSent` (clamping away in-flight bytes so they are not duplicated),
    /// or `nil` when the cursor drifted ahead or mismatched.
    public func clampedForOpenChannel(lastSent: TerminalResumeCursor) -> TerminalResumeCursor? {
        guard lastSent.incarnation != 0,
              incarnation == lastSent.incarnation,
              mutationEpoch == lastSent.mutationEpoch,
              lastSeq <= lastSent.lastSeq else {
            return nil
        }
        return lastSent
    }
}

/// Shared client-side tracker for a terminal stream's `(incarnation,
/// mutationEpoch, seq)` fast-resume cursor across Mac and iOS viewers.
public struct TerminalStreamCursorTracker: Sendable, Equatable {
    public private(set) var incarnation: UInt64 = 0
    public private(set) var mutationEpoch: UInt64 = 0
    public private(set) var seq: UInt64 = 0

    public init() {}

    public var current: TerminalResumeCursor? {
        guard incarnation != 0 else { return nil }
        return TerminalResumeCursor(
            incarnation: incarnation,
            mutationEpoch: mutationEpoch,
            lastSeq: seq
        )
    }

    public mutating func advance(bytes count: Int) {
        seq &+= UInt64(count)
    }

    public mutating func recordCheckpoint(incarnation: UInt64) {
        if incarnation != self.incarnation {
            mutationEpoch = 0
        }
        self.incarnation = incarnation
        seq = 0
    }

    public mutating func sync(incarnation: UInt64, mutationEpoch: UInt64, seq: UInt64) {
        self.incarnation = incarnation
        self.mutationEpoch = mutationEpoch
        self.seq = seq
    }

    public mutating func reset() {
        incarnation = 0
        mutationEpoch = 0
        seq = 0
    }
}

/// Optional ownership greeting bundled into `TerminalAttachRequest` so direct
/// and relayed attaches establish ownership without an extra post-attach RTT.
public struct TerminalAttachHello: Codable, Sendable, Equatable {
    public let clientID: DisplayClientID
    public let kind: DisplayClientKind
    public let role: DisplayClientRole
    public let visible: Bool
    public let cols: UInt16
    public let rows: UInt16
    /// True when this app opens links and files the host addresses to its device.
    /// Nil from older clients, and from a relay, which would never open them.
    public let opensLinks: Bool?

    public init(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: UInt16,
        rows: UInt16,
        opensLinks: Bool? = nil
    ) {
        self.clientID = clientID
        self.kind = kind
        self.role = role
        self.visible = visible
        self.cols = cols
        self.rows = rows
        self.opensLinks = opensLinks
    }

    public var envelope: WebControlEnvelope {
        .hello(
            clientID: clientID,
            kind: kind,
            role: role,
            visible: visible,
            cols: cols,
            rows: rows,
            opensLinks: opensLinks
        )
    }
}

/// Single-RTT terminal attach request sent on the `.stdErr` control carrier
/// immediately behind `SubsystemRequest(terminal-paged-v3@graftty.dev)`.
/// Combines session selection, viewport, credit window, paging capabilities,
/// optional visibility mode, optional fast-resume cursor, and optional
/// ownership `.hello` into one wire frame.
public struct TerminalAttachRequest: Codable, Sendable, Equatable {
    public static let wireType = "attachRequest"
    public static let ackWireType = "attachAck"

    public let type: String
    public let sessionName: String
    public let cols: UInt16
    public let rows: UInt16
    public let outputWindow: Int?
    public let pagingEncoding: String
    public let compressedOutput: Bool
    public let visibility: TerminalVisibility?
    public let resume: TerminalResumeCursor?
    public let hello: TerminalAttachHello?

    public init(
        sessionName: String,
        cols: UInt16,
        rows: UInt16,
        outputWindow: Int? = TerminalOutputCredit.clientWindowBytes,
        pagingEncoding: String = PagedTerminalBinary.encodingNameV2,
        compressedOutput: Bool = true,
        visibility: TerminalVisibility? = nil,
        resume: TerminalResumeCursor? = nil,
        hello: TerminalAttachHello? = nil
    ) {
        self.type = Self.wireType
        self.sessionName = sessionName
        self.cols = cols
        self.rows = rows
        self.outputWindow = outputWindow
        self.pagingEncoding = pagingEncoding
        self.compressedOutput = compressedOutput
        self.visibility = visibility
        self.resume = resume
        self.hello = hello
    }

    public func encoded() throws -> Data {
        try JSONEncoder.shared.encode(self)
    }

    public static func decode(_ data: Data) -> TerminalAttachRequest? {
        guard let req = try? JSONDecoder.shared.decode(TerminalAttachRequest.self, from: data),
              req.type == wireType,
              !req.sessionName.isEmpty else {
            return nil
        }
        return req
    }

    public static func encodeAck() -> Data {
        Data("{\"type\":\"\(ackWireType)\"}".utf8)
    }

    public static func isAck(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            return false
        }
        return type == ackWireType
    }
}
