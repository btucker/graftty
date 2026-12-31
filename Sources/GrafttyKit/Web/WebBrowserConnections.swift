import Foundation
import NIOCore
import NIOWebSocket

/// Report activity, never a browser count. Several panes can belong to one tab.
public final class WebBrowserConnections: @unchecked Sendable {
    private let lock = NSLock()
    private var sockets = Set<ObjectIdentifier>()
    public var isConnected: Bool { lock.withLock { !sockets.isEmpty } }
    private let changed: @Sendable () -> Void

    public init(changed: @escaping @Sendable () -> Void = {}) {
        self.changed = changed
    }

    func connected(_ channel: Channel) {
        let id = ObjectIdentifier(channel)
        let first = lock.withLock { sockets.insert(id).inserted && sockets.count == 1 }
        if first { changed() }
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            let last = self.lock.withLock { self.sockets.remove(id) != nil && self.sockets.isEmpty }
            if last { self.changed() }
        }
    }
}

/// Browser JavaScript cannot ping, but the user agent automatically replies
/// even when a background tab's JavaScript timers are suspended.
final class WebBrowserHeartbeat: ChannelInboundHandler {
    typealias InboundIn = WebSocketFrame
    typealias OutboundOut = WebSocketFrame
    private let approval: WebBrowserApproval?
    private let presenceOnly: Bool
    private var waiting = false
    private var timer: RepeatedTask?

    init(approval: WebBrowserApproval?, presenceOnly: Bool) {
        self.approval = approval
        self.presenceOnly = presenceOnly
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let bound = context.loopBound
        let handler = NIOLoopBound(self, eventLoop: context.eventLoop)
        timer = context.eventLoop.scheduleRepeatedTask(initialDelay: .seconds(20), delay: .seconds(20)) { _ in
            handler.value.tick(context: bound.value)
        }
    }

    private func tick(context: ChannelHandlerContext) {
        if waiting || approval?.isActive(context.channel) == false {
            context.close(promise: nil)
            return
        }
        waiting = true
        context.writeAndFlush(wrapOutboundOut(.init(fin: true, opcode: .ping, data: ByteBuffer())), promise: nil)
    }

    func handlerRemoved(context: ChannelHandlerContext) { timer?.cancel() }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard approval?.isActive(context.channel) != false else { context.close(promise: nil); return }
        let frame = unwrapInboundIn(data)
        if frame.opcode == .pong {
            waiting = false
        } else if !presenceOnly {
            context.fireChannelRead(data)
        } else if frame.opcode == .ping {
            context.writeAndFlush(wrapOutboundOut(.init(fin: true, opcode: .pong, data: frame.unmaskedData)), promise: nil)
        } else {
            context.close(promise: nil)
        }
    }
}
