import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The canonical authority of an HTTP(S) URL or a requested browser tunnel.
public struct BrowserDestination: Hashable, Sendable {
    public let host: String
    public let port: UInt16

    public init?(url: URL) {
        let scheme = url.scheme?.lowercased()
        guard scheme == "http" || scheme == "https", let host = url.host,
              url.user == nil, url.password == nil else { return nil }
        let port = url.port
        guard port != nil || URLComponents(url: url, resolvingAgainstBaseURL: true)?.rangeOfPort == nil else { return nil }
        self.init(host: host, port: port ?? (scheme == "https" ? 443 : 80))
    }

    public init?(host: String, port: Int) {
        guard let port = UInt16(exactly: port), port > 0 else { return nil }
        let unbracketed = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard let lower = Self.asciiHost(unbracketed)?.lowercased() else { return nil }
        let name = lower.hasSuffix(".") ? String(lower.dropLast()) : lower
        if name.contains(":") {
            // An interface name doesn't change what kind of address it is.
            guard let address = Self.numericAddress(String(name.prefix { $0 != "%" })) else { return nil }
            self.host = address
        } else if Self.endsInNumber(name) {
            guard let bytes = Self.ipv4(name) else { return nil }
            self.host = Self.dotted(bytes)
        } else {
            guard (1...253).contains(name.utf8.count), name.utf8.allSatisfy(Self.isNameByte) else { return nil }
            self.host = name
        }
        self.port = port
    }

    /// localhost and every name below it, which always mean the machine that looks them up.
    public var usesLocalhostName: Bool { host == "localhost" || host.hasSuffix(".localhost") }

    /// The host, with one name for every localhost name. They all reach the same server.
    public var canonicalHost: String { usesLocalhostName ? "localhost" : host }

    public var numericHost: String? {
        if usesLocalhostName { return "127.0.0.1" }
        return Self.numericAddress(host)
    }

    /// An IPv4 address as the IPv4-mapped IPv6 address in the form that browsers write.
    public var mappedHost: String? {
        guard let bytes = Self.addressBytes(host), bytes.count == 4 else { return nil }
        return "::ffff:" + [(bytes[0], bytes[1]), (bytes[2], bytes[3])]
            .map { String(UInt16($0) << 8 | UInt16($1), radix: 16) }.joined(separator: ":")
    }

    public var isLoopback: Bool {
        guard let numericHost, let bytes = Self.addressBytes(numericHost) else { return false }
        return bytes.count == 4 ? bytes[0] == 127 : numericHost == "::1"
    }

    public var isBlocked: Bool {
        guard let numericHost, let bytes = Self.addressBytes(numericHost) else { return false }
        if bytes.count == 4 {
            return bytes[0] == 0 || (bytes[0] == 169 && bytes[1] == 254) || bytes == [100, 100, 100, 200]
        }
        return (bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) || numericHost == "fd00:ec2::254" || numericHost == "::"
    }

    /// The address means something else on each machine, so a link to it must never open on another one.
    public var isMachineLocal: Bool { isLoopback || isBlocked }

    public var isPublicAddress: Bool {
        guard !isBlocked, let numericHost, let bytes = Self.addressBytes(numericHost) else { return false }
        if bytes.count == 16 {
            // Global unicast only. Exclude transition ranges that embed IPv4.
            return bytes[0] & 0xe0 == 0x20 && !bytes.starts(with: [0x20, 0x02])
                && !bytes.starts(with: [0x20, 0x01, 0x00, 0x00])
        }
        let a = bytes[0], b = bytes[1], c = bytes[2]
        return a != 0 && a != 10 && a != 127 && a < 224
            && !(a == 100 && (64...127).contains(b))
            && !(a == 172 && (16...31).contains(b))
            && !(a == 192 && (b == 168 || (b == 0 && c == 0)))
            && !(a == 198 && (b == 18 || b == 19))
    }

