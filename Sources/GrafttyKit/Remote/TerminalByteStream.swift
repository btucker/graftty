import Foundation
import GrafttyProtocol

/// Duplex byte stream for a single terminal session. The Mac-side
/// SSH `terminal` channel (`TerminalSessionHandler`) attaches one of
/// these per session via an injected `Factory` callback. Production
/// wires `Factory` to `zmx attach`; tests pass a fake.
public protocol TerminalIO: Sendable {
    /// True only when this stream's process can read this Mac's clipboard.
    /// Relays to another machine must not replace the intermediary clipboard.
    var usesHostClipboard: Bool { get }

    /// True only when this stream's shell reads this host's file system,
    /// so a path the host writes is one the shell can open (IOS-11.33).
    var sharesHostFileSystem: Bool { get }

    /// Send bytes to the underlying PTY (keystrokes from the remote
    /// client).
    func send(_ bytes: Data) async throws

    /// Input that has passed the host's display-owner gate. Implementations
    /// may deliver mouse reports without a second daemon leadership heuristic.
    func sendOwnerInput(_ bytes: Data) async throws

    /// Stop the stream and release any underlying resources (e.g.
    /// terminate the zmx attach process). Conformers **must** finish
    /// their output stream's continuation before returning —
    /// callers rely on this to exit their `for await` loop and reclaim
    /// the outbound forwarding task. A conformer that releases
    /// resources without calling `continuation.finish()` synchronously
    /// will leak that task.
    func close() async

    /// Adjust the underlying PTY's window size. Default implementation
    /// is a no-op so existing conformers don't break; the production
    /// `zmx attach` Process conformer overrides this to invoke
    /// `ioctl(TIOCSWINSZ, ...)` (or equivalent).
    func resize(cols: Int, rows: Int) async
}

public extension TerminalIO {
    var usesHostClipboard: Bool { false }
    var sharesHostFileSystem: Bool { false }
    func sendOwnerInput(_ bytes: Data) async throws { try await send(bytes) }
    func resize(cols: Int, rows: Int) async {}
}

public protocol TerminalByteStream: TerminalIO {
    /// Stream of bytes from the underlying PTY. Ends when the attachment closes.
    var inboundBytes: AsyncStream<Data> { get }
}

public protocol PagedTerminalStream: TerminalIO {
    /// Checkpoints, pages and live bytes in their original attachment order.
    var events: AsyncStream<PagedTerminalEvent> { get }
    func requestHistory(_ request: PagedTerminalHistoryRequest) async throws
    func requestCheckpoint() async throws
}

/// An item delivered by a zero-copy relaying paged stream: either a normal
/// `PagedTerminalEvent` or a pre-encoded `PagedTerminalBinary.RawFrame` whose
/// compressed payload can be forwarded directly without inflate/re-deflate.
public enum PagedTerminalRelayItem: Sendable {
    case event(PagedTerminalEvent)
    case rawBinary(PagedTerminalBinary.RawFrame)
    case streamSync(TerminalResumeCursor)
}

/// Optional capability on a `PagedTerminalStream` (implemented by Mac relays)
/// that yields pre-encoded binary paging frames without decoding or copying
/// compressed snapshot/page payloads.
public protocol PagedTerminalRawForwardingStream: PagedTerminalStream {
    var relayItems: AsyncStream<PagedTerminalRelayItem> { get }
}

/// Optional capability on a `TerminalIO` stream (implemented by Mac relays)
/// to forward downstream visibility/pause/resume control upstream so hidden
/// or previewed relayed panes pause upstream bandwidth too.
public protocol TerminalStreamControlForwarding: AnyObject, Sendable {
    func forwardVisibility(_ visibility: TerminalVisibility) async
    func forwardPause() async
    func forwardResume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64) async
}

public typealias PagedTerminalStreamFactory = @Sendable (String, DisplayGrid?) async throws -> any PagedTerminalStream

/// Factory the channel handler uses to obtain a stream for a given
/// session name.
public typealias TerminalByteStreamFactory = @Sendable (String, DisplayGrid?) async throws -> TerminalByteStream

/// Optional capability a `TerminalByteStream` conformer can add: reporting
/// live PTY-size changes. Not folded into `TerminalByteStream` itself
/// because most conformers (test fakes, non-PTY-backed streams) have no
/// notion of size events and would otherwise all need to carry a dead
/// stored property. Consumers that care (e.g. `TerminalSessionHandler`,
/// REMOTE-9.4) probe for conformance with `as?` instead of requiring it
/// on every `TerminalByteStream`.
public protocol TerminalSizeReporting: AnyObject {
    /// Invoked when a source grid becomes known. `ZmxAttachEngine` reports
    /// the snapshot grid before initial replay; pre-snapshot daemons retain
    /// legacy PTY-size polling as a compatibility fallback. May be called
    /// off the caller's thread — implementations document their own
    /// threading contract. Setting to `nil` removes any installed callback.
    var onPTYSize: ((_ cols: UInt16, _ rows: UInt16) -> Void)? { get set }
}

/// Optional capability a `TerminalByteStream` conformer can add: a
/// **synchronous** resize, alongside `TerminalByteStream.resize(cols:rows:)`'s
/// `async` signature. `TerminalSessionHandler`'s owner-gated resize seam
/// runs entirely on the SSH channel's event loop, and previously wrapped
/// every `resize` in its own unstructured `Task` to call the protocol's
/// async method — with no ordering guarantee between that `Task` and a
/// concurrently-queued PTY write (the exact FIFO hazard
/// `TerminalSessionHandler.ptyWriteContinuation`'s doc comment describes
/// for writes). A conformer whose resize is inherently synchronous
/// (`ZmxAttachEngine`'s `ioctl(TIOCSWINSZ)`) implements this so a caller
/// already on the right thread can invoke it directly, closing that
/// window. Probed for with `as?`, mirroring `TerminalSizeReporting` —
/// conformers/test fakes that only implement the protocol's `async`
/// resize keep working via the existing `Task`-wrapped fallback.
public protocol TerminalSyncResizing: AnyObject {
    func resize(cols: UInt16, rows: UInt16)
    /// REMOTE-9.12: apply the grid together with the owner's pixel size.
    /// Zero pixel fields mean unspecified. The default drops the pixels and
    /// forwards the grid, so grid-only conformers keep working.
    func resize(windowSize: PtyProcess.WindowSize) throws
}

public extension TerminalSyncResizing {
    func resize(windowSize: PtyProcess.WindowSize) throws {
        resize(cols: windowSize.cols, rows: windowSize.rows)
    }
}
