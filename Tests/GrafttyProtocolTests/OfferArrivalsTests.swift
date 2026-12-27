import Foundation
import Testing
@testable import GrafttyProtocol

struct OfferArrivalsTests {
    private static let laptop = RemoteDeviceID(value: "laptop")
    private static let pane = ControlledPane(worktree: "/repo", session: "pane", epoch: 5)
    private static let start = ContinuousClock.now

    private static func offer(_ url: String? = "https://example.com", session: String? = "pane", device: RemoteDeviceID? = laptop,
                              epoch: UInt64? = 5, filename: String = "report.pdf", previewKind: String? = nil) -> RemoteOpenOffer {
        RemoteOpenOffer(id: UUID(), filename: filename, byteCount: 4, url: url.flatMap(URL.init(string:)), paneSessionName: session,
                        browserOwnerDeviceID: device, controlEpoch: epoch, previewKind: previewKind)
    }

    private static func receipt(_ offers: [RemoteOpenOffer], in arrivals: inout OfferArrivals<String>, from host: String = "mini",
                                panes: Set<ControlledPane> = [pane], waited: Duration = .seconds(3),
                                after seconds: Double = 0) -> OfferArrivals<String>.Receipt {
        arrivals.receive(offers, from: host, for: laptop, controlling: panes, waited: { _ in waited }, now: start + .seconds(seconds))
    }

    private static func receive(_ offers: [RemoteOpenOffer], in arrivals: inout OfferArrivals<String>, from host: String = "mini",
                                panes: Set<ControlledPane> = [pane], waited: Duration = .seconds(3), after seconds: Double = 0) -> [UUID] {
        receipt(offers, in: &arrivals, from: host, panes: panes, waited: waited, after: seconds).opening.map(\.offer.id)
    }

    @Test("@spec PORTS-5.78: When a host lists offers, the application shall open an offer only if it is addressed to this device, is not a native preview, comes from a pane that this device controls now, was made during its current turn at that pane, and could not have waited longer than a minute; the application shall open each offer at most once.")
    func opensOnlyOffersFromTheCurrentTurn() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let current = Self.offer(), file = Self.offer(nil)
        #expect(Self.receive([current, file], in: &arrivals) == [current.id, file.id])
        #expect(arrivals.state(of: current.id) == .opening)
        #expect(Self.receive([current, file], in: &arrivals).isEmpty)
        arrivals.finish(current.id, as: .opened)
        #expect(Self.receive([current], in: &arrivals).isEmpty)

