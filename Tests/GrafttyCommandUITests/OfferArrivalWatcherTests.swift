import Foundation
@testable import GrafttyCommandUI
import GrafttyProtocol
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct OfferArrivalWatcherTests {
    private static let laptop = RemoteDeviceID(value: "laptop")
    private static let pane = ControlledPane(worktree: "/repo", session: "pane", epoch: 1)
    private static let signIn = "https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcallback"

    private static func offer(_ url: String?, epoch: UInt64 = 1, bytes: Int = 0) -> RemoteOpenOffer {
        RemoteOpenOffer(id: UUID(), filename: "report.pdf", byteCount: bytes, url: url.flatMap(URL.init(string:)), paneSessionName: "pane",
                        browserOwnerDeviceID: laptop, controlEpoch: epoch)
    }

    @MainActor
    private final class Device: OfferArrivalDevice {
        var panes: [String: Set<ControlledPane>] = [:]
        var offers: [RemoteOpenOffer] = []
        var requests: [(host: String, request: WorktreeManagementRequest)] = []
        /// What happened, in order.
        var events: [String] = []
        var failures: [OfferFailure] = []
        var choices: [OfferFailure.Choice] = []
        var hold: [String: CheckedContinuation<Void, Never>] = [:]
        var held: Set<String> = []
        var broken: Set<String> = []
        var openError: OfferFailure?
        var onForward: () -> Void = {}
        var onRead: () -> Void = {}
        var onShow: () -> Void = {}
        var hostReply = WorktreeManagementResponse.ok
        var listReply: WorktreeManagementResponse?
        var titles: [String] = []
        var holdOpens = false
        var openHolds: [CheckedContinuation<Void, Never>] = []
        var alertsShown = 0, mostAlertsShown = 0

        func lists(_ host: String = "mini") -> Int {
            requests.filter { if case .openResource(_, .list) = $0.request { $0.host == host } else { false } }.count
        }

        func controlledPanes() -> [String: Set<ControlledPane>] { panes }
        func place(for host: String) -> BrowserPlace { BrowserPlace(device: "This Mac", host: host) }
        func send(_ request: WorktreeManagementRequest, to host: String) async throws -> WorktreeManagementResponse {
            requests.append((host, request))
            if held.contains(host) { await withCheckedContinuation { hold[host] = $0 } }
            if broken.contains(host) { throw URLError(.networkConnectionLost) }
            guard case .openResource(_, let resource) = request else { return .ok }
            switch resource {
            case .list: return listReply ?? .openResource(.offers(offers))
            case .read(_, let offset): onRead(); return .openResource(.chunk(Data([UInt8(offset)])))
            case .authenticate(let url): return .openResource(.authentication(url: url, callbackHost: "127.0.0.1"))
            case .openOnHost: events.append("host"); return hostReply
            case .port, .keepPort, .openPage, .checkPage, .closePage: return .ok
            }
        }
        private func effect(_ event: String) throws {
            events.append(event)
            if let openError { throw openError }
        }
        func openInBrowser(_ url: URL) async throws {
            try effect("browser \(url.absoluteString)")
            if holdOpens { await withCheckedContinuation { openHolds.append($0) } }
        }
        func openHostPage(_ url: URL, at destination: BrowserDestination, on host: String) async throws {
            try effect("page \(url.absoluteString) \(destination.host):\(destination.port) \(host)")
        }
        func forwardSignIn(_ url: URL, callbackHost: String, to host: String) async throws -> @MainActor () -> Void {
            events.append("forward \(callbackHost) \(host)")
            onForward()
            return { self.events.append("stop") }
        }
        func download(_ offer: RemoteOpenOffer, read: @MainActor (Int) async throws -> Data) async throws -> Data {
            var bytes = Data()
            while bytes.count < offer.byteCount { bytes.append(try await read(bytes.count)) }
            return bytes
        }
        func open(_ file: Data) async throws { try effect("file \(file.count)") }
        func show(_ failure: OfferFailure, title: String, place: BrowserPlace) async -> OfferFailure.Choice {
            failures.append(failure)
            titles.append(title)
            onShow()
            alertsShown += 1
            mostAlertsShown = max(mostAlertsShown, alertsShown)
            await Task.yield()
            alertsShown -= 1
            return choices.isEmpty ? .dismiss : choices.removeFirst()
        }
    }

    @MainActor
    private final class Clock {
        var now = ContinuousClock.now
        private var sleepers: [CheckedContinuation<Void, Never>] = []
        var sleeping: Int { sleepers.count }
        private(set) var intervals: [TimeInterval] = []
        nonisolated var sleep: @Sendable (TimeInterval) async throws -> Void { { await self.wait($0) } }
        private func wait(_ interval: TimeInterval) async {
            intervals.append(interval)
            await withCheckedContinuation { sleepers.append($0) }
        }
        func advance(_ seconds: Int = 3) {
            now += .seconds(seconds)
            let waiting = sleepers
            sleepers = []
            waiting.forEach { $0.resume() }
        }
    }

    private let device = Device()
    private let clock = Clock()

    private func watcher(handled: Set<UUID> = [], save: @escaping (Set<UUID>) -> Void = { _ in }) -> OfferArrivalWatcher<Device> {
        let clock = clock
        return OfferArrivalWatcher(device: device, deviceID: Self.laptop, handled: handled, save: save, sleep: clock.sleep, clock: { clock.now })
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Condition not met in time")
    }

    /// Lists once more and lets everything that follows settle.
    private func poll(_ host: String = "mini") async throws {
        let count = device.lists(host)
        try await waitUntil { clock.sleeping > 0 }
        clock.advance()
        try await waitUntil { device.lists(host) > count && clock.sleeping > 0 }
        try await Task.sleep(for: .milliseconds(20))
    }

    @Test("@spec PORTS-5.84: While this device controls a pane on a directly connected host, the application shall list that worktree's offers every 3 seconds, one listing at a time per host; when it controls no pane there, the application shall send no listings.")
    func pollsOnlyControlledWorktrees() async throws {
        let watcher = watcher()
        watcher.controlChanged()
        try await Task.sleep(for: .milliseconds(20))
        #expect(device.requests.isEmpty)

        device.panes = ["mini": [Self.pane, .init(worktree: "/repo", session: "second", epoch: 1)]]
        for _ in 0..<5 { watcher.controlChanged() }
        try await waitUntil { clock.sleeping == 1 }
        #expect(device.lists() == 1)
        try await poll()
        #expect(device.lists() == 2)
        #expect(clock.intervals == [3, 3])

        // A listing that never returns doesn't start another.
        device.held = ["mini"]
        clock.advance()
        try await waitUntil { device.hold["mini"] != nil }
        for _ in 0..<5 { watcher.controlChanged(); clock.advance() }
        try await Task.sleep(for: .milliseconds(20))
        #expect(device.lists() == 3)
        device.held = []
        device.hold["mini"]?.resume()
        try await waitUntil { clock.sleeping == 1 }

        device.panes = [:]
        watcher.controlChanged()
        clock.advance()
        try await Task.sleep(for: .milliseconds(20))
        #expect(device.lists() == 3)
        #expect(clock.sleeping == 0)
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { device.lists() == 4 }
    }

    @Test("@spec PORTS-5.85: If one host is slow or fails to list its offers, then the application shall keep opening offers from other hosts.")
    func slowHostDoesNotBlockOthers() async throws {
        let watcher = watcher()
        device.held = ["slow"]
        device.broken = ["broken"]
        device.panes = ["slow": [Self.pane], "broken": [Self.pane], "mini": [Self.pane]]
        let offer = Self.offer("https://example.com/")
        device.offers = [offer]
        watcher.controlChanged()
        try await waitUntil { watcher.state(of: offer.id) == .opened }
        try await poll()
        #expect(device.lists("slow") == 1)
        #expect(device.lists("broken") == 2)
        #expect(device.events == ["browser https://example.com/"])
        #expect(device.failures.isEmpty)
        device.hold["slow"]?.resume()
    }

    @Test("@spec PORTS-5.86: When an offer opens, the application shall save that it was dealt with before opening it, so that neither a later listing nor a relaunch opens it again.")
    func opensOnceAcrossRelaunch() async throws {
        var saved: Set<UUID> = []
        let device = device
        let first = watcher(save: { saved = $0; device.events.append("saved") })
        let offer = Self.offer("http://localhost:3000/docs?x=1#top")
        device.offers = [offer]
        device.panes = ["mini": [Self.pane]]
        first.controlChanged()
        try await waitUntil { first.state(of: offer.id) == .opened }
        #expect(device.events == ["saved", "page http://localhost:3000/docs?x=1#top localhost:3000 mini"])
        try await poll()
        #expect(saved.contains(offer.id))

        device.events = []
        let second = watcher(handled: saved)
        second.controlChanged()
        let count = device.lists()
        try await waitUntil { device.lists() > count }
        try await Task.sleep(for: .milliseconds(20))
        #expect(second.state(of: offer.id) == .handledEarlier)
        #expect(!device.events.contains { $0.hasPrefix("page") })
    }

    @Test func offersThatWaitedTooLongAskFirst() async throws {
        let watcher = watcher()
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { clock.sleeping == 1 }
        let late = Self.offer("https://example.com/late")
        device.offers = [late]
        clock.advance(120)
        try await waitUntil { device.failures.count == 1 }
        #expect(device.events.isEmpty)
        #expect(device.failures.first?.message == device.place(for: "mini").arrivedLate)
        #expect(device.failures.first?.choices == [.tryAgain, .openOnHost, .dismiss])
        try await waitUntil { clock.sleeping == 1 }
        let next = Self.offer("https://example.com/next")
        device.offers = [late, next]
        try await poll()
        #expect(device.events == ["browser https://example.com/next"])
    }

    @Test("@spec PORTS-5.101: If a host answers a listing with an error, then the application shall ask again after 30 seconds, except that it shall not ask a host that doesn't support listing again until its control there changes.")
    func listingErrorsAreRetried() async throws {
        let watcher = watcher()
        device.panes = ["mini": [Self.pane]]
        device.listReply = .error(code: "busy", message: "Busy", forceAllowed: false, shortStatus: nil)
        watcher.controlChanged()
        func advance(_ seconds: Int) async throws {
            for _ in 0..<(seconds / 3) {
                try await waitUntil { clock.sleeping == 1 }
                clock.advance()
            }
            try await waitUntil { clock.sleeping == 1 }
        }
        try await advance(27)
        #expect(device.lists() == 1)
        let offer = Self.offer("https://example.com/")
        device.listReply = nil
        device.offers = [offer]
        try await advance(6)
        #expect(device.lists() >= 2)
        try await waitUntil { watcher.state(of: offer.id) == .opened }

        device.listReply = .error(code: "unsupported", message: "Unsupported", forceAllowed: false, shortStatus: nil)
        try await advance(3)
        let count = device.lists()
        try await advance(120)
        #expect(device.lists() == count)
        device.panes = ["mini": [ControlledPane(worktree: "/repo", session: "pane", epoch: 2)]]
        try await advance(3)
        #expect(device.lists() == count + 1)
    }

    @Test("@spec PORTS-5.102: The application shall open at most 4 offers from one host at the same time, and shall ask first about an offer that waited longer than a minute for its turn.")
    func opensAFewAtATime() async throws {
        let watcher = watcher()
        let device = device
        device.holdOpens = true
        let offers = (0..<7).map { Self.offer("https://example.com/\($0)") }
        device.offers = offers
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await poll()
        #expect(device.events.count == 4)
        device.openHolds.removeFirst().resume()
        try await waitUntil { device.events.count == 5 }
        #expect(device.failures.isEmpty)
        try await waitUntil { clock.sleeping == 1 }
        clock.advance(90)
        try await waitUntil { device.failures.count == 2 }
        #expect(device.failures.allSatisfy { $0.message == device.place(for: "mini").arrivedLate })
        #expect(device.events.count == 5)
        device.holdOpens = false
        device.openHolds.forEach { $0.resume() }
    }

    @Test func refusedOffersShareOneMessage() async throws {
        let watcher = watcher()
        device.offers = (0..<30).map { Self.offer("https://example.com/\($0)") }
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { device.events.count == 10 }
        for _ in 0..<3 { try await poll() }
        #expect(device.events.count == 10)
        #expect(device.titles == [device.place(for: "mini").tooManyTitle])
        #expect(device.failures.first?.message == device.place(for: "mini").refused(.tooMany(20)))
        #expect(device.failures.first?.choices == [.dismiss])
    }

    @Test func hostErrorsAreShortened() async throws {
        let watcher = watcher()
        let offer = Self.offer("https://example.com/")
        device.openError = OfferFailure("Broken", isLink: true)
        device.choices = [.openOnHost]
        device.hostReply = .error(code: "x", message: String(repeating: "x", count: 9000), forceAllowed: false, shortStatus: nil)
        device.offers = [offer]
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { device.failures.count == 2 }
        #expect(device.failures.last?.message.count == 200)
    }

    @Test("@spec PORTS-5.87: When a sign-in link arrives, the application shall have the host approve its return address, forward that address, and only then open the link in the default browser.")
    func signInForwardsBeforeOpening() async throws {
        let watcher = watcher()
        let offer = Self.offer(Self.signIn)
        device.offers = [offer]
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { watcher.state(of: offer.id) == .opened }
        #expect(device.events == ["forward 127.0.0.1 mini", "browser \(Self.signIn)"])
    }

    @Test("@spec PORTS-5.88: If this device's turn at a pane ends while an offer from it is opening, then the application shall stop, close any port it forwarded, and neither open the offer nor show an error.")
    func lostControlStopsAnOpening() async throws {
        let watcher = watcher()
        let device = device
        let signIn = Self.offer(Self.signIn), file = Self.offer(nil, bytes: 3)
        for (offer, events) in [(signIn, ["forward 127.0.0.1 mini", "stop"]), (file, [])] {
            device.events = []
            device.offers = [offer]
            device.panes = ["mini": [Self.pane]]
            // The pane is regained in a new turn, which is still not the offer's.
            let regained = ControlledPane(worktree: "/repo", session: "pane", epoch: 2)
            device.onForward = { device.panes = ["mini": [regained]] }
            device.onRead = device.onForward
            watcher.controlChanged()
            try await waitUntil {
                if clock.sleeping > 0 { clock.advance() }
                return watcher.state(of: offer.id) == .missed
            }
            #expect(device.events == events)
        }
        #expect(device.failures.isEmpty)
    }

    @Test("@spec PORTS-5.89: If an offer can't open, then the application shall show why once, one failure at a time, and shall open the offer again only when the user chooses Try Again or, for a link, chooses to open it on the host.")
    func failuresWaitForTheUser() async throws {
        let watcher = watcher()
        device.openError = OfferFailure("Broken", isLink: true)
        let offers = [Self.offer("https://example.com/1"), Self.offer("https://example.com/2")]
        device.offers = offers
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { device.failures.count == 2 }
        try await poll()
        try await poll()
        #expect(device.failures.count == 2)
        #expect(device.events.count == 2)
        #expect(device.mostAlertsShown == 1)
        #expect(device.failures[0].choices == [.tryAgain, .openOnHost, .dismiss])
        #expect(offers.allSatisfy { watcher.state(of: $0.id) == .missed })

        device.events = []
        device.choices = [.tryAgain, .openOnHost]
        let third = Self.offer("https://example.com/3")
        device.offers = [third]
        try await poll()
        try await waitUntil { watcher.state(of: third.id) == .opened }
        #expect(device.events == ["browser https://example.com/3", "browser https://example.com/3", "host"])
    }

    @Test("@spec PORTS-5.90: If the user asks to open a failed offer again after this device lost control of its pane, then the application shall ask them to take control instead of opening it.")
    func retryNeedsControl() async throws {
        let watcher = watcher()
        let device = device
        device.openError = OfferFailure("Broken", isLink: true)
        device.choices = [.tryAgain, .openOnHost]
        let offer = Self.offer("https://example.com/")
        device.offers = [offer]
        device.panes = ["mini": [Self.pane]]
        device.onShow = { device.panes = [:] }
        watcher.controlChanged()
        try await waitUntil { device.failures.count == 3 }
        #expect(device.events == ["browser https://example.com/"])
        #expect(device.failures.dropFirst().allSatisfy { $0.message == device.place(for: "mini").controlNeeded })
    }

    @Test func filesDownloadThenOpen() async throws {
        let watcher = watcher()
        let offer = Self.offer(nil, bytes: 3)
        device.offers = [offer]
        device.panes = ["mini": [Self.pane]]
        watcher.controlChanged()
        try await waitUntil { watcher.state(of: offer.id) == .opened }
        #expect(device.events == ["file 3"])
    }

    @Test func failedFilesDoNotOfferTheHost() async throws {
        #expect(OfferFailure("x", isLink: false).choices == [.tryAgain, .dismiss])
        #expect(OfferFailure("x", canRetry: false, isLink: false).choices == [.dismiss])
        #expect(OfferFailure("x", canRetry: false, isLink: true).choices == [.openOnHost, .dismiss])
    }
}
