import Foundation
import GrafttyProtocol

/// What a platform supplies so that offers from its hosts open here.
@MainActor
public protocol OfferArrivalDevice: AnyObject {
    associatedtype Host: Hashable & Sendable
    associatedtype File

    /// The panes this device controls now, by directly connected host.
    func controlledPanes() -> [Host: Set<ControlledPane>]
    func place(for host: Host) -> BrowserPlace
    func send(_ request: WorktreeManagementRequest, to host: Host) async throws -> WorktreeManagementResponse

    func openInBrowser(_ url: URL) async throws
    /// Returns once the page has reached its server through the host.
    func openHostPage(_ url: URL, at destination: BrowserDestination, on host: Host) async throws
    /// Forwards the page's callback port to the host. Returns a function that stops doing so.
    func forwardSignIn(_ url: URL, callbackHost: String, to host: Host) async throws -> @MainActor () -> Void
    func download(_ offer: RemoteOpenOffer, read: @MainActor (Int) async throws -> Data) async throws -> File
    func open(_ file: File) async throws

    /// Shows why something didn't open and returns the user's choice.
    func show(_ failure: OfferFailure, title: String, place: BrowserPlace) async -> OfferFailure.Choice
}

/// Lists what hosts offer to this device while it controls their panes, and opens each offer once.
@MainActor
public final class OfferArrivalWatcher<Device: OfferArrivalDevice> {
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void
    /// How long to leave a worktree alone after its host answers a listing with an error.
    private static var retryDelay: Duration { .seconds(30) }
    private typealias Host = Device.Host

    private struct Worktree: Hashable {
        let host: Host
        let path: String
    }
    private struct Pane: Hashable {
        let host: Host
        let pane: ControlledPane
        var worktree: Worktree { Worktree(host: host, path: pane.worktree) }
    }
    private struct ControlLost: Error {}
    /// Why a worktree isn't listed for now.
    private enum Pause {
        /// The host doesn't list offers. Ask again when control of these panes changes.
        case unsupported(Set<ControlledPane>)
        case failed(retry: ContinuousClock.Instant)
    }
    /// An accepted offer that opens when others from its host have finished.
    private struct Waiting {
        let offer: RemoteOpenOffer
        let pane: Pane
        /// It would open as a surprise after this.
        let deadline: ContinuousClock.Instant
    }

    private weak var device: Device?
    private let deviceID: RemoteDeviceID
    private let sleep: Sleep
    private let clock: () -> ContinuousClock.Instant
    private let save: (Set<UUID>) -> Void
    private var arrivals: OfferArrivals<Device.Host>
    private var polls: [Device.Host: Task<Void, Never>] = [:]
    /// When this device first knew of its turn at each pane.
    private var controlled: [Pane: ContinuousClock.Instant] = [:]
    /// When the last successful listing began. A later offer is newer than that.
    private var listed: [Worktree: ContinuousClock.Instant] = [:]
    private var paused: [Worktree: Pause] = [:]
    private var waiting: [Device.Host: [Waiting]] = [:]
    /// How many offers each host is opening.
    private var opening: [Device.Host: Int] = [:]
    /// Failures appear one at a time.
    private var lastAlert: Task<Void, Never>?

