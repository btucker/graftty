import Foundation
import GrafttyProtocol

public struct RemoteMac: Codable, Sendable, Hashable, Identifiable {
    public let id: RemoteDeviceID
    public var transport: RemoteHostTransport
    public var directEndpoint: DirectSSHEndpoint?
    /// System OpenSSH destination, never the Graftty direct listener.
    public var maintenanceDestination: LinuxHostDestination?
    var discoveredLabel: String
    /// The saved name takes precedence over later host advertisements.
    package internal(set) var customLabel: String?
    public var label: String {
        get { customLabel ?? discoveredLabel }
        set { discoveredLabel = newValue }
    }
    public var fingerprint: RemoteIdentityFingerprint
    public var lastKnownBaseURL: URL?
    public var routes: [RemoteConnectionRoute]
    public var lastSuccessfulRoute: RemoteConnectionRoute?
    public var pairingProtocolVersion: Int?
    public var addedAt: Date
    public var lastUsedAt: Date?
    public var lastDiscoveredAt: Date?

    public init(
        id: RemoteDeviceID,
        label: String,
        fingerprint: RemoteIdentityFingerprint,
        lastKnownBaseURL: URL? = nil,
        transport: RemoteHostTransport = .tailcat,
        directEndpoint: DirectSSHEndpoint? = nil,
        maintenanceDestination: LinuxHostDestination? = nil,
        routes: [RemoteConnectionRoute] = [],
        lastSuccessfulRoute: RemoteConnectionRoute? = nil,
        addedAt: Date = Date(),
        lastUsedAt: Date? = nil,
        lastDiscoveredAt: Date? = nil
    ) {
        self.transport = transport
        self.directEndpoint = directEndpoint
        self.maintenanceDestination = maintenanceDestination
        self.id = id
        self.discoveredLabel = label
        self.fingerprint = fingerprint
        self.lastKnownBaseURL = lastKnownBaseURL
        self.routes =
            routes.isEmpty
            ? lastKnownBaseURL.map {
                [RemoteConnectionRoute(kind: .lan, baseURL: $0)]
            } ?? []
            : routes
        self.lastSuccessfulRoute = lastSuccessfulRoute
        self.pairingProtocolVersion = RemoteAccessProtocol.version
        self.addedAt = addedAt
        self.lastUsedAt = lastUsedAt
        self.lastDiscoveredAt = lastDiscoveredAt
    }

    private enum CodingKeys: String, CodingKey {
        case transport
        case directEndpoint
        case maintenanceDestination
        case id
        case discoveredLabel = "label"
        case customLabel
        case fingerprint
        case lastKnownBaseURL
        case routes
        case lastSuccessfulRoute
        case pairingProtocolVersion
        case addedAt
        case lastUsedAt
        case lastDiscoveredAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        transport = try container.decodeIfPresent(RemoteHostTransport.self, forKey: .transport) ?? .tailcat
        directEndpoint = try container.decodeIfPresent(DirectSSHEndpoint.self, forKey: .directEndpoint)
        maintenanceDestination = try container.decodeIfPresent(LinuxHostDestination.self, forKey: .maintenanceDestination)
        id = try container.decode(RemoteDeviceID.self, forKey: .id)
        discoveredLabel = try container.decode(String.self, forKey: .discoveredLabel)
        customLabel = try container.decodeIfPresent(String.self, forKey: .customLabel)
        fingerprint = try container.decode(
            RemoteIdentityFingerprint.self,
            forKey: .fingerprint
        )
        lastKnownBaseURL = try container.decodeIfPresent(
            URL.self,
            forKey: .lastKnownBaseURL
        )
        routes =
            try container.decodeIfPresent(
                [RemoteConnectionRoute].self,
                forKey: .routes
            ) ?? []
        lastSuccessfulRoute = try container.decodeIfPresent(
            RemoteConnectionRoute.self,
            forKey: .lastSuccessfulRoute
        )
        pairingProtocolVersion = try container.decodeIfPresent(
            Int.self,
            forKey: .pairingProtocolVersion
        )
        addedAt = try container.decode(Date.self, forKey: .addedAt)
        lastUsedAt = try container.decodeIfPresent(Date.self, forKey: .lastUsedAt)
        lastDiscoveredAt = try container.decodeIfPresent(
            Date.self,
            forKey: .lastDiscoveredAt
        )
    }
}

public typealias RemoteMacConnectionState = RemoteMacConnectionSummary.State

/// @spec REMOTE-20.1
/// When a saved remote host has no transport field or a legacy WebRTC transport, the application shall use Tailcat.
public enum RemoteHostTransport: String, Codable, Sendable, Hashable {
    case directSSH
    /// A host reached over its Tailcat endpoint, saved in Keychain against
    /// its key fingerprint.
    case tailcat

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "directSSH": self = .directSSH
        case "tailcat", "webRTC": self = .tailcat
        default:
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "Unknown RemoteHostTransport: \(raw)")
            )
        }
    }
}

/// @spec REMOTE-20.2
/// When a remote host uses direct SSH, the application shall persist its explicit Graftty endpoint with default port 8801.
public struct DirectSSHEndpoint: Codable, Sendable, Hashable {
    public let host: String
    public let port: Int

    public enum ValidationError: Error { case invalidHost, invalidPort }

    public init(host: String, port: Int = 8801) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, host.utf8.count <= 253,
              !host.contains(where: { $0.isWhitespace || $0.isNewline }),
              !host.contains("/"), !host.contains("@"), !host.contains("\\") else {
            throw ValidationError.invalidHost
        }
        guard (1...65535).contains(port) else { throw ValidationError.invalidPort }
        self.host = host
        self.port = port
    }

    private enum CodingKeys: String, CodingKey { case host, port }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(host: container.decode(String.self, forKey: .host),
                      port: container.decode(Int.self, forKey: .port))
    }
}
