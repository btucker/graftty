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
        case .unopenable: return nil
        case .hostPage:
            guard let destination = BrowserDestination(url: url) else { return nil }
            self = .hostPage(url, destination)
        }
    }
}

/// @spec PORTS-5.77: The application shall track each offer addressed to this device in exactly one state: missed, refused, opening, opened, failed or handled earlier.
public enum OfferArrivalState: Equatable, Sendable {
    /// It arrived outside this device's current turn at the pane, the turn ended before it opened, or the user
    /// dismissed its failure. It stays unopened.
    case missed
    /// Its host offered more than this device accepts. It stays unopened.
    case refused
    case opening
    case opened
    /// Shown to the user, whose choice is the only way back to `opening`.
    case failed
    /// Dealt with before this launch.
    case handledEarlier
}

/// How much one host can make this device open. An honest host stores at most 20 links or files at a time.
public enum OfferArrivalLimits {
    public static let perListing = 10
    public static let perHost = 20
    /// The time in which a host can have `perHost` offers accepted, and in which one message covers all it had refused.
    public static let window: Duration = .seconds(300)
    /// Offers from one host that open at the same time. Others wait their turn.
    public static let opening = 4
    /// Offers remembered for each host.
    public static let remembered = 512
    /// Hosts forget an offer after 15 minutes. The extra minute covers a list already on its way.
    public static let lifetime: Duration = .seconds(960)
    /// An offer that may have waited longer than this would open as a surprise.
    public static let maximumWait: Duration = .seconds(60)
}

/// How many offers from a host won't open, and why.
public enum OfferRefusal: Equatable, Sendable {
    /// More arrived than this device opens at once or in a few minutes.
    case tooMany(Int)
    /// The host offered more than this device can remember, so nothing new from it opens for a while.
    case blocked(Int)
}

/// Decides which offers a device opens as they arrive, so each opens at most once.
public struct OfferArrivals<Host: Hashable & Sendable>: Sendable {
    public typealias Arrival = (offer: RemoteOpenOffer, pane: ControlledPane)

    /// What to do about the new offers in a listing.
    public struct Receipt {
        public var opening: [Arrival] = []
        /// They may have waited too long to open without asking.
        public var late: [Arrival] = []
        /// The refused offers to report. `nil` if there are none, or a recent message covers them.
        public var refused: OfferRefusal?
    }

    private struct Entry: Sendable {
        var state: OfferArrivalState
        /// `nil` for an offer handled in an earlier launch, until its host lists it again.
        var host: Host?
        var listed: ContinuousClock.Instant
    }
    /// What one host has been allowed lately.
    private struct Allowance: Sendable {
        var accepted: [ContinuousClock.Instant] = []
        var announced: ContinuousClock.Instant?
        /// When the host last listed an offer that there was no room to remember. It could look new later, so
        /// nothing new from the host opens until it has had time to forget that offer.
        var overflowed: ContinuousClock.Instant?
    }
    private var entries: [UUID: Entry]
    private var allowances: [Host: Allowance] = [:]

    /// `handled` comes from an earlier launch.
    public init(handled: Set<UUID> = [], now: ContinuousClock.Instant) {
        entries = Dictionary(uniqueKeysWithValues: handled.map { ($0, Entry(state: .handledEarlier, host: nil, listed: now)) })
    }

    /// Every offer already dealt with, to keep across launches.
    public var handled: Set<UUID> { Set(entries.keys) }

    public func state(of id: UUID) -> OfferArrivalState? { entries[id]?.state }

