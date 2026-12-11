import Foundation
import GrafttyKit
import GrafttyProtocol
import NIOConcurrencyHelpers
import NIOCore

/// Server-side handler for `panes-state@graftty.dev` (v1/v2/v2z) and
/// `panes-state-v3@graftty.dev` SSH channels.
/// Installs *after* `LengthPrefixedFraming.makeFrameDecoder()` and
/// `LengthPrefixedFraming.makeFramePrepender()` (and `CompressedFrameCodec` on
/// v2z/v3) in the child-channel pipeline, so it reads/writes one `ByteBuffer`
/// per JSON envelope.
///
/// On v1/v2/v2z, starts pushing immediately on `channelActive`.
/// On v3, waits for the client's `.hello(lastRevision:directDeviceIDs:)` before
/// emitting the initial resume delta or snapshot, and forwards subsequent
/// `.hello` frames to update direct-peer exclusions or request a resync.
public final class PanesStateChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer

    public typealias Subscribe = @Sendable (
        @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> Cancellable

    public struct V3ClientHello: Sendable, Equatable {
        public let lastRevision: String?
        public let directDeviceIDs: [RemoteDeviceID]

        public init(lastRevision: String? = nil, directDeviceIDs: [RemoteDeviceID] = []) {
            self.lastRevision = lastRevision
            self.directDeviceIDs = directDeviceIDs
        }
    }

    public struct V3SubscriptionHandle: Sendable {
        private let _updateHello: @Sendable (V3ClientHello) async -> Void
        private let _cancel: @Sendable () -> Void

        public init(
            updateHello: @escaping @Sendable (V3ClientHello) async -> Void = { _ in },
            cancel: @escaping @Sendable () -> Void
        ) {
            self._updateHello = updateHello
            self._cancel = cancel
        }

        public func updateHello(_ hello: V3ClientHello) async {
            await _updateHello(hello)
        }

        public func cancel() {
            _cancel()
        }
    }

    public typealias V3Subscribe = @Sendable (
        V3ClientHello,
        @escaping @Sendable (PanesStatePublication) async -> Void
    ) async -> V3SubscriptionHandle

    public struct Cancellable: Sendable {
        private let _cancel: @Sendable () -> Void
        public init(cancel: @escaping @Sendable () -> Void) { self._cancel = cancel }
        public func cancel() { _cancel() }
    }

    /// Maximum accepted inbound frame size on v3 channels (`.hello` + `.ping`).
    public static let maximumV3InboundBytes = 64 * 1024
    /// Maximum accepted `directDeviceIDs` entries per `.hello`.
    private static let maxDirectDeviceIDs = 256

    private let subscribe: Subscribe?
    private let v3Subscribe: V3Subscribe?
    private let supportsKeepalive: Bool
    private static let encodedPong: Data = (try? JSONEncoder.shared.encode(PanesStateMessage.pong)) ?? Data(#"{"type":"pong"}"#.utf8)
    private var pendingPong = false  // Event-loop confined.
    private let lock = NIOLock()
    private var isInactive = false
    private var started = false
    private var cancellable: Cancellable?
    private var v3Handle: V3SubscriptionHandle?
    private var v3HelloStarted = false
    private var v3PendingUpdate: V3ClientHello?
    private var v3UpdateWaiter: CheckedContinuation<V3ClientHello?, Never>?
    private var v3HelloTask: Task<Void, Never>?

    public init(subscribe: @escaping Subscribe, supportsKeepalive: Bool = false) {
        self.subscribe = subscribe
        self.v3Subscribe = nil
        self.supportsKeepalive = supportsKeepalive
    }

    public init(v3Subscribe: @escaping V3Subscribe) {
        self.subscribe = nil
        self.v3Subscribe = v3Subscribe
        self.supportsKeepalive = true
    }

    public func handlerAdded(context: ChannelHandlerContext) {
        if context.channel.isActive, v3Subscribe == nil {
            startLegacySubscription(context: context)
        }
    }

    public func channelActive(context: ChannelHandlerContext) {
        if v3Subscribe == nil {
            startLegacySubscription(context: context)
        }
        context.fireChannelActive()
    }

    private func startLegacySubscription(context: ChannelHandlerContext) {
        guard let subscribe else { return }
        let shouldStart: Bool = lock.withLock {
            if started || isInactive { return false }
            started = true
            return true
        }
        guard shouldStart else { return }
        let channel = context.channel
        let allocator = context.channel.allocator
        let storeCancellable: @Sendable (Cancellable) -> Void = { [weak self] c in
            guard let self else { c.cancel(); return }
            let shouldCancel: Bool = self.lock.withLock {
                if self.isInactive { return true }
                self.cancellable = c
                return false
            }
            if shouldCancel { c.cancel() }
        }

        Task { [storeCancellable] in
            let cancellable = await subscribe { snapshot in
                guard let body = snapshot.encoded else { channel.close(promise: nil); return }
                let buf = allocator.buffer(bytes: body)
                // Await admission instead of queuing every stale snapshot in
                // SSH. The shared feed retains only the newest pending one.
                do { try await channel.writeAndFlush(buf).get() }
                catch { channel.close(promise: nil) }
            }
            storeCancellable(cancellable)
        }
    }

    private func handleV3Hello(_ hello: V3ClientHello, context: ChannelHandlerContext) {
        guard let v3Subscribe else { return }
        let waiterToResume: CheckedContinuation<V3ClientHello?, Never>? = lock.withLock {
            guard !isInactive else { return nil }
            if !v3HelloStarted {
                v3HelloStarted = true
                let channel = context.channel
                let allocator = context.channel.allocator
                v3HelloTask = Task { [weak self] in
                    let handle = await v3Subscribe(hello) { publication in
                        guard let body = publication.encoded else { channel.close(promise: nil); return }
                        let buf = allocator.buffer(bytes: body)
                        do { try await channel.writeAndFlush(buf).get() }
                        catch { channel.close(promise: nil) }
                    }
                    guard let self else { handle.cancel(); return }
                    let shouldCancel: Bool = self.lock.withLock {
                        if self.isInactive { return true }
                        self.v3Handle = handle
                        return false
                    }
                    if shouldCancel {
                        handle.cancel()
                        return
                    }
                    while !Task.isCancelled {
                        // Collect topology changes in the pending slot between deliveries.
                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                        guard let nextHello = await self.nextPendingV3Hello() else { return }
                        guard !Task.isCancelled else { return }
                        await handle.updateHello(nextHello)
                    }
                }
                return nil
            }
            // Coalesce subsequent `.hello` updates into a single slot: keep newest
            // `directDeviceIDs` and sticky-OR `lastRevision == nil` (explicit resync).
            let mergedRevision: String?
            if let existing = v3PendingUpdate, existing.lastRevision == nil {
                mergedRevision = nil
            } else {
                mergedRevision = hello.lastRevision
            }
            let coalesced = V3ClientHello(lastRevision: mergedRevision, directDeviceIDs: hello.directDeviceIDs)
            if let waiter = v3UpdateWaiter {
                v3UpdateWaiter = nil
                v3PendingUpdate = nil
                return waiter
            }
            v3PendingUpdate = coalesced
            return nil
        }
        if let waiterToResume {
            waiterToResume.resume(returning: hello)
        }
    }

    private func nextPendingV3Hello() async -> V3ClientHello? {
        await withCheckedContinuation { continuation in
            let immediate: V3ClientHello?? = lock.withLock {
                if let pending = v3PendingUpdate {
                    v3PendingUpdate = nil
                    return .some(pending)
                }
                if isInactive {
                    return .some(nil)
                }
                v3UpdateWaiter = continuation
                return .none
            }
            if let result = immediate {
                continuation.resume(returning: result)
            }
        }
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard supportsKeepalive || v3Subscribe != nil else {
            // Legacy `panes-state` channels are strictly server-pushed; drop inbound frames.
            return
        }
        let buffer = unwrapInboundIn(data)
        let maxBytes = v3Subscribe != nil ? Self.maximumV3InboundBytes : 256
        guard buffer.readableBytes <= maxBytes,
              let message = try? JSONDecoder.shared.decode(PanesStateMessage.self, from: Data(buffer.readableBytesView)) else {
            return
        }
        switch message {
        case .ping:
            pendingPong = true
            flushPongIfWritable(context)
        case let .hello(lastRevision, directDeviceIDs) where v3Subscribe != nil:
            let capped = Array(directDeviceIDs.prefix(Self.maxDirectDeviceIDs))
            handleV3Hello(V3ClientHello(lastRevision: lastRevision, directDeviceIDs: capped), context: context)
        default:
            break
        }
    }

    public func channelWritabilityChanged(context: ChannelHandlerContext) {
        flushPongIfWritable(context)
        context.fireChannelWritabilityChanged()
    }

    private func flushPongIfWritable(_ context: ChannelHandlerContext) {
        guard pendingPong, context.channel.isWritable else { return }
        pendingPong = false
        let reply = context.channel.allocator.buffer(bytes: Self.encodedPong)
        context.writeAndFlush(wrapOutboundOut(reply), promise: nil)
    }

    public func errorCaught(context: ChannelHandlerContext, error: any Error) {
        context.close(promise: nil)
    }

    public func channelInactive(context: ChannelHandlerContext) {
        let (c, handle, waiter, task) = lock.withLock { () -> (Cancellable?, V3SubscriptionHandle?, CheckedContinuation<V3ClientHello?, Never>?, Task<Void, Never>?) in
            isInactive = true
            let c = cancellable
            cancellable = nil
            let h = v3Handle
            v3Handle = nil
            v3PendingUpdate = nil
            let w = v3UpdateWaiter
            v3UpdateWaiter = nil
            let t = v3HelloTask
            v3HelloTask = nil
            return (c, h, w, t)
        }
        waiter?.resume(returning: nil)
        task?.cancel()
        c?.cancel()
        handle?.cancel()
        context.fireChannelInactive()
    }
}
