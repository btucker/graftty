import Foundation
import GrafttyProtocol
@testable import GrafttyTunnel
import NIOCore
import NIOEmbedded
import Testing

@Suite("CompressedFrameCodec")
struct CompressedFrameCodecTests {
    @Test("""
    @spec REMOTE-36.18: When CompressedFrameCodec encodes and decodes frames on a channel, it shall reuse per-channel deflate and inflate z_stream instances across frames, operate directly on ByteBuffers, and fast-bypass deflate for payloads starting with pre-compressed binary magic headers.
    """)
    func reusesStreamsOperatesOnByteBuffersAndBypassesPrecompressedMagic() throws {
        let codec = CompressedFrameCodec(maxDecompressedBytes: 256 * 1024, minimumBytesToCompress: 256)
        let channel = EmbeddedChannel(handler: codec)
        defer { _ = try? channel.finish() }

        // Pre-compressed binary magic headers must bypass deflate immediately without even initializing zlib.
        let magics: [(name: String, header: [UInt8])] = [
            ("chrome-push-gcf", [0x89, 0x47, 0x43, 0x46]),
            ("chrome-resp-gct", [0x89, 0x47, 0x43, 0x54]),
            ("jpeg", [0xFF, 0xD8, 0xFF, 0xE0]),
            ("png", [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
            ("gzip", [0x1F, 0x8B, 0x08, 0x00]),
            ("zstd", [0x28, 0xB5, 0x2F, 0xFD]),
        ]
        for entry in magics {
            // Even highly repetitive bytes after the magic header must fast-bypass deflate.
            var payload = channel.allocator.buffer(capacity: 4096)
            payload.writeBytes(entry.header)
            payload.writeRepeatingByte(0x41, count: 4096 - entry.header.count)

            try channel.writeOutbound(payload)
            let wire = try #require(try channel.readOutbound(as: ByteBuffer.self), "missing outbound frame for \(entry.name)")
            #expect(wire.getInteger(at: wire.readerIndex, as: UInt8.self) == WireCompressedFrame.rawFlag, "expected raw flag for \(entry.name)")
            #expect(wire.readableBytes == 1 + payload.readableBytes)

            try channel.writeInbound(wire)
            let decoded = try #require(try channel.readInbound(as: ByteBuffer.self))
            #expect(decoded == payload, "round-trip mismatch for \(entry.name)")
        }

        #expect(codec.stats.precompressedBypassCount == magics.count)
        #expect(codec.stats.deflateInitCount == 0)
        #expect(codec.stats.inflateInitCount == 0)

        // Repeated compressible frames must reuse a single deflate and inflate z_stream via reset.
        let frameCount = 12
        for i in 0..<frameCount {
            let text = String(repeating: "{\"frame\":\(i),\"status\":\"running\",\"branch\":\"feat/perf\"}\n", count: 40)
            let original = channel.allocator.buffer(string: text)
            try channel.writeOutbound(original)
            let wire = try #require(try channel.readOutbound(as: ByteBuffer.self))
            #expect(wire.getInteger(at: wire.readerIndex, as: UInt8.self) == WireCompressedFrame.deflateFlag)
            #expect(wire.readableBytes * 4 < original.readableBytes)

            // Verify compatibility with stateless WireCompressedFrame.decode.
            let wireData = Data(wire.readableBytesView)
            #expect(try WireCompressedFrame.decode(wireData) == Data(original.readableBytesView))

            try channel.writeInbound(wire)
            let decoded = try #require(try channel.readInbound(as: ByteBuffer.self))
            #expect(decoded == original)
        }

        #expect(codec.stats.deflateInitCount == 1)
        #expect(codec.stats.deflateResetCount == frameCount - 1)
        #expect(codec.stats.inflateInitCount == 1)
        #expect(codec.stats.inflateResetCount == frameCount - 1)

        // Large (> 64 KiB scratch) compressible frame round-trips cleanly across multiple chunks.
        let largePayloadString = String(repeating: "0123456789abcdef-terminal-line-with-repeating-ansi\n", count: 2500)
        let largeOriginal = channel.allocator.buffer(string: largePayloadString)
        #expect(largeOriginal.readableBytes > 100 * 1024)
        try channel.writeOutbound(largeOriginal)
        let largeWire = try #require(try channel.readOutbound(as: ByteBuffer.self))
        #expect(largeWire.getInteger(at: largeWire.readerIndex, as: UInt8.self) == WireCompressedFrame.deflateFlag)
        try channel.writeInbound(largeWire)
        let largeDecoded = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(largeDecoded == largeOriginal)

        // Incompressible random payload > 64 KiB falls back to raw flag without expanding.
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        var randomBytes = [UInt8]()
        randomBytes.reserveCapacity(80 * 1024)
        for _ in 0..<(80 * 1024) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            randomBytes.append(UInt8(truncatingIfNeeded: state >> 56))
        }
        // Avoid accidental magic prefix.
        randomBytes[0] = 0x55
        randomBytes[1] = 0xAA
        let randomBuffer = channel.allocator.buffer(bytes: randomBytes)
        try channel.writeOutbound(randomBuffer)
        let randomWire = try #require(try channel.readOutbound(as: ByteBuffer.self))
        #expect(randomWire.getInteger(at: randomWire.readerIndex, as: UInt8.self) == WireCompressedFrame.rawFlag)
        #expect(randomWire.readableBytes == 1 + randomBuffer.readableBytes)
        try channel.writeInbound(randomWire)
        let randomDecoded = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(randomDecoded == randomBuffer)

        // Subsequent compressible frame after early-aborted deflate still reuses the reset stream cleanly.
        let postAbort = channel.allocator.buffer(string: String(repeating: "after-abort-payload-", count: 100))
        try channel.writeOutbound(postAbort)
        let postAbortWire = try #require(try channel.readOutbound(as: ByteBuffer.self))
        #expect(postAbortWire.getInteger(at: postAbortWire.readerIndex, as: UInt8.self) == WireCompressedFrame.deflateFlag)
        try channel.writeInbound(postAbortWire)
        let postAbortDecoded = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(postAbortDecoded == postAbort)
        #expect(codec.stats.deflateInitCount == 1)
    }

    @Test("CompressedFrameCodec enforces maxDecompressedBytes on exact boundary, over-limit bombs, and raw frames")
    func enforcesDecompressionLimitsAndRecoversStream() throws {
        let limit = 4096
        let codec = CompressedFrameCodec(maxDecompressedBytes: limit, minimumBytesToCompress: 64)
        let channel = EmbeddedChannel(handler: codec)
        defer { _ = try? channel.finish() }

        // Exact boundary succeeds.
        let exact = Data(repeating: 0x42, count: limit)
        let exactWire = WireCompressedFrame.encode(exact, minimumBytes: 64)
        #expect(exactWire.first == WireCompressedFrame.deflateFlag)
        try channel.writeInbound(channel.allocator.buffer(bytes: exactWire))
        let exactDecoded = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(Data(exactDecoded.readableBytesView) == exact)

        // 1 byte over limit fails with outputLimitExceeded.
        let overByOne = Data(repeating: 0x42, count: limit + 1)
        let overWire = WireCompressedFrame.encode(overByOne, minimumBytes: 64)
        #expect(throws: WireCompressionError.outputLimitExceeded) {
            try channel.writeInbound(channel.allocator.buffer(bytes: overWire))
        }

        // Raw frame exceeding limit also fails with outputLimitExceeded.
        var rawOver = channel.allocator.buffer(capacity: limit + 2)
        rawOver.writeInteger(WireCompressedFrame.rawFlag)
        rawOver.writeRepeatingByte(0x43, count: limit + 1)
        #expect(throws: WireCompressionError.outputLimitExceeded) {
            try channel.writeInbound(rawOver)
        }

