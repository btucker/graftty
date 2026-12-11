import CGrafttyZlib
import Foundation

public enum WireCompressionError: Error, Equatable, Sendable {
    case initializationFailed(Int32)
    case compressionFailed(Int32)
    case decompressionFailed(Int32)
    case outputLimitExceeded
    case invalidFrame
}

/// Cross-platform (macOS, iOS, watchOS, Linux) raw-deflate, gzip, and
/// streaming-deflate wire compression backed by zlib with strict output caps.
public enum WireCompression {
    /// Default fast compression level: near-identical ratio to level 6 at ~2-3x the speed.
    public static let defaultLevel: Int32 = 4
    /// Default hard decompression cap (64 MiB) when a subsystem has no tighter bound.
    public static let defaultMaximumOutputBytes = 64 * 1024 * 1024

    /// Raw deflate (RFC 1951, `windowBits = -15`).
    public static func deflate(_ input: Data, level: Int32 = defaultLevel) throws -> Data {
        try compress(input, windowBits: -MAX_WBITS, level: level)
    }

    /// Raw inflate (RFC 1951, `windowBits = -15`) with a strict upper bound on output bytes.
    public static func inflate(_ input: Data, maxOutputBytes: Int = defaultMaximumOutputBytes) throws -> Data {
        try decompress(input, windowBits: -MAX_WBITS, maxOutputBytes: maxOutputBytes)
    }

    /// Gzip (RFC 1952, `windowBits = MAX_WBITS + 16`) for HTTP responses.
    public static func gzip(_ input: Data, level: Int32 = defaultLevel) throws -> Data {
        try compress(input, windowBits: MAX_WBITS + 16, level: level)
    }

    /// Gunzip (RFC 1952, `windowBits = MAX_WBITS + 16`) with a strict upper bound on output bytes.
    public static func gunzip(_ input: Data, maxOutputBytes: Int = defaultMaximumOutputBytes) throws -> Data {
        try decompress(input, windowBits: MAX_WBITS + 16, maxOutputBytes: maxOutputBytes)
    }

    private static func compress(_ input: Data, windowBits: Int32, level: Int32) throws -> Data {
        var stream = z_stream()
        let initStatus = graftty_deflate_init2(&stream, level, Z_DEFLATED, windowBits, 8, Z_DEFAULT_STRATEGY)
        guard initStatus == Z_OK else { throw WireCompressionError.initializationFailed(initStatus) }
        defer { deflateEnd(&stream) }

        let chunkSize = max(1024, min(65_536, input.count + 64))
        var output = Data()
        output.reserveCapacity(min(input.count, chunkSize))
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        return try input.withUnsafeBytes { rawInput in
            var inputOffset = 0
            let totalInput = rawInput.count
            let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress

            while true {
                if stream.avail_in == 0, inputOffset < totalInput {
                    let remaining = totalInput - inputOffset
                    let chunk = min(remaining, Int(uInt.max))
                    stream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                    stream.avail_in = uInt(chunk)
                    inputOffset += chunk
                }
                let flush = inputOffset >= totalInput ? Z_FINISH : Z_NO_FLUSH
                let status: Int32 = scratch.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(buf.count)
                    let code = CGrafttyZlib.deflate(&stream, flush)
                    let produced = buf.count - Int(stream.avail_out)
                    if produced > 0, let base = buf.baseAddress {
                        output.append(base, count: produced)
                    }
                    return code
                }
                if status == Z_STREAM_END { return output }
                if status != Z_OK && status != Z_BUF_ERROR {
                    throw WireCompressionError.compressionFailed(status)
                }
                if status == Z_BUF_ERROR && stream.avail_out > 0 && flush == Z_FINISH {
                    throw WireCompressionError.compressionFailed(status)
                }
            }
        }
    }

    private static func decompress(_ input: Data, windowBits: Int32, maxOutputBytes: Int) throws -> Data {
        guard maxOutputBytes >= 0 else { throw WireCompressionError.outputLimitExceeded }
        guard !input.isEmpty else {
            throw WireCompressionError.decompressionFailed(Z_DATA_ERROR)
        }
        var stream = z_stream()
        let initStatus = graftty_inflate_init2(&stream, windowBits)
        guard initStatus == Z_OK else { throw WireCompressionError.initializationFailed(initStatus) }
        defer { inflateEnd(&stream) }

        let chunkSize = max(1024, min(65_536, max(input.count * 2, 4096)))
        var output = Data()
        output.reserveCapacity(min(maxOutputBytes, chunkSize))
        var scratch = [UInt8](repeating: 0, count: chunkSize)

        return try input.withUnsafeBytes { rawInput in
            var inputOffset = 0
            let totalInput = rawInput.count
            let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress

            while true {
                if stream.avail_in == 0, inputOffset < totalInput {
                    let remaining = totalInput - inputOffset
                    let chunk = min(remaining, Int(uInt.max))
                    stream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                    stream.avail_in = uInt(chunk)
                    inputOffset += chunk
                }
                let status: Int32 = try scratch.withUnsafeMutableBufferPointer { buf in
                    stream.next_out = buf.baseAddress
                    stream.avail_out = uInt(buf.count)
                    let code = CGrafttyZlib.inflate(&stream, Z_NO_FLUSH)
                    let produced = buf.count - Int(stream.avail_out)
                    if produced > 0 {
                        if produced > maxOutputBytes - output.count {
                            throw WireCompressionError.outputLimitExceeded
                        }
                        if let base = buf.baseAddress {
                            output.append(base, count: produced)
                        }
                    }
                    return code
                }
                if status == Z_STREAM_END {
                    guard inputOffset == totalInput && stream.avail_in == 0 else {
                        throw WireCompressionError.decompressionFailed(Z_DATA_ERROR)
                    }
                    return output
                }
                if status != Z_OK {
                    throw WireCompressionError.decompressionFailed(status)
                }
            }
        }
    }
}

