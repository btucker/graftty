import Foundation

/// Typed commands only. CDP method names, sockets and profile paths stay on the host.
public enum ChromeTabAction: Codable, Equatable, Sendable {
    case list
    case launch(url: String)
    case launchOffer(id: UUID, url: String)
    case select(tabID: String)
    case frame(tabID: String, lastSequence: UInt64? = nil)
    case tap(tabID: String, x: Double, y: Double)
    case scroll(tabID: String, x: Double, y: Double, deltaX: Double, deltaY: Double)
    case text(tabID: String, text: String)
    case key(tabID: String, key: ChromeTabKey)
    case back(tabID: String)
    case forward(tabID: String)
    case reload(tabID: String)
    case viewport(tabID: String, width: Int, height: Int)

    public var tabID: String? {
        switch self {
        case .list, .launch, .launchOffer: return nil
        case .select(let id), .frame(let id, _), .tap(let id, _, _), .scroll(let id, _, _, _, _), .text(let id, _), .key(let id, _), .back(let id), .forward(let id), .reload(let id), .viewport(let id, _, _): return id
        }
    }

    public var isValid: Bool {
        if let tabID, tabID.isEmpty || tabID.utf8.count > 128 { return false }
        func point(_ x: Double, _ y: Double) -> Bool { x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) }
        switch self {
        case .launch(let raw), .launchOffer(_, let raw):
            guard raw.utf8.count <= 8192, let url = URL(string: raw), let host = url.host, !host.isEmpty else { return false }
            return ["https", "http"].contains(url.scheme?.lowercased() ?? "") && url.user == nil && url.password == nil
        case .tap(_, let x, let y): return point(x, y)
        case .scroll(_, let x, let y, let dx, let dy): return point(x, y) && dx.isFinite && dy.isFinite && abs(dx) <= 2000 && abs(dy) <= 2000
        case .text(_, let text): return text.utf8.count <= 4096
        case .viewport(_, let width, let height):
            return (320...1024).contains(width) && (240...1600).contains(height) && width * height <= 1_500_000
        default: return true
        }
    }
}

public enum ChromeTabKey: String, Codable, Equatable, Sendable { case enter, tab, backspace, escape }

public struct ChromeTabRequest: Codable, Equatable, Sendable {
    public var target: String
    public var action: ChromeTabAction
    public init(target: String, action: ChromeTabAction) { self.target = target; self.action = action }
    public static let maximumRequestBytes = 16 * 1024
    public static let maximumResponseBytes = 1024 * 1024
}

/// @spec CHROME-3.7: When a host tab URL exceeds its metadata budget, the application shall preserve an optional truncation flag across the Chrome channel and decode legacy tabs without that flag.
public struct ChromeTab: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var url: String
    public var urlTruncated: Bool?
    public init(id: String, title: String, url: String, urlTruncated: Bool? = nil) {
        self.id = id; self.title = title; self.url = url; self.urlTruncated = urlTruncated
    }
}

/// @spec CHROME-3.6: When viewport metadata crosses the Chrome channel, the application shall preserve each frame's CSS width, height, and viewport identity and decode legacy frames and state without that metadata.
public struct ChromeTabFrame: Codable, Equatable, Sendable {
    public var tabID: String
    public var jpeg: Data
    public var sequence: UInt64
    public var width: Int?
    public var height: Int?
    public var viewportID: UInt64?
    public init(tabID: String, jpeg: Data, sequence: UInt64, width: Int? = nil, height: Int? = nil, viewportID: UInt64? = nil) {
        self.tabID = tabID; self.jpeg = jpeg; self.sequence = sequence
        self.width = width; self.height = height; self.viewportID = viewportID
    }
    public static let maximumJPEGBytes = 512 * 1024
    public static let viewportWidth = 1024
    public static let viewportHeight = 768
}

/// @spec CHROME-3.4: When browser navigation crosses the Chrome channel, the application shall encode typed back, forward, and reload actions with their selected-tab identity, reject invalid tab identities, and decode state from hosts without navigation availability.
public struct ChromeTabState: Codable, Equatable, Sendable {
    public var tabs: [ChromeTab]
    public var selectedTabID: String?
    public var frame: ChromeTabFrame?
    /// True when the client supplied `lastSequence` matching the latest frame
    /// and the host omitted the unchanged JPEG bytes to avoid redundant transfer.
    public var frameUnchanged: Bool?
    /// Unspecified when no tab is selected or an older host omits history metadata.
    public var canGoBack: Bool?
    public var canGoForward: Bool?
    public var width: Int?
    public var height: Int?
    public var viewportID: UInt64?
    public init(tabs: [ChromeTab] = [], selectedTabID: String? = nil, frame: ChromeTabFrame? = nil,
                frameUnchanged: Bool? = nil,
                canGoBack: Bool? = nil, canGoForward: Bool? = nil,
                width: Int? = nil, height: Int? = nil, viewportID: UInt64? = nil) {
        self.tabs = tabs; self.selectedTabID = selectedTabID; self.frame = frame
        self.frameUnchanged = frameUnchanged
        self.canGoBack = canGoBack; self.canGoForward = canGoForward
        self.width = width; self.height = height; self.viewportID = viewportID
    }
}

public struct ChromeTabResponse: Codable, Equatable, Sendable {
    public var state: ChromeTabState?
    public var error: String?
    public init(state: ChromeTabState? = nil, error: String? = nil) { self.state = state; self.error = error }

    /// Base64 JPEGs can contain many slashes. Escaping each slash doubles wire size.
    public func encoded() throws -> Data {
        try JSONEncoder.shared.encode(self)
    }

