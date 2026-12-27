import Foundation
import Testing
@testable import GrafttyProtocol

struct OfferArrivalsTests {
    private static let laptop = RemoteDeviceID(value: "laptop")
    private static let pane = ControlledPane(worktree: "/repo", session: "pane", epoch: 5)
    private static let start = Date(timeIntervalSince1970: 1_000_000)

    private static func offer(_ url: String? = "https://example.com", session: String? = "pane", device: RemoteDeviceID? = laptop,
                              epoch: UInt64? = 5, filename: String = "report.pdf", previewKind: String? = nil) -> RemoteOpenOffer {
        RemoteOpenOffer(id: UUID(), filename: filename, byteCount: 4, url: url.flatMap(URL.init(string:)), paneSessionName: session,
                        browserOwnerDeviceID: device, controlEpoch: epoch, previewKind: previewKind)
    }

    private static func receive(_ offers: [RemoteOpenOffer], in arrivals: inout OfferArrivals, panes: Set<ControlledPane> = [pane],
                                waited: Duration = .seconds(3), after seconds: TimeInterval = 0) -> [UUID] {
        arrivals.receive(offers, for: laptop, controlling: panes, waited: { _ in waited }, now: start.addingTimeInterval(seconds)).map(\.offer.id)
    }

    @Test("@spec PORTS-5.78: When a host lists offers, the application shall open an offer only if it is addressed to this device, is not a native preview, comes from a pane that this device controls now, was made during its current turn at that pane, and could not have waited longer than a minute; the application shall open each offer at most once.")
    func opensOnlyOffersFromTheCurrentTurn() {
        var arrivals = OfferArrivals()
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
        var arrivals = OfferArrivals()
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

    @Test("@spec PORTS-5.80: If this device couldn't list a host's offers for longer than a minute, such as while it slept or the connection stalled, then the application shall leave the offers that arrived meanwhile unopened.")
    func lateOffersStayUnopened() {
        var arrivals = OfferArrivals()
        let prompt = Self.offer(), late = Self.offer()
        #expect(Self.receive([prompt], in: &arrivals, waited: .seconds(60)) == [prompt.id])
        #expect(Self.receive([late], in: &arrivals, waited: .seconds(61)).isEmpty)
        #expect(Self.receive([late], in: &arrivals).isEmpty)
    }

    @Test("@spec PORTS-5.81: The application shall remember which offers it dealt with across launches until their hosts forget them, and shall bound how many it remembers.")
    func remembersHandledOffers() {
        var first = OfferArrivals()
        let offer = Self.offer()
        #expect(Self.receive([offer], in: &first) == [offer.id])
        var second = OfferArrivals(handled: first.handled)
        #expect(second.state(of: offer.id) == .handledEarlier)
        #expect(Self.receive([offer], in: &second, after: 900).isEmpty)
        #expect(Self.receive([], in: &second, after: OfferArrivals.lifetime).isEmpty)
        #expect(second.handled.isEmpty)

        let many = (0..<OfferArrivals.limit + 20).map { _ in Self.offer(epoch: 1) }
        for (index, old) in many.enumerated() { _ = Self.receive([old], in: &second, after: Double(index) / 10) }
        #expect(second.handled.count == OfferArrivals.limit)
        #expect(second.state(of: many[0].id) == nil)
        #expect(second.state(of: many.last!.id) == .missed)
    }

    @Test func onlyAFailedOfferReopens() {
        var arrivals = OfferArrivals()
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

    @Test("@spec PORTS-5.82: When this device opens an offer, the application shall use the default browser for a public page, the host at the exact offered address for a localhost page, an approved forward of the return address for a sign-in page, and a download for a file, and shall refuse a page whose return address it can't forward.")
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
        #expect(opening(nil) == .file)
        #expect(opening("ftp://example.com") == nil)
        #expect(opening("http://0.0.0.0:3000") == nil)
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
