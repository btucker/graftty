import Foundation
import GrafttyProtocol

public enum WebSocketFrame: Equatable {
    case text(String)
    case binary(Data)
    /// Decoded SSH paging control, distinct from raw terminal output.
    case paged(PagedTerminalEvent)
    /// Pre-encoded `PagedTerminalBinary` frame for zero-copy relay forwarding.
    case rawPaged(PagedTerminalBinary.RawFrame)
}

public protocol WebSocketClient: AnyObject {
    var supportsWebControlTextFrames: Bool { get }
    var supportsPagedHistory: Bool { get }
    /// True when the host negotiated `terminal-paged-v3` and accepts pipelined
    /// (`>= 2` in flight) history page requests without dropping concurrent ones.
    var supportsPipelinedPaging: Bool { get }
    /// True when the single-RTT attach request already delivered the initial
    /// ownership `.hello` on the wire so callers do not need a second RTT.
    var didBundleHello: Bool { get }
    func send(_ frame: WebSocketFrame) async throws
    /// Receives the next frame. Errors surface as thrown errors.
    func receive() async throws -> WebSocketFrame
    /// An exit already reported by SSH may still be behind buffered output
    /// when a renderer failure prevents the next receive.
    var reportedExitStatus: Int? { get }
    func close()
    /// Adjust the remote terminal's window size. TerminalSessionClient
    /// issues an SSH window-change channel request.
    /// Default: no-op so non-PTY consumers don't have to implement.
    func resize(cols: Int, rows: Int) async
    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int
    ) async
    /// A hello that also declares whether this app opens links the host addresses
    /// to its device. The default drops the declaration, so the host opens them.
    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int,
        opensLinks: Bool
    ) async
    func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async
    func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async
    /// IOS-4.43: owner resize carrying the terminal's pixel size. The
    /// default drops the pixels and forwards to the grid-only variant, so
    /// conformers that predate pixel reporting keep working.
    func ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: Int,
        rows: Int,
        pixels: TerminalPixelSize
    ) async
    /// Reports pane visibility (`visible`, `preview`, or `hidden`) to the host.
    func sendVisibility(_ visibility: TerminalVisibility) async
    /// Pauses live PTY streaming on the host while keeping the attachment open.
    func sendPause() async
    /// Best-effort synchronous close that pipelines a `.pause` frame ahead of
    /// channel EOF when supported so the host can park the warm stream without
    /// delaying local socket teardown.
    func closeAfterPause()
    /// Resumes live PTY streaming from a previously observed stream cursor.
    func sendResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async
    /// Reports that a decoupled consumer finished parsing `bytes` of previously
    /// delivered binary output. `processingNanoseconds` is nil when bytes were
    /// buffered or superseded without running the parser, so credit advances
    /// without distorting the adaptive parse-rate estimate.
    func acknowledgeOutputConsumed(bytes: Int, processingNanoseconds: UInt64?)
}

public extension WebSocketClient {
    var reportedExitStatus: Int? { nil }
    var supportsWebControlTextFrames: Bool { false }
    var supportsPagedHistory: Bool { false }
    var supportsPipelinedPaging: Bool { false }
    var didBundleHello: Bool { false }
    func resize(cols: Int, rows: Int) async {}
    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int
    ) async {}
    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int,
        opensLinks: Bool
    ) async {
        await sendHello(clientID: clientID, kind: kind, role: role, visible: visible, cols: cols, rows: rows)
    }
    func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async {}
    func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {}
    func ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: Int,
        rows: Int,
        pixels: TerminalPixelSize
    ) async {
        await ownerResize(clientID: clientID, epoch: epoch, cols: cols, rows: rows)
    }
    func sendVisibility(_ visibility: TerminalVisibility) async {}
    func sendPause() async {}
    func closeAfterPause() { close() }
    func sendResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async {}
    func acknowledgeOutputConsumed(bytes: Int, processingNanoseconds: UInt64?) {}
}
