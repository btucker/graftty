import Foundation
import CoreFoundation

/// A control event carried on a transport's text-shaped control carrier,
/// alongside — but multiplexed separately from — raw PTY bytes. Two
/// transports share this shape as of REMOTE-9: the `/ws` bridge encodes
/// it as a WebSocket *text* frame, and `GrafttyHostAgent`'s SSH terminal
/// path (`TerminalSessionHandler`/`TerminalSessionClient`) encodes it as
/// a length-prefixed (`<u32 BE length><UTF-8 JSON>`) frame on the SSH
/// channel's `.stdErr` sub-stream. Binary/`.channel` frames carry raw PTY
/// bytes; this shape is for everything else.
///
public enum WebControlEnvelope: Equatable {
    /// Upper bound on a `DisplayGrid` dimension carried by any envelope.
    /// `DisplayGrid` itself only enforces `> 0` (it has no notion of a
    /// transport-level cap), so an over-cap grid can be constructed and
    /// broadcast — `.ownership`'s decode path below is the one place this
    /// enum still *rejects* rather than clamps, because a `DisplayGrid`
    /// already over cap has already reached `SessionDisplayOwnershipStore`
    /// and every OTHER client's `.ownership` broadcast must fail parse
    /// identically (this is deliberately a shared, `public` constant —
    /// SSH's `TerminalSessionHandler` clamps pty-req/window-change
    /// dimensions to it before they ever reach the store, closing that
    /// hole at the source instead of merely detecting it here).
    public static let maxGridDimension = 10_000

    /// Clamp an arbitrary `Int` dimension (cols or rows) to
    /// `maxGridDimension`, mirroring `UInt16(clamping:)`'s posture for the
    /// lower bound (negative values clamp to 0) while additionally
    /// bounding the upper end. Callers that already hold a valid
    /// (`> 0`)-checked `UInt16` — e.g. SSH's window-change handler — only
    /// need this to enforce the upper cap.
    public static func clampedGridDimension(_ value: Int) -> UInt16 {
        UInt16(clamping: min(value, maxGridDimension))
    }

    /// Client → server legacy resize. Kept during ownership migration so older
    /// clients fail soft while owner-aware clients move to `.ownerResize`.
    case resize(cols: UInt16, rows: UInt16)

