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

    public init(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: UInt16,
        rows: UInt16
    ) {
        self.clientID = clientID
        self.kind = kind
        self.role = role
        self.visible = visible
        self.cols = cols
        self.rows = rows
    }

    public var envelope: WebControlEnvelope {
        .hello(
            clientID: clientID,
            kind: kind,
            role: role,
            visible: visible,
            cols: cols,
            rows: rows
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
