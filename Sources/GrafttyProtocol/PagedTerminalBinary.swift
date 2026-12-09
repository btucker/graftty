import Foundation

/// Optional checkpoint/page encoding inside the existing length-prefixed control
/// carrier: magic + version, u32 metadata length, JSON metadata, payload.
/// `binary-v1` carries raw Ghostty snapshot bytes; `binary-v2` adds a 1-byte
/// compression flag (`0x00` raw, `0x01` raw-deflate) cutting snapshot bytes ~85-92%.
public enum PagedTerminalBinary {
    public static let environmentName = "GRAFTTY_TERMINAL_PAGING_ENCODING"
    public static let encodingName = "binary-v1"
    public static let encodingNameV2 = "binary-v2"
    private static let magic: [UInt8] = [0x89, 0x47, 0x50, 0x47]
    private static let version: UInt8 = 1
    private static let versionV2: UInt8 = 2
    private static let metadataLimit = 4096

    /// Version-independent detection lets callers reject an unsupported binary
    /// version instead of silently dropping it as malformed UTF-8 control text.
    public static func isBinary(_ data: Data) -> Bool { data.starts(with: magic) }

    public static func encode(_ event: PagedTerminalEvent, compressed: Bool = false) throws -> Data {
        try PagedTerminalEnvelope(event: event).validate()
        let bytes = try payload(of: event)
        let metadata = try JSONEncoder.shared.encode(PagedTerminalEnvelope(event: replacingPayload(of: event, with: Data())))
        guard metadata.count <= metadataLimit else { throw PagedTerminalEnvelope.Error.tooLarge }
        let count = UInt32(metadata.count)

        if compressed {
            let wirePayload: Data
            let flag: UInt8
            if bytes.count >= WireCompressedFrame.defaultMinimumBytes,
               let deflated = try? WireCompression.deflate(bytes),
               deflated.count < bytes.count {
                wirePayload = deflated
                flag = WireCompressedFrame.deflateFlag
            } else {
                wirePayload = bytes
                flag = WireCompressedFrame.rawFlag
            }
            var wire = Data(magic)
            wire.reserveCapacity(10 + metadata.count + wirePayload.count)
            wire.append(contentsOf: [
                versionV2, flag,
                UInt8(count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)
            ])
            wire.append(metadata)
            wire.append(wirePayload)
            return wire
        }

        var wire = Data(magic)
        wire.reserveCapacity(9 + metadata.count + bytes.count)
        wire.append(contentsOf: [version, UInt8(count >> 24), UInt8(truncatingIfNeeded: count >> 16),
                                UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)])
        wire.append(metadata)
        wire.append(bytes)
        return wire
    }

    public static func decode(_ wire: Data) throws -> PagedTerminalEvent {
        guard wire.count <= StdErrControlFraming.maxFrameLength else { throw PagedTerminalEnvelope.Error.tooLarge }
        let prefix = Array(wire.prefix(10))
        guard prefix.count >= 9, prefix.starts(with: magic) else {
            throw PagedTerminalEnvelope.Error.invalid
        }
        let ver = prefix[4]
        let headerSize: Int
        let compressionFlag: UInt8
        let size: Int
        switch ver {
        case version:
            headerSize = 9
            compressionFlag = WireCompressedFrame.rawFlag
            size = Int(UInt32(prefix[5]) << 24 | UInt32(prefix[6]) << 16 | UInt32(prefix[7]) << 8 | UInt32(prefix[8]))
        case versionV2:
            guard prefix.count == 10 else { throw PagedTerminalEnvelope.Error.invalid }
            headerSize = 10
            compressionFlag = prefix[5]
            size = Int(UInt32(prefix[6]) << 24 | UInt32(prefix[7]) << 16 | UInt32(prefix[8]) << 8 | UInt32(prefix[9]))
        default:
            throw PagedTerminalEnvelope.Error.invalid
        }
        guard size > 0, size <= metadataLimit, size <= wire.count - headerSize else {
            throw PagedTerminalEnvelope.Error.invalid
        }
        let metadata = try JSONDecoder.shared.decode(PagedTerminalEnvelope.self, from: Data(wire.dropFirst(headerSize).prefix(size)))
        guard metadata.terminalPaging == 1, metadata.request == nil, let event = metadata.event,
              try payload(of: event).isEmpty else { throw PagedTerminalEnvelope.Error.invalid }

        let rawBody = Data(wire.dropFirst(headerSize + size))
        let maxPayloadBytes: Int = switch event {
        case .checkpoint: PagedTerminalLimits.readyBytes
        case .page: PagedTerminalLimits.pageBytes
        default: throw PagedTerminalEnvelope.Error.invalid
        }
        let body: Data
        switch compressionFlag {
        case WireCompressedFrame.rawFlag:
            body = rawBody
        case WireCompressedFrame.deflateFlag:
            do {
                body = try WireCompression.inflate(rawBody, maxOutputBytes: maxPayloadBytes)
            } catch WireCompressionError.outputLimitExceeded {
                throw PagedTerminalEnvelope.Error.tooLarge
            } catch {
                throw PagedTerminalEnvelope.Error.invalid
            }
        default:
            throw PagedTerminalEnvelope.Error.invalid
        }
        let decoded = try replacingPayload(of: event, with: body)
        try PagedTerminalEnvelope(event: decoded).validate()
        return decoded
    }

    private static func payload(of event: PagedTerminalEvent) throws -> Data {
        switch event {
        case .checkpoint(let checkpoint): return checkpoint.ready
        case .page(let page): return page.data
        default: throw PagedTerminalEnvelope.Error.invalid
        }
    }

    private static func replacingPayload(of event: PagedTerminalEvent, with data: Data) throws -> PagedTerminalEvent {
        switch event {
        case .checkpoint(let value):
            return .checkpoint(.init(incarnation: value.incarnation, id: value.id, codec: value.codec,
                cols: value.cols, rows: value.rows, ready: data,
                hasPrimaryHistory: value.hasPrimaryHistory, hasAlternateHistory: value.hasAlternateHistory))
        case .page(let value):
            return .page(.init(incarnation: value.incarnation, checkpointID: value.checkpointID,
                requestID: value.requestID, ordinal: value.ordinal, screen: value.screen, data: data, complete: value.complete))
        default: throw PagedTerminalEnvelope.Error.invalid
        }
    }
}
