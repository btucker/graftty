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

    /// Lightweight metadata extracted from a binary frame without inflating
    /// its snapshot/page payload, enabling zero-copy relay forwarding.
    public struct Metadata: Equatable, Sendable {
        public let version: UInt8
        public let compressionFlag: UInt8
        /// Metadata-only event (empty `ready`/`data` payload).
        public let event: PagedTerminalEvent

        public var isCompressed: Bool { version == PagedTerminalBinary.versionV2 }

        public var checkpointGrid: (cols: UInt16, rows: UInt16)? {
            if case .checkpoint(let checkpoint) = event {
                return (checkpoint.cols, checkpoint.rows)
            }
            return nil
        }

        public init(version: UInt8, compressionFlag: UInt8, event: PagedTerminalEvent) {
            self.version = version
            self.compressionFlag = compressionFlag
            self.event = event
        }
    }

    /// An opaque pre-encoded `PagedTerminalBinary` wire frame alongside its
    /// validated header metadata. Mac relays forward `wire` directly when the
    /// downstream client negotiated the matching binary version, avoiding
    /// inflate + JSON re-encode + re-deflate copies.
    public struct RawFrame: Equatable, Sendable {
        public let wire: Data
        public let metadata: Metadata

        public init(wire: Data, metadata: Metadata) {
            self.wire = wire
            self.metadata = metadata
        }

        /// Returns `true` when `wire` can be forwarded byte-for-byte to a peer
        /// with the given binary paging capabilities.
        public func matches(binaryPaging: Bool, compressedPaging: Bool) -> Bool {
            guard binaryPaging else { return false }
            return metadata.isCompressed == compressedPaging
        }

        /// Lazily decodes the full event (inflating payload if needed) for
        /// transcoding to an older peer or legacy JSON client.
        public func decodeEvent() throws -> PagedTerminalEvent {
            try PagedTerminalBinary.decode(wire)
        }
    }

    /// Parses and validates only the header + JSON metadata of a binary frame
    /// without touching or inflating the payload bytes.
    public static func decodeMetadata(_ wire: Data) throws -> Metadata {
        let parsed = try parseHeader(wire)
        return Metadata(version: parsed.version, compressionFlag: parsed.compressionFlag, event: parsed.event)
    }

    private static func parseHeader(_ wire: Data) throws -> (version: UInt8, compressionFlag: UInt8, event: PagedTerminalEvent, payloadOffset: Int) {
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
            guard compressionFlag == WireCompressedFrame.rawFlag || compressionFlag == WireCompressedFrame.deflateFlag else {
                throw PagedTerminalEnvelope.Error.invalid
            }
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
        return (ver, compressionFlag, event, headerSize + size)
    }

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
        let parsed = try parseHeader(wire)
        let event = parsed.event
        let rawBody = Data(wire.dropFirst(parsed.payloadOffset))
        let maxPayloadBytes: Int = switch event {
        case .checkpoint: PagedTerminalLimits.readyBytes
        case .page: PagedTerminalLimits.pageBytes
        default: throw PagedTerminalEnvelope.Error.invalid
        }
        let body: Data
        switch parsed.compressionFlag {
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