/// Framed compression envelope for length-prefixed Graftty SSH subsystems:
/// `[1B flags][payload]` where `0x00` = raw and `0x01` = raw-deflate (RFC 1951).
/// Never expands incompressible payloads: frames smaller than `minimumBytes` or
/// whose deflated form is not strictly smaller are sent with flag `0x00`.
public enum WireCompressedFrame {
    public static let rawFlag: UInt8 = 0x00
    public static let deflateFlag: UInt8 = 0x01
    public static let defaultMinimumBytes = 256

    /// Returns `true` when `bytes` begins with a known already-compressed
    /// container or binary media magic header (`\x89GCF` Chrome pushed JPEG,
    /// `\x89GCT` Chrome binary response, JPEG `\xFF\xD8\xFF`, PNG `\x89PNG`,
    /// gzip `\x1F\x8B`, or zstd `\x28\xB5\x2F\xFD`).
    public static func isPrecompressedPayload(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let count = bytes.count
        guard count >= 2 else { return false }
        let b0 = bytes[0]
        let b1 = bytes[1]
        if b0 == 0x1F && b1 == 0x8B { return true } // gzip
        guard count >= 3 else { return false }
        let b2 = bytes[2]
        if b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF { return true } // JPEG
        guard count >= 4 else { return false }
        let b3 = bytes[3]
        if b0 == 0x89 {
            if b1 == 0x47 && b2 == 0x43 && (b3 == 0x46 || b3 == 0x54) { return true } // \x89GCF / \x89GCT
            if b1 == 0x50 && b2 == 0x4E && b3 == 0x47 { return true } // \x89PNG
        }
        if b0 == 0x28 && b1 == 0xB5 && b2 == 0x2F && b3 == 0xFD { return true } // zstd
        return false
    }

    public static func isPrecompressedPayload(_ data: Data) -> Bool {
        data.withUnsafeBytes { isPrecompressedPayload($0) }
    }

    public static func encode(_ payload: Data, minimumBytes: Int = defaultMinimumBytes, level: Int32 = WireCompression.defaultLevel) -> Data {
        if payload.count >= minimumBytes,
           !isPrecompressedPayload(payload),
           let compressed = try? WireCompression.deflate(payload, level: level),
           compressed.count < payload.count {
            var framed = Data(capacity: 1 + compressed.count)
            framed.append(deflateFlag)
            framed.append(compressed)
            return framed
        }
        var framed = Data(capacity: 1 + payload.count)
        framed.append(rawFlag)
        framed.append(payload)
        return framed
    }

    public static func decode(_ wire: Data, maxOutputBytes: Int = WireCompression.defaultMaximumOutputBytes) throws -> Data {
        guard let flag = wire.first else { throw WireCompressionError.invalidFrame }
        let body = wire.dropFirst()
        switch flag {
        case rawFlag:
            guard body.count <= maxOutputBytes else { throw WireCompressionError.outputLimitExceeded }
            return Data(body)
        case deflateFlag:
            return try WireCompression.inflate(Data(body), maxOutputBytes: maxOutputBytes)
        default:
            throw WireCompressionError.invalidFrame
        }
    }
}