        // Empty frame and unknown flag fail with invalidFrame.
        #expect(throws: WireCompressionError.invalidFrame) {
            try channel.writeInbound(channel.allocator.buffer(capacity: 0))
        }
        #expect(throws: WireCompressionError.invalidFrame) {
            try channel.writeInbound(channel.allocator.buffer(bytes: [0x7F, 0x01]))
        }

        // Trailing garbage after deflate stream fails cleanly.
        var trailing = exactWire
        trailing.append(0x00)
        #expect(throws: WireCompressionError.self) {
            try channel.writeInbound(channel.allocator.buffer(bytes: trailing))
        }

        // Valid compressed frame after errors still succeeds via inflateReset without re-init.
        try channel.writeInbound(channel.allocator.buffer(bytes: exactWire))
        let recovered = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(Data(recovered.readableBytesView) == exact)
        #expect(codec.stats.inflateInitCount == 1)
    }

    @Test("CompressedFrameCodec handles multi-chunk 64 KiB boundary, corrupt/truncated recovery, empty deflate, and non-zero readerIndex")
    func multiChunkBoundaryCorruptRecoveryAndSlicedBuffers() throws {
        let scratchLimit = WireFrameCodecEngine.defaultScratchBytes
        let codec = CompressedFrameCodec(maxDecompressedBytes: scratchLimit, minimumBytesToCompress: 64)
        let channel = EmbeddedChannel(handler: codec)
        defer { _ = try? channel.finish() }

        // Multi-iteration exact boundary (64 KiB fills scratch on pass 1, ends on pass 2).
        let exact64K = Data(repeating: 0x5A, count: scratchLimit)
        let exact64KWire = WireCompressedFrame.encode(exact64K, minimumBytes: 64)
        try channel.writeInbound(channel.allocator.buffer(bytes: exact64KWire))
        let decoded64K = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(Data(decoded64K.readableBytesView) == exact64K)

        // 64 KiB + 1 byte must fail with outputLimitExceeded.
        let over64K = Data(repeating: 0x5A, count: scratchLimit + 1)
        let over64KWire = WireCompressedFrame.encode(over64K, minimumBytes: 64)
        #expect(throws: WireCompressionError.outputLimitExceeded) {
            try channel.writeInbound(channel.allocator.buffer(bytes: over64KWire))
        }

        // Empty deflate body fails cleanly, while valid 0-byte raw-deflate ([0x01, 0x03, 0x00]) decodes empty.
        #expect(throws: WireCompressionError.self) {
            try channel.writeInbound(channel.allocator.buffer(bytes: [WireCompressedFrame.deflateFlag]))
        }
        try channel.writeInbound(channel.allocator.buffer(bytes: [WireCompressedFrame.deflateFlag, 0x03, 0x00]))
        let emptyDecoded = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(emptyDecoded.readableBytes == 0)

        // Truncated and corrupt deflate payloads fail cleanly, then inflateReset recovers on next valid frame.
        #expect(throws: WireCompressionError.self) {
            try channel.writeInbound(channel.allocator.buffer(bytes: Array(exact64KWire.prefix(4))))
        }
        #expect(throws: WireCompressionError.self) {
            try channel.writeInbound(channel.allocator.buffer(bytes: [WireCompressedFrame.deflateFlag, 0xFF, 0xFF, 0xFF]))
        }

        // Non-zero readerIndex ByteBuffer works cleanly on both write and channelRead.
        var prefixed = channel.allocator.buffer(capacity: 1024)
        prefixed.writeString("SKIP-ME:")
        prefixed.moveReaderIndex(forwardBy: 8)
        let expectedText = String(repeating: "sliced-buffer-payload-", count: 30)
        prefixed.writeString(expectedText)
        try channel.writeOutbound(prefixed)
        let outboundWire = try #require(try channel.readOutbound(as: ByteBuffer.self))

        var inboundWithPrefix = channel.allocator.buffer(capacity: outboundWire.readableBytes + 4)
        inboundWithPrefix.writeInteger(UInt32(0xDEAD_BEEF))
        inboundWithPrefix.moveReaderIndex(forwardBy: 4)
        inboundWithPrefix.writeImmutableBuffer(outboundWire)
        try channel.writeInbound(inboundWithPrefix)
        let decodedSliced = try #require(try channel.readInbound(as: ByteBuffer.self))
        #expect(decodedSliced.getString(at: decodedSliced.readerIndex, length: decodedSliced.readableBytes) == expectedText)
        #expect(codec.stats.inflateInitCount == 1)
    }
}
