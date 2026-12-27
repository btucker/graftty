import Foundation
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import Network
import Testing
@testable import Graftty

/// Every way of opening something is replaced, so nothing opens on the Mac that runs these tests.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RemoteOpenArrivalsTests {
    @MainActor
    private final class Recorder {
        var opened: [String] = []
        var alerts: [(title: String, message: String, buttons: [String])] = []
        var answer = 0
        var openError: LocalResourceOpener.Failure?
    }

    private let recorder = Recorder()
    private let place = BrowserPlace(device: "This Mac", host: "Mini")
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("arrivals-\(UUID().uuidString)")

    private func arrivals(showPage: @escaping RemoteOpenArrivals.PageBrowser = { _, _ in }) -> RemoteOpenArrivals {
        let model = RemoteMacsModel(store: RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json")),
                                    socketApprovals: .init(defaults: nil))
        return RemoteOpenArrivals(model: model, opener: LocalResourceOpener { [recorder] target in
            if let error = recorder.openError { throw error }
            switch target {
            case .web(let url): recorder.opened.append(url.absoluteString)
            case .document(let document): recorder.opened.append(try document.snapshot().filename)
            }
        }, showPage: showPage, present: { [recorder] title, message, buttons in
            recorder.alerts.append((title, message, buttons))
            return recorder.answer
        })
    }

    private func offer(_ filename: String, bytes: Int) -> RemoteOpenOffer {
        RemoteOpenOffer(id: UUID(), filename: filename, byteCount: bytes, paneSessionName: "pane")
    }

    private func failure(_ body: () async throws -> Void) async -> OfferFailure? {
        do { try await body(); return nil } catch { return error as? OfferFailure }
    }

    @Test("@spec PORTS-5.96: When an offered file arrives, the application shall save it as a quarantined private copy that replaces no other file, and open it in its default app after the checks that graftty open makes on a local file.")
    func filesOpenAsQuarantinedCopies() async throws {
        let arrivals = arrivals()
        let bytes = Data("a,b\n".utf8)
        let file = offer("../reports/data.csv", bytes: bytes.count)
        let first = try await arrivals.download(file) { bytes.dropFirst($0) }
        let second = try await arrivals.download(file) { bytes.dropFirst($0) }
        #expect(first.url.lastPathComponent == "data.csv")
        #expect(first.url != second.url)
        #expect(try Data(contentsOf: first.url) == bytes)
        #expect(getxattr(first.url.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
        try await arrivals.open(first)
        #expect(recorder.opened == ["data.csv"])
    }

    @Test("@spec PORTS-5.97: If an offered file is an app, a script or another type that graftty open refuses, or is larger than 20 MB, then the application shall not open it, and shall say why for a refused type.",
          arguments: ["run.command", "tool.sh", "Setup.pkg", "site.webloc", "script.py", "x\u{202E}txt.command"])
    func activeFilesAreRefused(name: String) async throws {
        let arrivals = arrivals()
        let file = try await arrivals.download(offer(name, bytes: 2)) { Data("hi".utf8).dropFirst($0) }
        let failure = await failure { try await arrivals.open(file) }
        #expect(failure?.message == BrowserPlace.refusedType(file.url.lastPathComponent))
        #expect(failure?.choices == [.dismiss])
        #expect(recorder.opened.isEmpty)
        var reads = 0
        await #expect(throws: (any Error).self) {
            _ = try await arrivals.download(offer("big.csv", bytes: RemoteOpenOffer.maxBytes + 1)) { _ in reads += 1; return Data([0]) }
        }
        #expect(reads == 0)
    }

    @Test func missingDefaultAppIsReported() async throws {
        let arrivals = arrivals()
        recorder.openError = .noApplication
        let file = try await arrivals.download(offer("a.unknown", bytes: 1)) { _ in Data([1]) }
        #expect(await failure { try await arrivals.open(file) }?.message == LocalResourceOpener.Failure.noApplication.localizedDescription)
        let link = try #require(URL(string: "https://example.com"))
        let linkFailure = await failure { try await arrivals.openInBrowser(link) }
        #expect(linkFailure?.choices == [.tryAgain, .openOnHost, .dismiss])
    }

    @Test("@spec PORTS-5.98: If an offered localhost page can't open because Google Chrome is missing or the page doesn't reach its server, then the application shall say which; once the page has reached its server, later failures shall not be reported.")
    func localhostPageOutcomes() async throws {
        let url = try #require(URL(string: "http://localhost:3000/"))
        let socket: @Sendable () -> NWConnection = { NWConnection(host: "127.0.0.1", port: 9, using: .tcp) }
        func outcome(tunnel: @escaping DedicatedChromeBackend.AgentTunnel = { _ in },
                     _ showPage: @escaping RemoteOpenArrivals.PageBrowser) async -> String? {
            await failure { try await arrivals(showPage: showPage).openHostPage(url, place: place, tunnel: tunnel) }?.message
        }
        #expect(await outcome { _, _ in throw DedicatedChromeBackend.Failure.unavailable } == place.needsChrome)
        #expect(await outcome { _, _ in throw DedicatedChromeBackend.Failure.timeout } == place.chromeFailed)
        let unreachable = await outcome(tunnel: { _ in throw URLError(.timedOut) }) { _, tunnel in try? await tunnel(socket()) }
        #expect(unreachable == place.pageUnreachable)
        // The window stays open after the call returns.
        let closedLater = await outcome { page, tunnel in
            #expect(page == url)
            try await tunnel(socket())
            try await Task.sleep(for: .milliseconds(50))
            throw DedicatedChromeBackend.Failure.disconnected
        }
        #expect(closedLater == nil)
    }

    @Test func alertButtonsMatchTheChoices() async throws {
        let arrivals = arrivals()
        let link = RemoteOpenOffer(id: UUID(), filename: "x", byteCount: 0, url: URL(string: "https://example.com"), paneSessionName: "pane")
        recorder.answer = 1
        #expect(await arrivals.show(OfferFailure("Broken", isLink: true), for: link, place: place) == .openOnHost)
        #expect(recorder.alerts.last?.title == "Couldn’t open a link from Mini")
        #expect(recorder.alerts.last?.message == "Broken")
        #expect(recorder.alerts.last?.buttons == ["Try Again", "Open on Mini", "Cancel"])
        recorder.answer = 5
        #expect(await arrivals.show(OfferFailure("No", canRetry: false, isLink: false), for: offer("a.sh", bytes: 1), place: place) == .dismiss)
        #expect(recorder.alerts.last?.title == "Couldn’t open “a.sh” from Mini")
        #expect(recorder.alerts.last?.buttons == ["OK"])
    }
}