/// Reusable single-threaded per-channel raw-deflate / raw-inflate frame codec
/// backed by persistent `z_stream` instances (`deflateReset` / `inflateReset`)
/// and a shared scratch buffer. Intended for ownership by a single NIO
/// `ChannelHandler` on its `EventLoop` (no locks required).
public final class WireFrameCodecEngine {
    public struct Stats: Equatable, Sendable {
        public var deflateInitCount: Int = 0
        public var deflateResetCount: Int = 0
        public var inflateInitCount: Int = 0
        public var inflateResetCount: Int = 0
        public var precompressedBypassCount: Int = 0

        public init() {}
    }

    public static let defaultScratchBytes = 64 * 1024

    private let level: Int32
    private let scratchBytes: Int
    private var deflateStream = z_stream()
    private var deflateInitialized = false
    private var inflateStream = z_stream()
    private var inflateInitialized = false
    private var scratch: [UInt8] = []
    public private(set) var stats = Stats()

    public init(level: Int32 = WireCompression.defaultLevel, scratchBytes: Int = defaultScratchBytes) {
        self.level = level
        self.scratchBytes = min(Int(uInt.max), max(4096, scratchBytes))
    }

    deinit {
        close()
    }

    /// Releases underlying zlib streams and scratch storage immediately (e.g. on channel close).
    public func close() {
        if deflateInitialized {
            deflateEnd(&deflateStream)
            deflateInitialized = false
        }
        if inflateInitialized {
            inflateEnd(&inflateStream)
            inflateInitialized = false
        }
        scratch.removeAll(keepingCapacity: false)
    }

    /// Attempts to raw-deflate `input` into chunks passed to `appendChunk`.
    /// Returns `true` only when the deflated payload is strictly smaller than
    /// `input.count`. Returns `false` immediately for small payloads or
    /// pre-compressed binary magic headers, and aborts early if deflated output
    /// reaches `input.count`.
    public func tryDeflateFrame(
        _ input: UnsafeRawBufferPointer,
        minimumBytes: Int = WireCompressedFrame.defaultMinimumBytes,
        appendChunk: (UnsafeRawBufferPointer) -> Void
    ) -> Bool {
        guard input.count >= minimumBytes, input.count > 0 else { return false }
        if WireCompressedFrame.isPrecompressedPayload(input) {
            stats.precompressedBypassCount += 1
            return false
        }
        guard prepareDeflate() else { return false }
        ensureScratch()

        defer {
            deflateStream.next_in = nil
            deflateStream.avail_in = 0
            deflateStream.next_out = nil
            deflateStream.avail_out = 0
        }

        let maxCompressedBytes = input.count - 1
        var totalProduced = 0
        var inputOffset = 0
        let totalInput = input.count
        let basePtr = input.bindMemory(to: Bytef.self).baseAddress

        while true {
            if deflateStream.avail_in == 0, inputOffset < totalInput {
                let chunk = min(totalInput - inputOffset, Int(uInt.max))
                deflateStream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                deflateStream.avail_in = uInt(chunk)
                inputOffset += chunk
            }
            let flush = inputOffset >= totalInput ? Z_FINISH : Z_NO_FLUSH
            let remainingBudget = maxCompressedBytes - totalProduced
            let outCapacity = min(scratch.count, remainingBudget + 1)

            var exceededBudget = false
            var produced = 0
            let status: Int32 = scratch.withUnsafeMutableBufferPointer { buf in
                deflateStream.next_out = buf.baseAddress
                deflateStream.avail_out = uInt(outCapacity)
                let code = CGrafttyZlib.deflate(&deflateStream, flush)
                produced = outCapacity - Int(deflateStream.avail_out)
                if produced > remainingBudget {
                    exceededBudget = true
                } else if produced > 0, let base = buf.baseAddress {
                    appendChunk(UnsafeRawBufferPointer(start: base, count: produced))
                    totalProduced += produced
                }
                return code
            }
            if exceededBudget { return false }
            if status == Z_STREAM_END { return true }
            if status != Z_OK && status != Z_BUF_ERROR { return false }
            if status == Z_BUF_ERROR && deflateStream.avail_out > 0 { return false }
            if status == Z_OK && produced == 0 && deflateStream.avail_in == 0 && inputOffset >= totalInput {
                return false
            }
        }
    }

