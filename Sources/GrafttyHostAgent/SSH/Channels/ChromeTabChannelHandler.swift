import Foundation
import GrafttyProtocol
import NIOCore

/// One bounded RPC at a time, with identity supplied by SSH authentication.
/// When `serverPush` is enabled (`chrome-tabs-v3@graftty.dev`), also pushes
/// binary JPEG frames immediately on CDP `screencastFrame` arrival with
/// latest-frame-wins backpressure coalescing.
public final class ChromeTabChannelHandler: ChannelInboundHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer
    public typealias Mutator = @Sendable (ChromeTabRequest, RemoteDeviceID, UUID) async -> ChromeTabResponse
    public typealias OnDisconnect = @Sendable (UUID) async -> Void
    public typealias FrameSink = @Sendable (ChromeTabFrame) async -> Void
    public typealias RegisterFrameSink = @Sendable (UUID, FrameSink?) async -> Void
    private let deviceID: RemoteDeviceID
    private let viewerID = UUID()
    private let mutator: Mutator
    private let onDisconnect: OnDisconnect
    private let registerFrameSink: RegisterFrameSink?
    private let binaryResponses: Bool
    private let serverPush: Bool
    // These properties are confined to the channel event loop.
    private var task: Task<Void, Never>?
    private var registrationTask: Task<Void, Never>?
    private var inactive = false
    private var pushInFlight = false
    private var pendingPushFrame: ChromeTabFrame?

    public init(
        deviceID: RemoteDeviceID,
        mutator: @escaping Mutator,
        onDisconnect: @escaping OnDisconnect,
        binaryResponses: Bool = false,
        serverPush: Bool = false,
        registerFrameSink: RegisterFrameSink? = nil
    ) {
        self.deviceID = deviceID
        self.mutator = mutator
        self.onDisconnect = onDisconnect
        self.binaryResponses = binaryResponses
        self.serverPush = serverPush
        self.registerFrameSink = registerFrameSink
    }

    public func handlerAdded(context: ChannelHandlerContext) {
        guard serverPush, let registerFrameSink else { return }
        let channel = context.channel
        let viewerID = self.viewerID
        registrationTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await registerFrameSink(viewerID) { [weak self] frame in
                channel.eventLoop.execute { [weak self] in
                    self?.enqueuePushFrame(frame, on: channel)
                }
            }
        }
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = Data(unwrapInboundIn(data).readableBytesView)
        guard task == nil, (serverPush || context.channel.isWritable), bytes.count <= ChromeTabRequest.maximumRequestBytes,
              let request = try? JSONDecoder.shared.decode(ChromeTabRequest.self, from: bytes) else {
            context.close(promise: nil); return
        }
        let channel = context.channel
        task = Task { [mutator, deviceID, viewerID, binaryResponses, serverPush] in
            let response = await mutator(request, deviceID, viewerID)
            let encoded = binaryResponses ? (try? response.encodedBinary()) : (try? response.encoded())
            guard !Task.isCancelled, let body = encoded, body.count <= ChromeTabRequest.maximumResponseBytes else {
                channel.close(promise: nil); return
            }
            channel.eventLoop.execute { [self] in
                guard !inactive, (serverPush || channel.isWritable) else { channel.close(promise: nil); return }
                channel.writeAndFlush(channel.allocator.buffer(bytes: body)).whenComplete { [self] result in
                    task = nil
                    if case .failure = result { channel.close(promise: nil) }
                }
            }
        }
    }

    public func channelWritabilityChanged(context: ChannelHandlerContext) {
        if serverPush, !inactive, context.channel.isWritable, !pushInFlight, let next = pendingPushFrame {
            pendingPushFrame = nil
            sendPushFrame(next, on: context.channel)
        }
        context.fireChannelWritabilityChanged()
    }

    private func enqueuePushFrame(_ frame: ChromeTabFrame, on channel: Channel) {
        guard !inactive, channel.isActive else { return }
        if pushInFlight || !channel.isWritable {
            // Latest-frame-wins coalescing: drop intermediate frames if the
            // network or outbound buffer is slower than CDP instead of queuing JPEGs.
            pendingPushFrame = frame
            return
        }
        sendPushFrame(frame, on: channel)
    }

    private func sendPushFrame(_ frame: ChromeTabFrame, on channel: Channel) {
        guard !inactive, channel.isActive else { return }
        guard let body = try? ChromeTabWireMessage.encodePushedFrame(frame),
              body.count <= ChromeTabRequest.maximumResponseBytes else {
            return
        }
        pushInFlight = true
        channel.writeAndFlush(channel.allocator.buffer(bytes: body)).whenComplete { [self] result in
            pushInFlight = false
            if case .failure = result {
                pendingPushFrame = nil
                channel.close(promise: nil)
                return
            }
            if !inactive, channel.isWritable, let next = pendingPushFrame {
                pendingPushFrame = nil
                sendPushFrame(next, on: channel)
            }
        }
    }

    public func errorCaught(context: ChannelHandlerContext, error: Error) { context.close(promise: nil) }

    public func channelInactive(context: ChannelHandlerContext) {
        inactive = true
        task?.cancel()
        task = nil
        let pendingRegistration = registrationTask
        registrationTask = nil
        pendingRegistration?.cancel()
        pendingPushFrame = nil
        let registerFrameSink = self.registerFrameSink
        Task { [onDisconnect, viewerID] in
            // Serialize teardown behind any in-flight registration so a closed
            // channel can never re-insert itself into the broker's sink table.
            await pendingRegistration?.value
            await registerFrameSink?(viewerID, nil)
            await onDisconnect(viewerID)
        }
        context.fireChannelInactive()
    }
}
