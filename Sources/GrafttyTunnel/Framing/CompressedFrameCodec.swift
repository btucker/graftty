import Foundation
import GrafttyProtocol
import NIOCore

/// NIO duplex handler sitting directly above `LengthPrefixedFraming` on
/// negotiated compressed SSH subsystems. Encodes outbound frames with
/// `WireCompressedFrame` (`[flag][payload]`) and inflates inbound frames
/// while enforcing a strict decompression size cap.
public final class CompressedFrameCodec: ChannelDuplexHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias InboundOut = ByteBuffer
    public typealias OutboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer

    private let maxDecompressedBytes: Int
    private let minimumBytesToCompress: Int

    public init(
        maxDecompressedBytes: Int = WireCompression.defaultMaximumOutputBytes,
        minimumBytesToCompress: Int = WireCompressedFrame.defaultMinimumBytes
    ) {
        self.maxDecompressedBytes = maxDecompressedBytes
        self.minimumBytesToCompress = minimumBytesToCompress
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        let wire = Data(buffer.readableBytesView)
        do {
            let decoded = try WireCompressedFrame.decode(wire, maxOutputBytes: maxDecompressedBytes)
            let out = context.channel.allocator.buffer(bytes: decoded)
            context.fireChannelRead(wrapInboundOut(out))
        } catch {
            context.fireErrorCaught(error)
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        let raw = Data(buffer.readableBytesView)
        let encoded = WireCompressedFrame.encode(raw, minimumBytes: minimumBytesToCompress)
        let out = context.channel.allocator.buffer(bytes: encoded)
        context.write(wrapOutboundOut(out), promise: promise)
    }
}