    /// Raw-inflates `input` into chunks passed to `appendChunk`, enforcing a
    /// strict upper bound of `maxOutputBytes` and rejecting trailing bytes.
    public func inflateFrame(
        _ input: UnsafeRawBufferPointer,
        maxOutputBytes: Int = WireCompression.defaultMaximumOutputBytes,
        appendChunk: (UnsafeRawBufferPointer) -> Void
    ) throws {
        guard maxOutputBytes >= 0 else { throw WireCompressionError.outputLimitExceeded }
        guard !input.isEmpty else {
            throw WireCompressionError.decompressionFailed(Z_DATA_ERROR)
        }
        try prepareInflate()
        ensureScratch()

        defer {
            inflateStream.next_in = nil
            inflateStream.avail_in = 0
            inflateStream.next_out = nil
            inflateStream.avail_out = 0
        }

        var totalWritten = 0
        var inputOffset = 0
        let totalInput = input.count
        let basePtr = input.bindMemory(to: Bytef.self).baseAddress

        while true {
            if inflateStream.avail_in == 0, inputOffset < totalInput {
                let chunk = min(totalInput - inputOffset, Int(uInt.max))
                inflateStream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                inflateStream.avail_in = uInt(chunk)
                inputOffset += chunk
            }
            let remainingAllowance = maxOutputBytes - totalWritten
            let outCapacity = remainingAllowance == Int.max ? scratch.count : min(scratch.count, remainingAllowance + 1)

            let status: Int32 = try scratch.withUnsafeMutableBufferPointer { buf in
                inflateStream.next_out = buf.baseAddress
                inflateStream.avail_out = uInt(outCapacity)
                let code = CGrafttyZlib.inflate(&inflateStream, Z_NO_FLUSH)
                let produced = outCapacity - Int(inflateStream.avail_out)
                if produced > remainingAllowance {
                    throw WireCompressionError.outputLimitExceeded
                }
                if produced > 0, let base = buf.baseAddress {
                    appendChunk(UnsafeRawBufferPointer(start: base, count: produced))
                    totalWritten += produced
                }
                return code
            }
            if status == Z_STREAM_END {
                guard inputOffset == totalInput && inflateStream.avail_in == 0 else {
                    throw WireCompressionError.decompressionFailed(Z_DATA_ERROR)
                }
                return
            }
            if status != Z_OK {
                throw WireCompressionError.decompressionFailed(status)
            }
        }
    }

    private func ensureScratch() {
        if scratch.count < scratchBytes {
            scratch = [UInt8](repeating: 0, count: scratchBytes)
        }
    }

    private func prepareDeflate() -> Bool {
        if deflateInitialized {
            if deflateReset(&deflateStream) == Z_OK {
                stats.deflateResetCount += 1
                return true
            }
            deflateEnd(&deflateStream)
            deflateInitialized = false
        }
        deflateStream = z_stream()
        let status = graftty_deflate_init2(&deflateStream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY)
        guard status == Z_OK else { return false }
        deflateInitialized = true
        stats.deflateInitCount += 1
        return true
    }

    private func prepareInflate() throws {
        if inflateInitialized {
            if inflateReset(&inflateStream) == Z_OK {
                stats.inflateResetCount += 1
                return
            }
            inflateEnd(&inflateStream)
            inflateInitialized = false
        }
        inflateStream = z_stream()
        let status = graftty_inflate_init2(&inflateStream, -MAX_WBITS)
        guard status == Z_OK else { throw WireCompressionError.initializationFailed(status) }
        inflateInitialized = true
        stats.inflateInitCount += 1
    }
}

/// Persistent raw-deflate streaming encoder (`Z_SYNC_FLUSH`) for live terminal
/// `.channel` byte streams, keeping a 32 KiB sliding dictionary across writes.
public final class WireDeflateStream: @unchecked Sendable {
    private let lock = NSLock()
    private var stream = z_stream()
    private var scratch = [UInt8](repeating: 0, count: 16 * 1024)
    private var isOpen = false

    public init(level: Int32 = WireCompression.defaultLevel) throws {
        let status = graftty_deflate_init2(&stream, level, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY)
        guard status == Z_OK else { throw WireCompressionError.initializationFailed(status) }
        isOpen = true
    }

    deinit {
        if isOpen { deflateEnd(&stream) }
    }

    private func poisonLocked() {
        if isOpen {
            deflateEnd(&stream)
            isOpen = false
        }
    }

