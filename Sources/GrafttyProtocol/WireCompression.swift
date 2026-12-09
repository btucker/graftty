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

    public static func encode(_ payload: Data, minimumBytes: Int = defaultMinimumBytes, level: Int32 = WireCompression.defaultLevel) -> Data {
        if payload.count >= minimumBytes,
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
