import Foundation
import NIOCore
import NIOSSH

/// One-shot handler that resolves `waiter` with the peer's reply to a
/// `SubsystemRequest(wantReply: true)`, then removes itself so later
/// channel traffic flows past untouched.
final class SubsystemAckRelay: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = NIOAny
    private let waiter: SSHSubsystemReplyWaiter
    private let rejected: any Error
    private let closed: any Error

    init(waiter: SSHSubsystemReplyWaiter, rejected: any Error, closed: any Error) {
        self.waiter = waiter
        self.rejected = rejected
        self.closed = closed
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelSuccessEvent {
            waiter.finish(.success(()))
            context.pipeline.removeHandler(self, promise: nil)
        } else if event is ChannelFailureEvent {
            waiter.finish(.failure(rejected))
            context.pipeline.removeHandler(self, promise: nil)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        waiter.finish(.failure(closed))
        context.fireChannelInactive()
    }
}

/// Sends `SubsystemRequest(subsystem, wantReply: true)` on `child` and waits
/// for the reply that a `SubsystemAckRelay` bound to `waiter` observes,
/// closing `child` if the deadline passes or the caller is cancelled.
func requestSubsystem(
    _ subsystem: String,
    on child: Channel,
    waiter: SSHSubsystemReplyWaiter,
    timeout: Duration,
    timeoutError: any Error,
    initialFrame: Data? = nil
) async throws {
    // For read-only opening frames, send both in the same event-loop turn.
    // Always inspect the ACK first so a refusal wins over a racing write
    // failure and the caller can select a compatible subsystem.
    let write = initialFrame.map { _ in SSHReplyWaiter<Void>() }
    try await waiter.wait(
        timeout: timeout,
        timeoutError: timeoutError,
        onAbort: { child.close(promise: nil) },
        start: {
            let request = SSHChannelRequestEvent.SubsystemRequest(subsystem: subsystem, wantReply: true)
            guard let initialFrame, let write else {
                child.triggerUserOutboundEvent(request).whenFailure { waiter.finish(.failure($0)) }
                return
            }
            child.eventLoop.execute {
                child.triggerUserOutboundEvent(request).whenFailure { waiter.finish(.failure($0)) }
                child.writeAndFlush(child.allocator.buffer(bytes: initialFrame)).whenComplete { write.finish($0) }
            }
        }
    )
    // The peer can acknowledge selection while its data window is stalled.
    try await write?.wait(
        timeout: timeout,
        timeoutError: timeoutError,
        onAbort: { child.close(promise: nil) },
        start: {}
    )
}