    /// Server → client. "The PTY's current dimensions are these." Sent on
    /// WebSocket open and again whenever the server observes a size
    /// change (e.g. a sibling client resized via its own `resize` frame).
    /// Clients use this to size their rendering frame so a wider-than-
    /// screen server grid can be scrolled horizontally on a phone while
    /// the Mac pane holds its original width.
    case grid(cols: UInt16, rows: UInt16)
    /// `opensLinks` declares that the client opens links the host addresses to
    /// its device. The encoder omits nil, and older hosts ignore the field.
    case hello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: UInt16,
        rows: UInt16,
        opensLinks: Bool? = nil
    )
    case takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: UInt16, rows: UInt16)
    /// REMOTE-9.12: `xpixel`/`ypixel` carry the owner's terminal pixel size
    /// for the PTY's `ws_xpixel`/`ws_ypixel`. Zero means unspecified: the
    /// encoder omits zero fields (keeping the pre-pixel wire shape for
    /// grid-only senders) and the parser maps a missing or invalid field to
    /// zero instead of failing, so older peers interoperate in both directions.
    case ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: UInt16,
        rows: UInt16,
        xpixel: UInt16 = 0,
        ypixel: UInt16 = 0
    )
    case ownership(DisplayOwnershipSnapshot)
    case imagePaste(ImagePasteMessage)
    /// Client → server: adjust live PTY streaming for pane visibility.
    case visibility(TerminalVisibility)
    /// Client → server: pause live PTY streaming while retaining the attachment.
    case pause
    /// Client → server: resume live PTY streaming from a known stream cursor.
    case resume(incarnation: UInt64, mutationEpoch: UInt64, lastSeq: UInt64)
    /// Server → client: anchor the current stream cursor after a checkpoint/attach.
    case streamSync(incarnation: UInt64, mutationEpoch: UInt64, seq: UInt64)
    /// Server → client: confirm delta resume succeeded without wiping scrollback.
    case resumeAck(incarnation: UInt64, mutationEpoch: UInt64, fromSeq: UInt64, currentSeq: UInt64)

    public enum ParseError: Error, Equatable {
        case notJSON
        case unknownType(String)
        case missingField(String)
        case invalidField(String)
        case invalidDimension
    }

    private struct PasteEnvelope: Codable {
        let type: String
        let message: ImagePasteMessage
    }

    public static func parse(_ data: Data) throws -> WebControlEnvelope {
        // Sorted paste frames put the large Base64 field before the type.
        // Use the prefix only as a hint and verify the decoded discriminator.
        if data.starts(with: #"{"message":"#.utf8),
           let paste = try? JSONDecoder.shared.decode(PasteEnvelope.self, from: data),
           paste.type == "imagePaste" {
            return .imagePaste(paste.message)
        }
        let json: Any
        do {
            json = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ParseError.notJSON
        }
        guard let dict = json as? [String: Any] else { throw ParseError.notJSON }
        guard let type = dict["type"] as? String else { throw ParseError.missingField("type") }
        switch type {
        case "imagePaste":
            guard let message = dict["message"] else { throw ParseError.missingField("message") }
            guard JSONSerialization.isValidJSONObject(message) else {
                throw ParseError.invalidField("message")
            }
            return .imagePaste(try JSONDecoder.shared.decode(PasteEnvelope.self, from: data).message)
        case "resize":
            let grid = try parseGrid(dict)
            return .resize(cols: grid.cols, rows: grid.rows)
        case "grid":
            let grid = try parseGrid(dict)
            return .grid(cols: grid.cols, rows: grid.rows)
        case "hello":
            let clientID = try parseClientID(dict)
            let kind = try parseKind(dict)
            let role = try parseRole(dict)
            guard let visible = dict["visible"] as? Bool else { throw ParseError.missingField("visible") }
            let grid = try parseGrid(dict)
            return .hello(
                clientID: clientID,
                kind: kind,
                role: role,
                visible: visible,
                cols: grid.cols,
                rows: grid.rows,
                opensLinks: dict["opensLinks"] as? Bool
            )
        case "takeControl":
            let clientID = try parseClientID(dict)
            let kind = try parseKind(dict)
            let grid = try parseGrid(dict)
            return .takeControl(clientID: clientID, kind: kind, cols: grid.cols, rows: grid.rows)
        case "ownerResize":
            let clientID = try parseClientID(dict)
            let epoch = try parseEpoch(dict)
            let grid = try parseGrid(dict)
            return .ownerResize(
                clientID: clientID,
                epoch: epoch,
                cols: grid.cols,
                rows: grid.rows,
                xpixel: parseOptionalPixel(dict["xpixel"]),
                ypixel: parseOptionalPixel(dict["ypixel"])
            )
        case "ownership":
            guard let snapshotObject = dict["snapshot"] else { throw ParseError.missingField("snapshot") }
            guard JSONSerialization.isValidJSONObject(snapshotObject) else {
                throw ParseError.invalidField("snapshot")
            }
            let snapshotData = try JSONSerialization.data(withJSONObject: snapshotObject)
            do {
                let snapshot = try JSONDecoder().decode(DisplayOwnershipSnapshot.self, from: snapshotData)
                guard snapshot.grid.cols <= maxGridDimension, snapshot.grid.rows <= maxGridDimension else {
                    throw ParseError.invalidDimension
                }
                return .ownership(snapshot)
            } catch DisplayGrid.ValidationError.invalidDimension {
                throw ParseError.invalidDimension
            } catch ParseError.invalidDimension {
                throw ParseError.invalidDimension
            } catch {
                throw ParseError.invalidField("snapshot")
            }
        case "visibility":
            guard let raw = dict["mode"] as? String else { throw ParseError.missingField("mode") }
            guard let mode = TerminalVisibility(rawValue: raw) else { throw ParseError.invalidField("mode") }
            return .visibility(mode)
        case "pause":
            return .pause
        case "resume":
            let incarnation = try parseUInt64(dict, field: "incarnation")
            let mutationEpoch = try parseUInt64(dict, field: "mutationEpoch")
            let lastSeq = try parseUInt64(dict, field: "lastSeq")
            return .resume(incarnation: incarnation, mutationEpoch: mutationEpoch, lastSeq: lastSeq)
        case "streamSync":
            let incarnation = try parseUInt64(dict, field: "incarnation")
            let mutationEpoch = try parseUInt64(dict, field: "mutationEpoch")
            let seq = try parseUInt64(dict, field: "seq")
            return .streamSync(incarnation: incarnation, mutationEpoch: mutationEpoch, seq: seq)
        case "resumeAck":
            let incarnation = try parseUInt64(dict, field: "incarnation")
            let mutationEpoch = try parseUInt64(dict, field: "mutationEpoch")
            let fromSeq = try parseUInt64(dict, field: "fromSeq")
            let currentSeq = try parseUInt64(dict, field: "currentSeq")
            return .resumeAck(incarnation: incarnation, mutationEpoch: mutationEpoch, fromSeq: fromSeq, currentSeq: currentSeq)
        default:
            throw ParseError.unknownType(type)
        }
    }

    /// Serialize to the JSON text shape a server-side parser expects.
    /// Kept adjacent to `parse` so renaming a field updates both directions.
    public func encoded() -> String {
        switch self {
        case let .resize(cols, rows):
            return Self.encodeObject(["cols": cols, "rows": rows, "type": "resize"])
        case let .grid(cols, rows):
            return Self.encodeObject(["cols": cols, "rows": rows, "type": "grid"])
        case let .hello(clientID, kind, role, visible, cols, rows, opensLinks):
            var object: [String: Any] = [
                "clientID": clientID.rawValue,
                "cols": cols,
                "kind": kind.rawValue,
                "role": role.rawValue,
                "rows": rows,
                "type": "hello",
                "visible": visible,
            ]
            if let opensLinks { object["opensLinks"] = opensLinks }
            return Self.encodeObject(object)
        case let .takeControl(clientID, kind, cols, rows):
            return Self.encodeObject([
                "clientID": clientID.rawValue,
                "cols": cols,
                "kind": kind.rawValue,
                "rows": rows,
                "type": "takeControl",
            ])
        case let .ownerResize(clientID, epoch, cols, rows, xpixel, ypixel):
            var object: [String: Any] = [
                "clientID": clientID.rawValue,
                "cols": cols,
                "epoch": epoch,
                "rows": rows,
                "type": "ownerResize",
            ]
            if xpixel > 0 { object["xpixel"] = xpixel }
            if ypixel > 0 { object["ypixel"] = ypixel }
            return Self.encodeObject(object)
        case let .imagePaste(message):
            let data = try! JSONEncoder.canonical.encode(PasteEnvelope(type: "imagePaste", message: message))
            return String(decoding: data, as: UTF8.self)
        case let .ownership(snapshot):
            let snapshotData = try! JSONEncoder.shared.encode(snapshot)
            let snapshotObject = try! JSONSerialization.jsonObject(with: snapshotData)
            return Self.encodeObject(["snapshot": snapshotObject, "type": "ownership"])
        case let .visibility(mode):
            return Self.encodeObject(["mode": mode.rawValue, "type": "visibility"])
        case .pause:
            return Self.encodeObject(["type": "pause"])
        case let .resume(incarnation, mutationEpoch, lastSeq):
            return Self.encodeObject([
                "incarnation": incarnation,
                "lastSeq": lastSeq,
                "mutationEpoch": mutationEpoch,
                "type": "resume",
            ])
        case let .streamSync(incarnation, mutationEpoch, seq):
            return Self.encodeObject([
                "incarnation": incarnation,
                "mutationEpoch": mutationEpoch,
                "seq": seq,
                "type": "streamSync",
            ])
        case let .resumeAck(incarnation, mutationEpoch, fromSeq, currentSeq):
            return Self.encodeObject([
                "currentSeq": currentSeq,
                "fromSeq": fromSeq,
                "incarnation": incarnation,
                "mutationEpoch": mutationEpoch,
                "type": "resumeAck",
            ])
        }
    }

    private static func parseClientID(_ dict: [String: Any]) throws -> DisplayClientID {
        guard let rawValue = dict["clientID"] as? String else { throw ParseError.missingField("clientID") }
        return DisplayClientID(rawValue)
    }

    private static func parseKind(_ dict: [String: Any]) throws -> DisplayClientKind {
        guard let rawValue = dict["kind"] as? String else { throw ParseError.missingField("kind") }
        guard let kind = DisplayClientKind(rawValue: rawValue) else { throw ParseError.invalidField("kind") }
        return kind
    }

    private static func parseRole(_ dict: [String: Any]) throws -> DisplayClientRole {
        guard let rawValue = dict["role"] as? String else { throw ParseError.missingField("role") }
        guard let role = DisplayClientRole(rawValue: rawValue) else { throw ParseError.invalidField("role") }
        return role
    }

    private static func parseGrid(_ dict: [String: Any]) throws -> DisplayGrid {
        guard let cols = dict["cols"] as? Int else { throw ParseError.missingField("cols") }
        guard let rows = dict["rows"] as? Int else { throw ParseError.missingField("rows") }
        guard cols > 0, rows > 0, cols <= maxGridDimension, rows <= maxGridDimension else {
            throw ParseError.invalidDimension
        }
        return try DisplayGrid(cols: UInt16(cols), rows: UInt16(rows))
    }

    /// REMOTE-9.12: an optional pixel dimension. Anything other than an
    /// integer in `UInt16`'s range (missing, null, negative, fractional,
    /// boolean, string, oversized) is unspecified (0), never a parse error.
    private static func parseOptionalPixel(_ raw: Any?) -> UInt16 {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return 0 }
        let value = number.doubleValue
        guard value.rounded() == value, value >= 0, value <= Double(UInt16.max) else { return 0 }
        return UInt16(value)
    }

    private static func parseEpoch(_ dict: [String: Any]) throws -> UInt64 {
        try parseUInt64(dict, field: "epoch")
    }

    private static func parseUInt64(_ dict: [String: Any], field: String) throws -> UInt64 {
        guard let raw = dict[field] else { throw ParseError.missingField(field) }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw ParseError.invalidField(field)
        }

        switch String(cString: number.objCType) {
        case "c", "s", "i", "l", "q":
            guard number.int64Value >= 0 else { throw ParseError.invalidField(field) }
            return UInt64(number.int64Value)
        case "C", "S", "I", "L", "Q":
            return number.uint64Value
        default:
            throw ParseError.invalidField(field)
        }
    }

    private static func encodeObject(_ object: [String: Any]) -> String {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        return String(data: data, encoding: .utf8)!
    }
}