        let ignored = [Self.offer(device: .init(value: "phone")), Self.offer(device: nil), Self.offer(session: nil),
                       Self.offer("file:///etc/passwd"), Self.offer(nil, previewKind: "image")]
        #expect(Self.receive(ignored, in: &arrivals).isEmpty)
        #expect(ignored.allSatisfy { arrivals.state(of: $0.id) == nil })
        let missed = [Self.offer(epoch: 4), Self.offer(epoch: nil)]
        #expect(Self.receive(missed, in: &arrivals).isEmpty)
        #expect(missed.allSatisfy { arrivals.state(of: $0.id) == .missed })
    }

    @Test("@spec PORTS-5.79: If an offer arrives while this device doesn't control its pane, then the application shall leave it unopened, including after this device regains control.")
    func regainedControlDoesNotOpenOldOffers() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let offer = Self.offer()
        #expect(Self.receive([offer], in: &arrivals, panes: []).isEmpty)
        #expect(Self.receive([offer], in: &arrivals, panes: [.init(worktree: "/repo", session: "other", epoch: 5)]).isEmpty)
        #expect(arrivals.state(of: offer.id) == nil)
        #expect(Self.receive([offer], in: &arrivals, panes: [.init(worktree: "/repo", session: "pane", epoch: 6)]).isEmpty)
        #expect(arrivals.state(of: offer.id) == .missed)

        // The host may list an offer before this device hears that its new turn began.
        let early = Self.offer(epoch: 6)
        #expect(Self.receive([early], in: &arrivals).isEmpty)
        #expect(Self.receive([early], in: &arrivals, panes: [.init(worktree: "/repo", session: "pane", epoch: 6)]) == [early.id])
    }

    @Test("@spec PORTS-5.80: If an offer from this device's current turn at a pane may have waited longer than a minute, such as while its host was slow to list it, then the application shall not open it on arrival, and shall say so once with a way to open it here or, for a link, on the host; the application shall stay silent about offers from an earlier turn.")
    func lateOffersAskFirst() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let prompt = Self.offer(), late = Self.offer(), earlier = Self.offer(epoch: 4)
        #expect(Self.receive([prompt], in: &arrivals, waited: .seconds(60)) == [prompt.id])
        let receipt = Self.receipt([late, earlier], in: &arrivals, waited: .seconds(61))
        #expect(receipt.opening.isEmpty)
        #expect(receipt.late.map(\.offer.id) == [late.id])
        #expect(arrivals.state(of: late.id) == .failed)
        #expect(arrivals.state(of: earlier.id) == .missed)
        let again = Self.receipt([late, earlier], in: &arrivals)
        #expect(again.opening.isEmpty && again.late.isEmpty)
        func reopen() -> Bool { arrivals.reopen(late.id) }
        #expect(reopen())
    }

    @Test("@spec PORTS-5.81: The application shall remember which offers it dealt with, across launches, for as long as their hosts list them and 16 minutes longer, whatever the system clock says, and shall remember no new offers from a host while it has 512 of that host's, where an offer from an earlier launch counts once its host lists it again.")
    func remembersHandledOffers() {
        var first = OfferArrivals<String>(now: Self.start)
        let offer = Self.offer()
        #expect(Self.receive([offer], in: &first) == [offer.id])
        first.finish(offer.id, as: .opened)
        var second = OfferArrivals<String>(handled: first.handled, now: Self.start)
        #expect(second.state(of: offer.id) == .handledEarlier)
        // The host keeps listing it for hours. That can't make it new again.
        for hour in 1...30 { #expect(Self.receive([offer], in: &second, after: Double(hour) * 3600).isEmpty) }
        for hour in 1...30 { #expect(Self.receive([offer], in: &first, after: Double(hour) * 3600).isEmpty) }
        #expect(first.state(of: offer.id) == .opened)
        #expect(Self.receive([], in: &second, after: 30 * 3600 + 959).isEmpty)
        #expect(!second.handled.isEmpty)
        #expect(Self.receive([], in: &second, after: 30 * 3600 + 960).isEmpty)
        #expect(second.handled.isEmpty)
    }

    @Test func offersFromAnEarlierLaunchCountTowardTheLimit() {
        var first = OfferArrivals<String>(now: Self.start)
        let many = (0..<OfferArrivalLimits.remembered).map { _ in Self.offer() }
        _ = Self.receive(many, in: &first)
        var second = OfferArrivals<String>(handled: first.handled, now: Self.start)
        let receipt = Self.receipt([Self.offer()] + many, in: &second)
        #expect(receipt.opening.isEmpty)
        #expect(receipt.refused == .blocked(1))
        #expect(second.handled == first.handled)
        // They count only against the host that lists them.
        let other = Self.offer()
        #expect(Self.receive([other], in: &second, from: "studio") == [other.id])
    }

    @Test("@spec PORTS-5.99: The application shall accept at most 10 new links and files from one listing and 20 from one host in 5 minutes, and at most 512 remembered offers for each host; it shall leave the rest unopened for good, and shall show at most one message about offers over the first two limits for each host in 5 minutes.")
    func aHostCannotOpenEverything() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let many = (0..<600).map { _ in Self.offer() }
        var opened: [UUID] = [], messages: [OfferRefusal] = []
        // Two days of the same listing, every 3 seconds at first and then every 10 minutes.
        let times = (0..<400).map { Double($0) * 3 } + (2...288).map { Double($0) * 600 }
        for time in times {
            let receipt = Self.receipt(many, in: &arrivals, after: time)
            opened += receipt.opening.map(\.offer.id)
            if let refused = receipt.refused { messages.append(refused) }
            for (offer, _) in receipt.opening { arrivals.finish(offer.id, as: .opened) }
        }
        #expect(opened == many.prefix(10).map(\.id))
        #expect(messages == [.blocked(590)])
        #expect(arrivals.handled.count == OfferArrivalLimits.remembered)
        #expect(arrivals.state(of: many[10].id) == .refused)

        // Other hosts are unaffected.
        let other = Self.offer()
        #expect(Self.receive([other], in: &arrivals, from: "studio", after: times.last!) == [other.id])
    }

    @Test("@spec PORTS-5.107: If a host offers more than this device has room to remember, then the application shall say when that begins that nothing new from it opens until about 16 minutes after it stops, shall meanwhile leave its new offers unopened for good, and shall then open its offers again; while there is room to remember a new offer, the application shall not extend that time and shall repeat the message at most once every 5 minutes.")
    func aHostRecoversFromOfferingTooMuch() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let flood = (0...OfferArrivalLimits.remembered).map { _ in Self.offer() }
        // One link every 20 minutes, each listed for 15 minutes. Polling is every 3 seconds.
        let links = (0..<12).map { (offer: Self.offer(), time: 600 + Double($0) * 1200) }
        var opened: [UUID: Double] = [:], messages: [(time: Double, refusal: OfferRefusal)] = []
        for time in stride(from: 0.0, through: 4.2 * 3600, by: 3) {
            let listed = (time == 0 ? flood : []) + links.filter { $0.time <= time && time < $0.time + 900 }.map(\.offer)
            let receipt = Self.receipt(listed, in: &arrivals, after: time)
            for (offer, _) in receipt.opening {
                #expect(opened.updateValue(time, forKey: offer.id) == nil)
                arrivals.finish(offer.id, as: .opened)
            }
            if let refusal = receipt.refused { messages.append((time, refusal)) }
        }
        #expect(flood.count { opened[$0.id] != nil } == OfferArrivalLimits.perListing)
        // There was no room for the first link until the flood was forgotten, so the block ends 16 minutes after that.
        #expect(links.map { opened[$0.offer.id] } == [nil, nil] + links.dropFirst(2).map(\.time))
        #expect(messages.map(\.refusal) == [.blocked(503), .blocked(1), .blocked(1)])
        #expect(messages.map(\.time) == [0, 960, 1800])
    }

    @Test func offersFromAnEarlierTurnNeedNoRoom() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        _ = Self.receive((0..<OfferArrivalLimits.remembered).map { _ in Self.offer(epoch: 4) }, in: &arrivals)
        let receipt = Self.receipt([Self.offer(epoch: 4)], in: &arrivals, after: 959)
        #expect(receipt.opening.isEmpty && receipt.refused == nil)
        let next = Self.offer()
        #expect(Self.receive([next], in: &arrivals, after: 961) == [next.id])
    }

    @Test func theMessageSaysWhetherRunningItAgainHelps() {
        let place = BrowserPlace(device: "This Mac", host: "mini")
        #expect(place.refused(.tooMany(2)).contains("2 of them") && place.refused(.tooMany(2)).contains("Run graftty open again"))
        let blocked = place.refused(.blocked(1))
        #expect(blocked.contains("1 of them") && blocked.contains("16 minutes") && blocked.contains("won’t help"))
        #expect(!blocked.contains("Run graftty open again"))
    }

    @Test func newOffersAreLimitedOverTime() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        var opened = 0, messages = 0
        for poll in 0..<100 {
            let receipt = Self.receipt((0..<4).map { _ in Self.offer() }, in: &arrivals, after: Double(poll) * 3)
            opened += receipt.opening.count
            messages += receipt.refused == nil ? 0 : 1
        }
        #expect(opened == OfferArrivalLimits.perHost)
        #expect(messages == 1)
        // The same host is trusted again later.
        let later = Self.offer()
        #expect(Self.receive([later], in: &arrivals, after: 700) == [later.id])
    }

    @Test func dismissedFailuresAreForgottenInTime() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let offer = Self.offer()
        _ = Self.receive([offer], in: &arrivals)
        arrivals.finish(offer.id, as: .failed)
        #expect(Self.receive([], in: &arrivals, after: 5000).isEmpty)
        #expect(arrivals.state(of: offer.id) == .failed)
        arrivals.dismiss(offer.id)
        #expect(arrivals.state(of: offer.id) == .missed)
        #expect(Self.receive([], in: &arrivals, after: 10000).isEmpty)
        #expect(arrivals.handled.isEmpty)
    }

    @Test("@spec PORTS-5.100: When the application shows what a host said went wrong, it shall show one line of at most 200 characters without control or text-direction characters.")
    func hostTextIsLimited() {
        #expect(OfferFailure(fromHost: "Not now.", isLink: true) == OfferFailure("Not now.", isLink: true))
        let hostile = OfferFailure(fromHost: "a\nb\u{202E}c\u{0}" + String(repeating: "x", count: 5000), isLink: false).message
        #expect(hostile.hasPrefix("a bcx"))
        #expect(hostile.count == 200)
        #expect(hostile.hasSuffix("…"))
    }

    @Test func onlyAFailedOfferReopens() {
        var arrivals = OfferArrivals<String>(now: Self.start)
        let offer = Self.offer()
        func reopen() -> Bool { arrivals.reopen(offer.id) }
        _ = Self.receive([offer], in: &arrivals)
        #expect(!reopen())
        arrivals.finish(offer.id, as: .failed)
        #expect(Self.receive([offer], in: &arrivals, after: 5000).isEmpty)
        #expect(reopen())
        arrivals.finish(offer.id, as: .opened)
        arrivals.finish(offer.id, as: .failed)
        #expect(!reopen())
    }

    @Test("@spec PORTS-5.82: When this device opens an offer, the application shall use the default browser for a public page, the host at the exact offered address for a localhost page, including any name that ends in .localhost, an approved forward of the return address for a sign-in page, and a download for a file, and shall refuse a page whose return address it can't forward.")
    func eachKindOpensItsOwnWay() throws {
        func opening(_ text: String?) -> OfferOpening? { OfferOpening(Self.offer(text)) }
        func url(_ text: String) throws -> URL { try #require(URL(string: text)) }
        let page = "https://example.com/a?b=c", local = "http://127.0.0.1:3000/docs#top"
        let signIn = "https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcallback"
        let unsupported = "https://example.com/authorize?redirect_uri=http%3A%2F%2Flocalhost%2Fcallback&redirect_uri=http%3A%2F%2Flocalhost%3A1%2F"
        #expect(try opening(page) == .publicPage(url(page)))
        #expect(try opening(local) == .hostPage(url(local), #require(BrowserDestination(host: "127.0.0.1", port: 3000))))
        #expect(try opening(signIn) == .signIn(url(signIn)))
        #expect(try opening(unsupported) == .unsupportedReturn(url(unsupported)))
        for name in ["app.localhost", "a.b.LOCALHOST", "localhost.", "app.localhost."] {
            let text = "http://\(name):3000/docs#top"
            let destination = try #require(BrowserDestination(host: name, port: 3000))
            #expect(try opening(text) == .hostPage(url(text), destination))
            #expect(destination.isLoopback)
            let returning = "https://example.com/authorize?redirect_uri=http%3A%2F%2F\(name)%3A8085%2Fcallback"
            #expect(try opening(returning) == .signIn(url(returning)))
        }
        #expect(try opening("https://localhost.example.com/") == .publicPage(url("https://localhost.example.com/")))
        #expect(opening(nil) == .file)
        #expect(opening("ftp://example.com") == nil)
        #expect(opening("http://0.0.0.0:3000") == nil)
        #expect(opening("http://0:3000") == nil)
        #expect(try opening("http://127.1:3000/a") == .hostPage(url("http://127.1:3000/a"), #require(BrowserDestination(host: "127.0.0.1", port: 3000))))
    }

    @Test("@spec PORTS-5.83: When this device downloads an offered file, the application shall name the copy so that it stays in its own folder, is visible, and shows its real extension.", arguments: [
        ("report.pdf", "report.pdf"), ("../../evil.txt", "evil.txt"), ("a/b\\c:d.csv", "d.csv"), (".hidden.txt", "hidden.txt"),
        ("..", "Document"), ("", "Document"), ("a\u{0}b\nc.txt", "abc.txt"), ("gpj\u{202E}fdp.txt", "gpjfdp.txt"), ("naïve 数据.csv", "naïve 数据.csv")
    ])
    func downloadNames(offered: String, saved: String) {
        #expect(Self.offer(nil, filename: offered).downloadName == saved)
    }

    @Test func longDownloadNamesKeepTheirExtension() {
        let name = Self.offer(nil, filename: String(repeating: "数", count: 200) + ".pdf").downloadName
        #expect(name.utf8.count <= 200)
        #expect(name.hasSuffix("数.pdf"))
    }
}