    public func compress(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        return try lock.withLock {
            guard isOpen else { throw WireCompressionError.compressionFailed(Z_STREAM_ERROR) }
            var output = Data()
            output.reserveCapacity(min(input.count + 16, scratch.count))

            return try input.withUnsafeBytes { rawInput in
                defer {
                    stream.next_in = nil
                    stream.avail_in = 0
                    stream.next_out = nil
                    stream.avail_out = 0
                }
                var inputOffset = 0
                let totalInput = rawInput.count
                let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress

                while true {
                    if stream.avail_in == 0, inputOffset < totalInput {
                        let chunk = min(totalInput - inputOffset, Int(uInt.max))
                        stream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                        stream.avail_in = uInt(chunk)
                        inputOffset += chunk
                    }
                    let flush = inputOffset >= totalInput ? Z_SYNC_FLUSH : Z_NO_FLUSH
                    let status: Int32 = scratch.withUnsafeMutableBufferPointer { buf in
                        stream.next_out = buf.baseAddress
                        stream.avail_out = uInt(buf.count)
                        let code = CGrafttyZlib.deflate(&stream, flush)
                        let produced = buf.count - Int(stream.avail_out)
                        if produced > 0, let base = buf.baseAddress {
                            output.append(base, count: produced)
                        }
                        return code
                    }
                    if status != Z_OK && status != Z_BUF_ERROR {
                        poisonLocked()
                        throw WireCompressionError.compressionFailed(status)
                    }
                    if inputOffset >= totalInput && stream.avail_in == 0 && stream.avail_out > 0 {
                        return output
                    }
                }
            }
        }
    }
}

/// Persistent raw-inflate streaming decoder matching `WireDeflateStream`.
public final class WireInflateStream: @unchecked Sendable {
    private let lock = NSLock()
    private var stream = z_stream()
    private var scratch = [UInt8](repeating: 0, count: 16 * 1024)
    private var isOpen = false

    public init() throws {
        let status = graftty_inflate_init2(&stream, -MAX_WBITS)
        guard status == Z_OK else { throw WireCompressionError.initializationFailed(status) }
        isOpen = true
    }

    deinit {
        if isOpen { inflateEnd(&stream) }
    }

    private func poisonLocked() {
        if isOpen {
            inflateEnd(&stream)
            isOpen = false
        }
    }

    public func decompress(_ input: Data, maxOutputBytes: Int = 8 * 1024 * 1024) throws -> Data {
        guard !input.isEmpty else { return Data() }
        guard maxOutputBytes >= 0 else { throw WireCompressionError.outputLimitExceeded }
        return try lock.withLock {
            guard isOpen else { throw WireCompressionError.decompressionFailed(Z_STREAM_ERROR) }
            var output = Data()
            output.reserveCapacity(min(maxOutputBytes, scratch.count))

            return try input.withUnsafeBytes { rawInput in
                defer {
                    stream.next_in = nil
                    stream.avail_in = 0
                    stream.next_out = nil
                    stream.avail_out = 0
                }
                var inputOffset = 0
                let totalInput = rawInput.count
                let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress

                while true {
                    if stream.avail_in == 0, inputOffset < totalInput {
                        let chunk = min(totalInput - inputOffset, Int(uInt.max))
                        stream.next_in = UnsafeMutablePointer(mutating: basePtr?.advanced(by: inputOffset))
                        stream.avail_in = uInt(chunk)
                        inputOffset += chunk
                    }
                    let status: Int32
                    do {
                        status = try scratch.withUnsafeMutableBufferPointer { buf in
                            stream.next_out = buf.baseAddress
                            stream.avail_out = uInt(buf.count)
                            let code = CGrafttyZlib.inflate(&stream, Z_SYNC_FLUSH)
                            let produced = buf.count - Int(stream.avail_out)
                            if produced > 0 {
                                if produced > maxOutputBytes - output.count {
                                    throw WireCompressionError.outputLimitExceeded
                                }
                                if let base = buf.baseAddress {
                                    output.append(base, count: produced)
                                }
                            }
                            return code
                        }
                    } catch {
                        poisonLocked()
                        throw error
                    }
                    if status == Z_STREAM_END {
                        poisonLocked()
                        return output
                    }
                    if status == Z_BUF_ERROR && inputOffset >= totalInput && stream.avail_in == 0 {
                        return output
                    }
                    if status != Z_OK {
                        poisonLocked()
                        throw WireCompressionError.decompressionFailed(status)
                    }
                    if inputOffset >= totalInput && stream.avail_in == 0 && stream.avail_out > 0 {
                        return output
                    }
                }
            }
        }
    }
}