    /// Records the offers that arrived and returns those to open now or ask about, each with its pane.
    ///
    /// An offer opens only during the turn that it was addressed to: the pane's epoch must equal the offer's.
    /// An offer from a later turn, or for a pane this device doesn't control, waits unrecorded. Regaining
    /// control starts a new turn, so by then the offer is from an earlier one and is missed.
    /// - Parameter waited: the longest that a new offer from a pane can have waited on its host.
    /// - Parameter now: from a clock that nobody can set, so that a listed offer never becomes new again.
    public mutating func receive(_ offers: [RemoteOpenOffer], from host: Host, for device: RemoteDeviceID,
                                 controlling panes: Set<ControlledPane>, waited: (ControlledPane) -> Duration,
                                 now: ContinuousClock.Instant) -> Receipt {
        for offer in offers {
            guard var entry = entries[offer.id] else { continue }
            entry.listed = now
            entry.host = entry.host ?? host
            entries[offer.id] = entry
        }
        entries = entries.filter { Self.isPending($0.value) || $0.value.listed.duration(to: now) < OfferArrivalLimits.lifetime }
        var allowance = allowances[host] ?? Allowance()
        allowance.accepted.removeAll { $0.duration(to: now) >= OfferArrivalLimits.window }
        if let overflowed = allowance.overflowed, overflowed.duration(to: now) >= OfferArrivalLimits.lifetime { allowance.overflowed = nil }

        let wasBlocked = allowance.overflowed != nil
        var remembered = entries.values.count { $0.host == host }
        var receipt = Receipt()
        var accepted = 0, refused = 0
        for offer in offers where entries[offer.id] == nil && OfferOpening(offer) != nil {
            guard let pane = panes.first(where: { offer.isAddressed(to: device, from: $0.session) }) else { continue }
            let epoch = offer.controlEpoch ?? 0
            guard epoch <= pane.epoch else { continue }
            let isCurrent = epoch == pane.epoch && offer.controlEpoch != nil
            guard remembered < OfferArrivalLimits.remembered else {
                // An offer from an earlier turn never opens, even if it looks new later.
                guard isCurrent else { continue }
                allowance.overflowed = now
                // It stays listed, so report it only when the block begins.
                if !wasBlocked { refused += 1 }
                continue
            }
            let state: OfferArrivalState
            if !isCurrent {
                state = .missed
            } else if allowance.overflowed != nil || accepted >= OfferArrivalLimits.perListing
                        || allowance.accepted.count >= OfferArrivalLimits.perHost {
                state = .refused
                refused += 1
            } else {
                accepted += 1
                allowance.accepted.append(now)
                if waited(pane) <= OfferArrivalLimits.maximumWait {
                    state = .opening
                    receipt.opening.append((offer, pane))
                } else {
                    state = .failed
                    receipt.late.append((offer, pane))
                }
            }
            entries[offer.id] = Entry(state: state, host: host, listed: now)
            remembered += 1
        }
        let isBlocked = allowance.overflowed != nil
        let recentlyAnnounced = allowance.announced.map { $0.duration(to: now) < OfferArrivalLimits.window } ?? false
        // A block needs its own message, because running graftty open again won't help.
        if refused > 0, !recentlyAnnounced || (isBlocked && !wasBlocked) {
            allowance.announced = now
            receipt.refused = isBlocked ? .blocked(refused) : .tooMany(refused)
        }
        allowances[host] = allowance
        return receipt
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

    /// The user chose to leave a failed offer unopened.
    public mutating func dismiss(_ id: UUID) {
        guard entries[id]?.state == .failed else { return }
        entries[id]?.state = .missed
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

    /// Offers were refused, so there is nothing to retry.
    public init(refused message: String) { self.init(message, canRetry: false, isLink: false) }

    /// What a host said went wrong.
    public init(fromHost text: String, isLink: Bool) { self.init(Self.hostText(text), isLink: isLink) }

    public static func hostText(_ text: String) -> String {
        let hidden: Set<Unicode.GeneralCategory> = [.format, .privateUse, .surrogate]
        let breaks: Set<Unicode.GeneralCategory> = [.lineSeparator, .paragraphSeparator]
        // Read only what could be shown. A host can send megabytes.
        let scalars = text.unicodeScalars.prefix(4 * hostTextLimit).compactMap { scalar -> Unicode.Scalar? in
            let category = scalar.properties.generalCategory
            if hidden.contains(category) { return nil }
            if scalar == "\n" || scalar == "\t" || breaks.contains(category) { return " " }
            return category == .control ? nil : scalar
        }
        let line = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        return line.count > hostTextLimit ? line.prefix(hostTextLimit - 1) + "…" : line
    }
    private static let hostTextLimit = 200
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
    public var arrivedLate: String { "It arrived more than a minute ago, so \(device) didn’t open it without asking." }
    public var tooManyTitle: String { "Too many links and files from \(host)" }
    public func refused(_ refusal: OfferRefusal) -> String {
        switch refusal {
        case .tooMany(let count):
            "\(device) didn’t open \(count) of them. It opens up to \(OfferArrivalLimits.perHost) every 5 minutes from \(host), and up to \(OfferArrivalLimits.perListing) that arrive together. Run graftty open again for any you still need."
        case .blocked(let count):
            "\(device) didn’t open \(count) of them. \(host) offered more than \(device) can keep track of, so nothing new from it opens here until about 16 minutes after that stops. Until then, running graftty open again won’t help."
        }
    }
    public var signInCancelled: String { "The sign-in was cancelled before \(device) could open it. Try again." }
    public func addressMissing(_ host: String) -> String { "\(device) can’t open pages at \(host)." }
    public func portInUse(_ port: Int) -> String {
        "\(device) couldn’t use port \(port). Close anything using that port and try again."
    }
    public func portReserved(_ port: Int) -> String { "\(device) doesn’t let apps use port \(port)." }
    public func portHeld(_ port: Int) -> String {
        "Port \(port) is already in use by a page or sign-in from another host, or to another address. Close it and try again."
    }
    public func portFailed(_ port: Int, reason: String) -> String { "\(device) couldn’t use port \(port): \(reason)" }
    public var downloadFailed: String { "The download from \(host) didn’t finish. Try again." }
    public static func refusedType(_ name: String) -> String {
        "Graftty doesn’t open apps, scripts or other files that can run code. “\(name)” wasn’t opened."
    }
}
