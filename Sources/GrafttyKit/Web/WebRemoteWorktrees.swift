import Foundation
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore
import NIOWebSocket

/// The worktrees a browser can reach that are not on this Mac: those on
/// connected Macs, and cloud agents.
public struct WebRemoteWorktrees: Sendable {
    public var rows: @Sendable () async -> [WorktreePanes]
    /// Whether a connected Mac offers this terminal now.
    public var hasTerminal: @Sendable (String) async -> Bool
    public var openTerminal: TerminalByteStreamFactory
    public var onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)?

    public init(
        rows: @escaping @Sendable () async -> [WorktreePanes] = { [] },
        hasTerminal: @escaping @Sendable (String) async -> Bool = { _ in false },
        openTerminal: @escaping TerminalByteStreamFactory = { _, _ in throw CancellationError() },
        onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)? = nil
    ) {
        self.rows = rows
        self.hasTerminal = hasTerminal
        self.openTerminal = openTerminal
        self.onTerminalActivity = onTerminalActivity
    }
}

/// Connects one browser to a terminal on another Mac. The browser speaks the
/// same protocol as for a local terminal, whose bridge runs `zmx attach`.
final class WebRemoteTerminalHandler: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame

    private let sessionName: String
    private let open: TerminalByteStreamFactory
    private let ownershipStore: SessionDisplayOwnershipStore
    private let ownershipBroadcaster: DisplayOwnershipBroadcaster
    private let onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)?
    private let input = RemoteTerminalInput()
    private var coordinator: TerminalAttachCoordinator?
    private var output: WebSocketOutput?
    private var relay: Task<Void, Never>?

    init(sessionName: String, open: @escaping TerminalByteStreamFactory,
         ownershipStore: SessionDisplayOwnershipStore, ownershipBroadcaster: DisplayOwnershipBroadcaster,
         onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)? = nil) {
        self.sessionName = sessionName
        self.open = open
        self.ownershipStore = ownershipStore
        self.ownershipBroadcaster = ownershipBroadcaster
        self.onTerminalActivity = onTerminalActivity
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        let output = WebSocketOutput(channel: channel)
        let accept: @Sendable (RemoteTerminalInput.Command) -> Void = { [input] command in
            // Dropping part of what was typed would run a different command.
            if !input.enqueue(command) { channel.close(promise: nil) }
        }
        let coordinator = TerminalAttachCoordinator(
            sessionName: sessionName, clientID: DisplayClientID("websocket-\(UUID().uuidString)"), defaultKind: .web,
            ownershipStore: ownershipStore, broadcaster: ownershipBroadcaster,
            sendText: { output.send(Data($0.utf8), opcode: .text) },
            resize: { accept(.resize($0)) },
            write: { accept(.write($0)) },
            // The terminal's programs read the other Mac's clipboard and files, not this one's.
            supportsImagePaste: false
        )
        self.output = output
        self.coordinator = coordinator
        onTerminalActivity?(.interactive)
        relay = Task(priority: .userInitiated) { [sessionName, open, input, onTerminalActivity] in
            await Self.relay(sessionName: sessionName, open: open, input: input, output: output,
                             coordinator: coordinator, channel: channel, onTerminalActivity: onTerminalActivity)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let frame = unwrapInboundIn(data)
        let payload = Data(frame.unmaskedData.readableBytesView)
        switch frame.opcode {
        case .binary:
            if !payload.isEmpty { onTerminalActivity?(.interactive) }
            coordinator?.handleBinary(payload)
        case .text:
            if let envelope = try? WebControlEnvelope.parse(payload) {
                switch envelope {
                case .takeControl, .ownerResize, .resize, .imagePaste:
                    onTerminalActivity?(.interactive)
                default:
                    break
                }
                coordinator?.handleControl(envelope)
            }
        case .ping:
            output?.send(payload, opcode: .pong)
        case .connectionClose:
            context.close(promise: nil)
        default:
            break
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

    func channelInactive(context: ChannelHandlerContext) {
        end()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) { end() }

    private func end() {
        coordinator?.detach()
        input.finish()
        relay?.cancel()
    }

    private static func relay(
        sessionName: String, open: TerminalByteStreamFactory, input: RemoteTerminalInput, output: WebSocketOutput,
        coordinator: TerminalAttachCoordinator, channel: Channel,
        onTerminalActivity: (@Sendable (RemoteTerminalSessionActivity) -> Void)?
    ) async {
        defer {
            output.send(Data(), opcode: .connectionClose)
            channel.eventLoop.execute { channel.close(promise: nil) }
        }
        let stream: any TerminalByteStream
        do {
            stream = try await open(sessionName, nil)
        } catch {
            output.send(Data(#"{"type":"error","message":"session unavailable"}"#.utf8), opcode: .text)
            return
        }
        onTerminalActivity?(.attached)
        defer { onTerminalActivity?(.detached) }
        (stream as? any TerminalSizeReporting)?.onPTYSize = { cols, rows in
            // Serialize the source's size with the hello that replays it.
            channel.eventLoop.execute { coordinator.handlePTYSize(cols: cols, rows: rows) }
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask(priority: .userInitiated) {
                for await command in input.commands {
                    switch command {
                    case .write(let bytes): do { try await stream.sendOwnerInput(bytes) } catch { return }
                    case .resize(let size): await stream.resize(cols: Int(size.cols), rows: Int(size.rows))
                    }
                    input.completed(command)
                }
            }
            group.addTask(priority: .userInitiated) {
                for await bytes in stream.inboundBytes {
                    // Waiting for each write paces the other Mac to this browser.
                    let frame = WebSocketFrame(fin: true, opcode: .binary, data: ByteBuffer(bytes: bytes))
                    do { try await channel.writeAndFlush(frame).get() } catch { return }
                }
            }
            await group.next()
            await stream.close()
            group.cancelAll()
        }
    }
}

/// Input and resizes for a remote terminal, in order, until it accepts them.
private final class RemoteTerminalInput: Sendable {
    enum Command: Sendable {
        case write(Data), resize(PtyProcess.WindowSize)

        var byteCount: Int { if case .write(let bytes) = self { bytes.count } else { 0 } }
    }

    private static let byteLimit = 8 * 1024 * 1024
    let commands: AsyncStream<Command>
    private let continuation: AsyncStream<Command>.Continuation
    private let pendingBytes = NIOLockedValueBox(0)

    init() { (commands, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(1024)) }

    /// False once more is waiting than this connection may hold.
    func enqueue(_ command: Command) -> Bool {
        let fits = pendingBytes.withLockedValue { pending in
            pending += command.byteCount
            return pending <= Self.byteLimit
        }
        guard fits else { return false }
        if case .dropped = continuation.yield(command) { return false }
        return true
    }

    func completed(_ command: Command) { pendingBytes.withLockedValue { $0 -= command.byteCount } }
    func finish() { continuation.finish() }
}
