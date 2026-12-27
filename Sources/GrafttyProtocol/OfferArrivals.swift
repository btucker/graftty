import Foundation

/// A pane that this device controls on one host.
public struct ControlledPane: Hashable, Sendable {
    public let worktree: String
    public let session: String
    /// The device's current turn: `DisplayOwnershipSnapshot.epoch` while it controls the pane.
    public let epoch: UInt64

    public init(worktree: String, session: String, epoch: UInt64) {
        self.worktree = worktree
        self.session = session
        self.epoch = epoch
    }
}

extension RemoteOpenOffer {
    /// Whether a pane asked this device to open the offer.
    public func isAddressed(to device: RemoteDeviceID, from session: String) -> Bool {
        paneSessionName == session && browserOwnerDeviceID == device
    }

    /// The offer's link, if it's one a browser may open.
    public var browserLink: URL? {
        guard let url, ChromeTabAction.launchOffer(id: id, url: url.absoluteString).isValid else { return nil }
        return url
    }

    /// A name for the downloaded copy. The host's name can't leave its folder, hide it or disguise its type.
    public var downloadName: String {
        let disguising: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate]
        let last = filename.split(whereSeparator: { $0 == "/" || $0 == ":" || $0 == "\\" }).last.map(String.init) ?? ""
        let visible = String(String.UnicodeScalarView(last.unicodeScalars.filter { !disguising.contains($0.properties.generalCategory) }))
        let name = String(visible.trimmingCharacters(in: .whitespaces).drop { $0 == "." })
        guard !name.isEmpty else { return "Document" }
        // File systems limit a name to 255 bytes. Keep the extension, which decides the app that opens it.
        guard name.utf8.count > 200 else { return name }
        let suffix = name.lastIndex(of: ".").map { String(name[$0...]) } ?? ""
        let ending = suffix.utf8.count <= 32 ? suffix : ""
        var stem = String(name.dropLast(ending.count))
        while stem.utf8.count + ending.utf8.count > 200 { stem.removeLast() }
        return stem + ending
    }
}

/// How a device opens an offer that a pane addressed to it.
public enum OfferOpening: Equatable, Sendable {
    /// In the default browser.
    case publicPage(URL)
    /// Through the host, at exactly the address it offered.
    case hostPage(URL, BrowserDestination)
    /// In the default browser, after forwarding the return address the host approves.
    case signIn(URL)
    case unsupportedReturn(URL)
    /// Downloaded, then opened in the default app.
    case file

    public init?(_ offer: RemoteOpenOffer) {
        guard !offer.isNativePreview else { return nil }
        guard offer.url != nil else { self = .file; return }
        guard let url = offer.browserLink, let link = DeviceBrowserLink(url: url) else { return nil }
        switch link {
        case .publicPage: self = .publicPage(url)
        case .signIn: self = .signIn(url)
        case .unsupportedReturn: self = .unsupportedReturn(url)
        case .hostPage:
            guard let destination = BrowserDestination(url: url) else { return nil }
            self = .hostPage(url, destination)
        }
    }
}

/// @spec PORTS-5.77: The application shall track each offer addressed to this device in exactly one state: missed, opening, opened, failed or handled earlier.
public enum OfferArrivalState: Equatable, Sendable {
    /// It arrived outside this device's current turn at the pane, or the turn ended before it opened. It stays unopened.
    case missed
    case opening
    case opened
    /// Shown to the user, whose choice is the only way back to `opening`.
    case failed
    /// Dealt with before this launch.
    case handledEarlier
}

/// Decides which offers a device opens as they arrive, so each opens at most once.
public struct OfferArrivals: Sendable {
    /// Hosts forget an offer after 15 minutes. The extra minute covers a list already on its way.
    public static let lifetime: TimeInterval = 960
    public static let limit = 512
    /// An offer that may have waited longer than this would open as a surprise.
    public static let maximumWait: Duration = .seconds(60)

    private struct Entry: Sendable {
        var state: OfferArrivalState
        let seen: Date
    }
    private var entries: [UUID: Entry]

    /// `handled` comes from an earlier launch.
    public init(handled: [UUID: Date] = [:]) {
        entries = handled.mapValues { Entry(state: .handledEarlier, seen: $0) }
    }

    /// Every offer already dealt with and when it was first seen, to keep across launches.
    public var handled: [UUID: Date] { entries.mapValues(\.seen) }

