import Foundation

/// @spec PORTS-5.38: When a remote open offer crosses a host connection, the application shall preserve its originating pane session and the paired device meant to open it, and decode older offers without those identities as unspecified.
/// @spec IMAGE-2.1: When a native preview offer crosses a host connection, the application shall preserve optional native preview intent, collection identity and recipient metadata while decoding absent or unknown intent without treating it as a native preview request.
public struct RemoteOpenOffer: Codable, Sendable, Equatable, Identifiable {
    public static let maxBytes = 20 * 1024 * 1024
    public static let chunkBytes = 48 * 1024
    public let id: UUID
    public let filename: String
    public let byteCount: Int
    public let url: URL?
    public package(set) var paneSessionName: String?
    /// The only device that may list, read and open this offer. Set for every link,
    /// and for a file only when a Mac controls the pane.
    public let browserOwnerDeviceID: RemoteDeviceID?
    /// The pane's `DisplayOwnershipSnapshot.epoch` when the host addressed this offer.
    /// It changes whenever control does, so an offer from an earlier turn at the pane is recognizable.
    public let controlEpoch: UInt64?
    /// The explicit "image" and "file" values identify native preview requests.
    /// Unknown intent values remain ordinary manually opened resources.
    public var isNativePreview: Bool { previewKind == "image" || previewKind == "file" }
    public let previewGroupID: UUID?
    public let previewKind: String?
    public let previewOwnerDeviceID: RemoteDeviceID?
    public let createdAt: Date?
    /// Raised when the host revises a collection in place as its source files change.
    /// Absent on older hosts and on content that has never changed.
    public let contentRevision: Int?

    public init(id: UUID, filename: String, byteCount: Int, url: URL? = nil,
                paneSessionName: String? = nil, browserOwnerDeviceID: RemoteDeviceID? = nil, controlEpoch: UInt64? = nil,
                previewKind: String? = nil, previewOwnerDeviceID: RemoteDeviceID? = nil, previewGroupID: UUID? = nil, createdAt: Date? = nil, contentRevision: Int? = nil) {
        self.id = id
        self.filename = filename
        self.byteCount = byteCount
        self.url = url
        self.paneSessionName = paneSessionName
        self.browserOwnerDeviceID = browserOwnerDeviceID
        self.controlEpoch = controlEpoch
        self.previewGroupID = previewGroupID
        self.previewKind = previewKind
        self.previewOwnerDeviceID = previewOwnerDeviceID
        self.createdAt = createdAt
        self.contentRevision = contentRevision
    }

    /// The same offer identity carrying newer bytes, so clients that already consumed
    /// this offer refresh it rather than treat it as a new request to open.
    public func revised(byteCount: Int, contentRevision: Int) -> RemoteOpenOffer {
        RemoteOpenOffer(id: id, filename: filename, byteCount: byteCount, url: url,
                        paneSessionName: paneSessionName, browserOwnerDeviceID: browserOwnerDeviceID, controlEpoch: controlEpoch,
                        previewKind: previewKind, previewOwnerDeviceID: previewOwnerDeviceID,
                        previewGroupID: previewGroupID, createdAt: createdAt, contentRevision: contentRevision)
    }
}

public enum RemoteOpenRequest: Codable, Sendable, Equatable {
    case list
    case read(id: UUID, offset: Int)
    case port(UInt16, host: String? = nil, session: String? = nil)
    case authenticate(URL)
    /// Sent while a page is still open, after the host refused one of its connections.
    /// Older hosts answer `malformed-request`.
    case keepPort(UInt16, host: String)
    /// The device couldn't open an offered link, so the host opens it itself.
    case openOnHost(id: UUID)
    /// Asks for access to every port of the worktree. `reusing` names an access that the page already has,
    /// and accepts the server that uses the port now. Older hosts answer `malformed-request`.
    case openPage(UInt16, host: String, reusing: UUID?)
    /// Asks why the host refused a connection, or confirms that it would accept one now.
    case checkPage(access: UUID, port: UInt16, host: String)
    case closePage(access: UUID)
}

public enum RemoteOpenResponse: Codable, Sendable, Equatable {
    case offers([RemoteOpenOffer])
    case chunk(Data)
    case url(URL)
    /// Indicates that the host checked the agent link scope and supports
    /// pinning a numeric listener for a Chrome launch.
    case agentPort(URL)
    case authentication(url: URL, callbackHost: String)
    case pageAccess(WorktreePageAccess)
}

/// A collection remains selectable independently of its originating pane or recipient.
public struct WorktreePreviewCollection: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let offers: [RemoteOpenOffer]
    public var title: String {
        let first = offers.first?.filename ?? "Preview"
        return offers.count > 1 ? "\(first) + \(offers.count - 1) more" : first
    }
    public var createdAt: Date? { offers.first?.createdAt }
    public var contentRevision: Int { offers.first?.contentRevision ?? 0 }
    public var menuTitle: String { Self.menuTitle(title, createdAt: createdAt) }

    public static func menuTitle(_ title: String, createdAt: Date?) -> String {
        guard let createdAt else { return title }
        let date: Date.FormatStyle.DateStyle = Calendar.current.isDateInToday(createdAt) ? .omitted : .abbreviated
        return title + " · " + createdAt.formatted(date: date, time: .shortened)
    }
}

public extension RemoteOpenOffer {
    static func previewCollections(in offers: [RemoteOpenOffer]) -> [WorktreePreviewCollection] {
        var order: [UUID] = []
        var groups: [UUID: [RemoteOpenOffer]] = [:]
        for offer in offers where offer.isNativePreview && offer.url == nil {
            let id = offer.previewGroupID ?? offer.id
            if groups[id] == nil { order.append(id) }
            groups[id, default: []].append(offer)
        }
        return order.reversed().map { WorktreePreviewCollection(id: $0, offers: groups[$0] ?? []) }
    }
}