    private static let binaryMagic: [UInt8] = [0x89, 0x47, 0x43, 0x54] // "\x89GCT"
    private static let binaryVersion: UInt8 = 1
    private static let metadataLimit = 256 * 1024

    /// Binary wire form for `chrome-tabs-v2`: carries raw JPEG bytes without Base64
    /// expansion (`[4B "\x89GCT"][1B ver][4B metaLen][JSON metadata][raw JPEG]`).
    public func encodedBinary() throws -> Data {
        guard let state, let frame = state.frame, !frame.jpeg.isEmpty else {
            return try encoded()
        }
        var strippedState = state
        strippedState.frame = ChromeTabFrame(
            tabID: frame.tabID, jpeg: Data(), sequence: frame.sequence,
            width: frame.width, height: frame.height, viewportID: frame.viewportID
        )
        let metadata = try JSONEncoder.shared.encode(ChromeTabResponse(state: strippedState, error: error))
        guard metadata.count <= Self.metadataLimit else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Chrome metadata too large"))
        }
        let count = UInt32(metadata.count)
        var wire = Data(Self.binaryMagic)
        wire.reserveCapacity(9 + metadata.count + frame.jpeg.count)
        wire.append(contentsOf: [
            Self.binaryVersion,
            UInt8(count >> 24), UInt8(truncatingIfNeeded: count >> 16),
            UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count)
        ])
        wire.append(metadata)
        wire.append(frame.jpeg)
        return wire
    }

    public static func decodeAuto(_ wire: Data) throws -> ChromeTabResponse {
        guard wire.starts(with: binaryMagic) else {
            return try JSONDecoder.shared.decode(ChromeTabResponse.self, from: wire)
        }
        let header = Array(wire.prefix(9))
        guard header.count == 9, header[4] == binaryVersion else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome binary header"))
        }
        let metaLen = Int(UInt32(header[5]) << 24 | UInt32(header[6]) << 16 | UInt32(header[7]) << 8 | UInt32(header[8]))
        guard metaLen > 0, metaLen <= metadataLimit, metaLen <= wire.count - 9 else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome metadata length"))
        }
        var response = try JSONDecoder.shared.decode(ChromeTabResponse.self, from: Data(wire.dropFirst(9).prefix(metaLen)))
        let jpeg = Data(wire.dropFirst(9 + metaLen))
        guard jpeg.count <= ChromeTabFrame.maximumJPEGBytes, response.state?.frame != nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome JPEG payload"))
        }
        response.state?.frame?.jpeg = jpeg
        return response
    }
}

/// Wire message sent host → client on `chrome-tabs-v3@graftty.dev`, carrying
/// either an RPC reply (`ChromeTabResponse`) or an unsolicited server-pushed
/// binary JPEG frame (`"\x89GCF"` magic) emitted on CDP `screencastFrame` arrival.
public enum ChromeTabWireMessage: Equatable, Sendable {
    case response(ChromeTabResponse)
    case pushedFrame(ChromeTabFrame)

    private static let pushMagic: [UInt8] = [0x89, 0x47, 0x43, 0x46] // "\x89GCF"
    private static let pushVersion: UInt8 = 1
    private static let metadataLimit = 16 * 1024

    public static func isPushedFrame(_ wire: Data) -> Bool {
        wire.starts(with: pushMagic)
    }

    public static func encodePushedFrame(_ frame: ChromeTabFrame) throws -> Data {
        guard !frame.jpeg.isEmpty, frame.jpeg.count <= ChromeTabFrame.maximumJPEGBytes else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome pushed frame JPEG"))
        }
        let metaFrame = ChromeTabFrame(
            tabID: frame.tabID,
            jpeg: Data(),
            sequence: frame.sequence,
            width: frame.width,
            height: frame.height,
            viewportID: frame.viewportID
        )
        let metadata = try JSONEncoder.shared.encode(metaFrame)
        guard metadata.count <= metadataLimit else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Chrome pushed frame metadata too large"))
        }
        let count = UInt32(metadata.count)
        var wire = Data(pushMagic)
        wire.reserveCapacity(9 + metadata.count + frame.jpeg.count)
        wire.append(contentsOf: [
            pushVersion,
            UInt8(count >> 24), UInt8(truncatingIfNeeded: count >> 16),
            UInt8(truncatingIfNeeded: count >> 8), UInt8(truncatingIfNeeded: count),
        ])
        wire.append(metadata)
        wire.append(frame.jpeg)
        return wire
    }

    public static func decodeAuto(_ wire: Data) throws -> ChromeTabWireMessage {
        guard wire.starts(with: pushMagic) else {
            return .response(try ChromeTabResponse.decodeAuto(wire))
        }
        let header = Array(wire.prefix(9))
        guard header.count == 9, header[4] == pushVersion else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome pushed frame header"))
        }
        let metaLen = Int(UInt32(header[5]) << 24 | UInt32(header[6]) << 16 | UInt32(header[7]) << 8 | UInt32(header[8]))
        guard metaLen > 0, metaLen <= metadataLimit, metaLen <= wire.count - 9 else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome pushed frame metadata length"))
        }
        var frame = try JSONDecoder.shared.decode(ChromeTabFrame.self, from: Data(wire.dropFirst(9).prefix(metaLen)))
        let jpeg = Data(wire.dropFirst(9 + metaLen))
        guard !jpeg.isEmpty, jpeg.count <= ChromeTabFrame.maximumJPEGBytes else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid Chrome pushed JPEG payload"))
        }
        frame.jpeg = jpeg
        return .pushedFrame(frame)
    }
}