    public func state(of id: UUID) -> OfferArrivalState? { entries[id]?.state }

    /// Records the offers that arrived and returns those to open now, each with its pane.
    ///
    /// An offer opens only during the turn that it was addressed to: the pane's epoch must equal the offer's.
    /// An offer from a later turn, or for a pane this device doesn't control, waits unrecorded. Regaining
    /// control starts a new turn, so by then the offer is from an earlier one and is missed.
    /// - Parameter waited: the longest that a new offer from a pane can have waited on its host.
    public mutating func receive(_ offers: [RemoteOpenOffer], for device: RemoteDeviceID, controlling panes: Set<ControlledPane>,
                                 waited: (ControlledPane) -> Duration, now: Date) -> [(offer: RemoteOpenOffer, pane: ControlledPane)] {
        prune(now: now)
        var opening: [(offer: RemoteOpenOffer, pane: ControlledPane)] = []
        for offer in offers where entries[offer.id] == nil && OfferOpening(offer) != nil {
            guard let pane = panes.first(where: { offer.isAddressed(to: device, from: $0.session) }) else { continue }
            let epoch = offer.controlEpoch ?? 0
            guard epoch <= pane.epoch else { continue }
            let opens = epoch == pane.epoch && offer.controlEpoch != nil && waited(pane) <= Self.maximumWait
            entries[offer.id] = Entry(state: opens ? .opening : .missed, seen: now)
            if opens { opening.append((offer, pane)) }
        }
        trim()
        return opening
    }

    public mutating func finish(_ id: UUID, as state: OfferArrivalState) {
        guard entries[id]?.state == .opening else { return }
        entries[id]?.state = state
    }

    /// Opens a failed offer again because the user asked. False if it isn't waiting for that.
    public mutating func reopen(_ id: UUID) -> Bool {
        guard entries[id]?.state == .failed else { return false }
        entries[id]?.state = .opening
        return true
    }

    private mutating func prune(now: Date) {
        entries = entries.filter { Self.isPending($0.value) || now.timeIntervalSince($0.value.seen) < Self.lifetime }
    }

    private mutating func trim() {
        guard entries.count > Self.limit else { return }
        let oldest = entries.filter { !Self.isPending($0.value) }.sorted { $0.value.seen < $1.value.seen }
        for (id, _) in oldest.prefix(entries.count - Self.limit) { entries[id] = nil }
    }

    private static func isPending(_ entry: Entry) -> Bool { entry.state == .opening || entry.state == .failed }
}

/// Why an offer didn't open on this device, and what the user can do about it.
public struct OfferFailure: LocalizedError, Equatable, Sendable {
    public enum Choice: Equatable, Sendable { case tryAgain, openOnHost, dismiss }

    public let message: String
    public let choices: [Choice]
    public var errorDescription: String? { message }

    /// `isLink` offers the host as another place to open it.
    public init(_ message: String, canRetry: Bool = true, isLink: Bool) {
        self.message = message
        choices = (canRetry ? [.tryAgain] : []) + (isLink ? [.openOnHost] : []) + [.dismiss]
    }
}

/// Wording for offers that a host asked this device to open.
extension BrowserPlace {
    public func couldNotOpen(_ offer: RemoteOpenOffer) -> String {
        offer.url == nil ? "Couldn’t open “\(offer.downloadName)” from \(host)" : "Couldn’t open a link from \(host)"
    }
    public func title(for choice: OfferFailure.Choice, in failure: OfferFailure) -> String {
        switch choice {
        case .tryAgain: "Try Again"
        case .openOnHost: openOn(host)
        case .dismiss: failure.choices.count == 1 ? "OK" : "Cancel"
        }
    }
    public var needsChrome: String { "\(device) needs Google Chrome to open this page. Install it in Applications and try again." }
    public var chromeFailed: String { "\(device) couldn’t open Google Chrome. Try again." }
    public var pageUnreachable: String {
        "\(device) couldn’t reach the page. Check that its server is running on \(host), which must allow port forwarding, and try again."
    }
    public var controlNeeded: String { "\(device) no longer controls the pane that opened this. Take control of it and try again." }
    public var downloadFailed: String { "The download from \(host) didn’t finish. Try again." }
    public static func refusedType(_ name: String) -> String {
        "Graftty doesn’t open apps, scripts or other files that can run code. “\(name)” wasn’t opened."
    }
}