    /// The host as browsers look it up. They map full-width digits, for example, to plain ones, even
    /// when percent-encoded. `URL` maps a host only when it isn't encoded, so give it the decoded one.
    private static func asciiHost(_ host: String) -> String? {
        if host.utf8.allSatisfy({ $0 < 0x80 }) { return host }
        // Anything else could end the host early, such as a slash.
        guard host.utf8.allSatisfy({ $0 >= 0x80 || (65...90).contains($0) || isNameByte($0) }),
              let mapped = URL(string: "http://\(host)/")?.host, mapped.utf8.allSatisfy({ $0 < 0x80 }) else { return nil }
        return mapped
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (97...122).contains(byte) || (48...57).contains(byte) || byte == 45 || byte == 46 || byte == 95
    }

    /// Whether browsers read a name as an IPv4 address, valid or not: its last part is a number.
    private static func endsInNumber(_ name: String) -> Bool {
        guard let last = name.split(separator: ".", omittingEmptySubsequences: false).last, !last.isEmpty else { return false }
        return last.utf8.allSatisfy { (48...57).contains($0) } || ipv4Part(last) != nil
    }

    /// Parses an IPv4 address as browsers do (WHATWG URL Standard): up to four parts, the last of which fills
    /// the remaining bytes. `127.1`, `0x7f000001` and `2130706433` all mean 127.0.0.1.
    private static func ipv4(_ name: String) -> [UInt8]? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map(ipv4Part)
        guard (1...4).contains(parts.count), let last = parts[parts.count - 1] else { return nil }
        var address: UInt64 = 0
        for part in parts.dropLast() {
            guard let part, part <= 255 else { return nil }
            address = address << 8 | part
        }
        let lastBits = UInt64(8 * (5 - parts.count))
        guard last < 1 << lastBits else { return nil }
        address = address << lastBits | last
        return [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: address >> $0) }
    }

    /// Decimal, octal after `0`, or hexadecimal after `0x`, which alone means 0.
    private static func ipv4Part(_ text: Substring) -> UInt64? {
        let isHex = text.hasPrefix("0x"), radix = isHex ? 16 : text.count > 1 && text.hasPrefix("0") ? 8 : 10
        let digits = isHex ? text.dropFirst(2) : text
        if isHex, digits.isEmpty { return 0 }
        guard digits.utf8.allSatisfy({ (48...57).contains($0) || (isHex && (97...102).contains($0)) }) else { return nil }
        return UInt64(digits, radix: radix)
    }

    private static func dotted(_ bytes: [UInt8]) -> String { bytes.map(String.init).joined(separator: ".") }

    private static func addressBytes(_ host: String) -> [UInt8]? {
        #if canImport(Darwin) || canImport(Glibc)
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return withUnsafeBytes(of: &v4, Array.init) }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 { return withUnsafeBytes(of: &v6, Array.init) }
        #endif
        return nil
    }

    private static func numericAddress(_ host: String) -> String? {
        #if canImport(Darwin) || canImport(Glibc)
        guard let bytes = addressBytes(host) else { return nil }
        // An IPv4-mapped IPv6 address reaches the IPv4 address in its last four bytes.
        if bytes.count == 16, bytes.prefix(12) == [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 255, 255] { return dotted(Array(bytes.suffix(4))) }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        return bytes.withUnsafeBytes { input in
            guard inet_ntop(bytes.count == 4 ? AF_INET : AF_INET6, input.baseAddress, &output, socklen_t(output.count)) != nil
            else { return nil }
            return String(decoding: output.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
        #else
        return nil
        #endif
    }
}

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
            guard raw.utf8.count <= 8192, let url = URL(string: raw),
                  let destination = BrowserDestination(url: url) else { return false }
            return !destination.isBlocked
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
    /// Supplied only for a host that confirmed an agent port. The browser
    /// authority stays unchanged and the host rechecks the exact listener.
    public var agentListener: String?
    public init(target: String, action: ChromeTabAction, agentListener: String? = nil) {
        self.target = target; self.action = action; self.agentListener = agentListener
    }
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