    /// `handled` and `save` keep the offers already dealt with across launches.
    public init(device: Device, deviceID: RemoteDeviceID, handled: Set<UUID> = [], save: @escaping (Set<UUID>) -> Void = { _ in },
                sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0)) },
                clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.device = device
        self.deviceID = deviceID
        self.save = save
        self.sleep = sleep
        self.clock = clock
        arrivals = OfferArrivals(handled: handled, now: clock())
    }

    public func state(of id: UUID) -> OfferArrivalState? { arrivals.state(of: id) }

    /// Call when this device gains or loses control of a pane.
    public func controlChanged() {
        guard let device else { return }
        let panes = Set(device.controlledPanes().flatMap { host, panes in panes.map { Pane(host: host, pane: $0) } })
        let now = clock()
        controlled = controlled.filter { panes.contains($0.key) }
        for pane in panes where controlled[pane] == nil { controlled[pane] = now }
        let worktrees = Set(panes.map(\.worktree))
        listed = listed.filter { worktrees.contains($0.key) }
        paused = paused.filter { worktrees.contains($0.key) }
        for host in Set(panes.map(\.host)) where polls[host] == nil {
            polls[host] = Task { [weak self] in await Self.poll(host, for: { self }) }
        }
    }

    /// One listing at a time per host. Ends when this device controls nothing there.
    private static func poll(_ host: Device.Host, for watcher: () -> OfferArrivalWatcher?) async {
        while !Task.isCancelled {
            guard let worktrees = watcher()?.worktreesToList(on: host) else { return }
            for path in worktrees {
                await watcher()?.list(Worktree(host: host, path: path))
            }
            guard let sleep = watcher()?.sleep else { return }
            do { try await sleep(ResourceOfferPolls.interval) } catch { return }
        }
    }

    private func worktreesToList(on host: Device.Host) -> [String]? {
        controlChanged()
        let paths = Set(controlled.keys.filter { $0.host == host }.map(\.pane.worktree)).sorted()
        openWaiting(from: host)
        guard !paths.isEmpty else { polls[host] = nil; return nil }
        return paths
    }

    private func panes(in worktree: Worktree) -> Set<ControlledPane> {
        Set(controlled.keys.filter { $0.worktree == worktree }.map(\.pane))
    }

    private func list(_ worktree: Worktree) async {
        controlChanged()
        let before = panes(in: worktree)
        guard let device, !before.isEmpty else { return }
        let started = clock()
        switch paused[worktree] {
        case .unsupported(before): return
        case .failed(let retry) where started < retry: return
        default: paused[worktree] = nil
        }
        guard let reply = try? await device.send(.openResource(worktreeID: worktree.path, request: .list), to: worktree.host) else { return }
        // Control may have changed while the host replied.
        controlChanged()
        let offers: [RemoteOpenOffer]
        switch reply {
        case .openResource(.offers(let listed)): offers = listed
        case .error(code: "unsupported", _, _, _): paused[worktree] = .unsupported(before); return
        case .error: paused[worktree] = .failed(retry: clock() + Self.retryDelay); return
        default: return
        }
        let previous = listed[worktree]
        let panes = panes(in: worktree)
        guard !panes.isEmpty else { return }
        listed[worktree] = started
        let now = clock()
        func waited(_ pane: ControlledPane) -> Duration {
            let since = controlled[Pane(host: worktree.host, pane: pane)] ?? now
            return max(previous ?? since, since).duration(to: now)
        }
        let receipt = arrivals.receive(offers, from: worktree.host, for: deviceID, controlling: panes, waited: waited, now: now)
        // Save first: an offer that is about to open must not open again after a crash.
        save(arrivals.handled)
        let place = device.place(for: worktree.host)
        for (offer, pane) in receipt.late {
            present(OfferFailure(place.arrivedLate, isLink: offer.url != nil), for: offer, from: Pane(host: worktree.host, pane: pane), place: place)
        }
        if let refusal = receipt.refused { alert(OfferFailure(refused: place.refused(refusal)), title: place.tooManyTitle, place: place) }
        waiting[worktree.host, default: []] += receipt.opening.map { offer, pane in
            Waiting(offer: offer, pane: Pane(host: worktree.host, pane: pane), deadline: now + OfferArrivalLimits.maximumWait - waited(pane))
        }
        openWaiting(from: worktree.host)
    }

    /// Opens as many accepted offers as the host may open at once, and asks about those that waited too long.
    private func openWaiting(from host: Device.Host) {
        guard let device, var queue = waiting.removeValue(forKey: host) else { return }
        let now = clock(), place = device.place(for: host)
        queue.removeAll { next in
            let isLate = next.deadline < now
            guard isLate || controlled[next.pane] == nil else { return false }
            if controlled[next.pane] == nil { arrivals.finish(next.offer.id, as: .missed) }
            else { fail(next.offer, from: next.pane, with: OfferFailure(place.arrivedLate, isLink: next.offer.url != nil), place: place) }
            return true
        }
        let started = queue.prefix(max(0, OfferArrivalLimits.opening - opening[host, default: 0]))
        opening[host, default: 0] += started.count
        for next in started {
            Task {
                await self.open(next.offer, from: next.pane, choice: nil)
                self.opening[host, default: 1] -= 1
                self.openWaiting(from: host)
            }
        }
        waiting[host] = Array(queue.dropFirst(started.count))
    }

    /// `choice` is nil when an offer opens on arrival, which needs the same turn at its pane throughout.
    private func open(_ offer: RemoteOpenOffer, from pane: Pane, choice: OfferFailure.Choice?) async {
        guard let device else { return }
        let place = device.place(for: pane.host)
        do {
            if choice == .openOnHost { try await openOnHost(offer, from: pane, device: device) }
            else { try await openHere(offer, from: pane, choice: choice, place: place, device: device) }
            arrivals.finish(offer.id, as: .opened)
        } catch {
            guard !(error is ControlLost), choice != nil || controls(pane, choice: nil) else {
                arrivals.finish(offer.id, as: .missed)
                return
            }
            let isLink = offer.url != nil
            let failure = error as? OfferFailure
                ?? OfferFailure(isLink ? place.pageUnreachable : place.downloadFailed, isLink: isLink)
            fail(offer, from: pane, with: failure, place: place)
        }
    }

    private func fail(_ offer: RemoteOpenOffer, from pane: Pane, with failure: OfferFailure, place: BrowserPlace) {
        arrivals.finish(offer.id, as: .failed)
        present(failure, for: offer, from: pane, place: place)
    }

    private func controls(_ pane: Pane, choice: OfferFailure.Choice?) -> Bool {
        controlChanged()
        if choice == nil { return controlled[pane] != nil }
        return controlled.keys.contains { $0.worktree == pane.worktree && $0.pane.session == pane.pane.session }
    }

    /// Losing control silently stops an arrival, but answers a user who asked to try again.
    private func requireControl(_ pane: Pane, of offer: RemoteOpenOffer, choice: OfferFailure.Choice?, place: BrowserPlace) throws {
        guard !controls(pane, choice: choice) else { return }
        guard choice != nil else { throw ControlLost() }
        throw OfferFailure(place.controlNeeded, isLink: offer.url != nil)
    }

    private func openHere(_ offer: RemoteOpenOffer, from pane: Pane, choice: OfferFailure.Choice?, place: BrowserPlace,
                          device: Device) async throws {
        let host = pane.host, worktree = pane.pane.worktree
        func requireControl() throws { try self.requireControl(pane, of: offer, choice: choice, place: place) }
        try requireControl()
        switch OfferOpening(offer) {
        case .publicPage(let url):
            try await device.openInBrowser(url)
        case let .hostPage(url, destination):
            try await device.openHostPage(url, at: destination, on: host)
        case .unsupportedReturn:
            throw OfferFailure(place.unsupportedReturn, canRetry: false, isLink: true)
        case .signIn(let url):
            let preview: WorktreePortClient.AuthenticationPreview
            do {
                preview = try await WorktreePortClient.authenticate(url, in: worktree) { try await device.send($0, to: host) }
            } catch let failure as WorktreePortClient.Failure { throw OfferFailure(fromHost: failure.message, isLink: true) }
            let stop = try await device.forwardSignIn(preview.url, callbackHost: preview.callbackHost, to: host)
            do {
                try requireControl()
                try await device.openInBrowser(preview.url)
            } catch { stop(); throw error }
        case .file:
            let file = try await device.download(offer) { offset in
                try requireControl()
                switch try await device.send(.openResource(worktreeID: worktree, request: .read(id: offer.id, offset: offset)), to: host) {
                case .openResource(.chunk(let bytes)): return bytes
                case .error(_, let message, _, _): throw OfferFailure(fromHost: message, isLink: false)
                default: throw OfferFailure(place.downloadFailed, isLink: false)
                }
            }
            try requireControl()
            try await device.open(file)
        case nil:
            throw OfferFailure(place.pageUnreachable, canRetry: false, isLink: false)
        }
    }

    private func openOnHost(_ offer: RemoteOpenOffer, from pane: Pane, device: Device) async throws {
        let place = device.place(for: pane.host)
        try requireControl(pane, of: offer, choice: .openOnHost, place: place)
        let reply: WorktreeManagementResponse
        do {
            reply = try await device.send(.openResource(worktreeID: pane.pane.worktree, request: .openOnHost(id: offer.id)), to: pane.host)
        } catch { throw OfferFailure(place.hostDisconnected, isLink: true) }
        switch reply {
        case .ok: return
        case .error(_, let message, _, _): throw OfferFailure(fromHost: message, isLink: true)
        default: throw OfferFailure(place.hostNeedsUpdate, isLink: true)
        }
    }

    private func present(_ failure: OfferFailure, for offer: RemoteOpenOffer, from pane: Pane, place: BrowserPlace) {
        alert(failure, title: place.couldNotOpen(offer), place: place) { [weak self] choice in
            guard let self else { return }
            guard choice != .dismiss else { arrivals.dismiss(offer.id); return }
            guard arrivals.reopen(offer.id) else { return }
            Task { await self.open(offer, from: pane, choice: choice) }
        }
    }

    private func alert(_ failure: OfferFailure, title: String, place: BrowserPlace,
                       then act: @escaping @MainActor (OfferFailure.Choice) -> Void = { _ in }) {
        let previous = lastAlert
        lastAlert = Task { [weak self] in
            await previous?.value
            if let choice = await self?.device?.show(failure, title: title, place: place) { act(choice) }
        }
    }
}
