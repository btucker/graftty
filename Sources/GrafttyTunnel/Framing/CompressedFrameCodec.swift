import GrafttyProtocol
import NIOCore

/// NIO duplex handler sitting directly above `LengthPrefixedFraming` on
/// negotiated compressed SSH subsystems. Encodes outbound frames with
/// `WireCompressedFrame` (`[flag][payload]`) and inflates inbound frames
/// directly between `ByteBuffer`s using a per-channel reusable zlib engine
/// (`deflateReset`/`inflateReset`) while enforcing a strict decompression size
/// cap and fast-bypassing deflate for pre-compressed binary magic headers.
public final class CompressedFrameCodec: ChannelDuplexHandler, @unchecked Sendable {
    public typealias InboundIn = ByteBuffer
    public typealias InboundOut = ByteBuffer
    public typealias OutboundIn = ByteBuffer
    public typealias OutboundOut = ByteBuffer

    private let maxDecompressedBytes: Int
    private let minimumBytesToCompress: Int
    private let engine: WireFrameCodecEngine

    var stats: WireFrameCodecEngine.Stats { engine.stats }

    public init(
        maxDecompressedBytes: Int = WireCompression.defaultMaximumOutputBytes,
        minimumBytesToCompress: Int = WireCompressedFrame.defaultMinimumBytes
    ) {
        self.maxDecompressedBytes = maxDecompressedBytes
        self.minimumBytesToCompress = minimumBytesToCompress
        self.engine = WireFrameCodecEngine()
    }

    public func handlerRemoved(context: ChannelHandlerContext) {
        engine.close()
    }

    public func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        guard let flag = buffer.readInteger(as: UInt8.self) else {
            context.fireErrorCaught(WireCompressionError.invalidFrame)
            return
        }
        switch flag {
        case WireCompressedFrame.rawFlag:
            guard buffer.readableBytes <= maxDecompressedBytes else {
                context.fireErrorCaught(WireCompressionError.outputLimitExceeded)
                return
            }
            context.fireChannelRead(wrapInboundOut(buffer))
        case WireCompressedFrame.deflateFlag:
            let readable = buffer.readableBytes
            let doubled = readable > Int.max / 2 ? Int.max : readable * 2
            let initialCapacity = min(
                max(0, maxDecompressedBytes),
                min(WireFrameCodecEngine.defaultScratchBytes, max(doubled, 4096))
            )
            var out: ByteBuffer?
            do {
                try buffer.withUnsafeReadableBytes { rawBytes in
                    try engine.inflateFrame(rawBytes, maxOutputBytes: maxDecompressedBytes) { chunk in
                        if out == nil {
                            out = context.channel.allocator.buffer(capacity: max(initialCapacity, chunk.count))
                        }
                        out?.writeBytes(chunk)
                    }
                }
                context.fireChannelRead(wrapInboundOut(out ?? context.channel.allocator.buffer(capacity: 0)))
            } catch {
                context.fireErrorCaught(error)
            }
        default:
            context.fireErrorCaught(WireCompressionError.invalidFrame)
        }
    }

    public func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        let payloadLength = buffer.readableBytes
        var deflatedOut: ByteBuffer?
        let didDeflate = buffer.withUnsafeReadableBytes { rawBytes in
            engine.tryDeflateFrame(rawBytes, minimumBytes: minimumBytesToCompress) { chunk in
                if deflatedOut == nil {
                    let initialPayloadCapacity = chunk.count >= WireFrameCodecEngine.defaultScratchBytes
                        ? min(payloadLength, chunk.count * 2)
                        : chunk.count
                    var buf = context.channel.allocator.buffer(capacity: 1 + initialPayloadCapacity)
                    buf.writeInteger(WireCompressedFrame.deflateFlag)
                    deflatedOut = buf
                }
                deflatedOut?.writeBytes(chunk)
            }
        }
        if didDeflate, let out = deflatedOut {
            context.write(wrapOutboundOut(out), promise: promise)
        } else {
            var out = context.channel.allocator.buffer(capacity: 1 + payloadLength)
            out.writeInteger(WireCompressedFrame.rawFlag)
            out.writeImmutableBuffer(buffer)
            context.write(wrapOutboundOut(out), promise: promise)
        }
    }
}
