import AppKit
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

    @Test("@spec PORTS-5.103: While files from other hosts are open in their default apps, the application shall keep the 20 newest copies and any opened in the last 10 minutes, and shall delete the others; when it launches, it shall delete copies that are more than a day old.")
    func openedCopiesAreBounded() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
        let start = ContinuousClock.now
        var open = OpenedOfferFiles(), urls: [URL] = []
        func add(at seconds: Int) throws {
            let file = try FilePreviewFile(.init(filename: "a.csv", bytes: Data()), folderPrefix: OpenedOfferFiles.folderPrefix)
            urls.append(file.url)
            open.add(file, now: start + .seconds(seconds))
        }
        for _ in 0..<30 { try add(at: 0) }
        #expect(open.count == 30)
        try add(at: 599)
        #expect(urls.allSatisfy(exists))
        try add(at: 601)
        #expect(open.count == 20)
        #expect(urls.map(exists) == Array(repeating: false, count: 12) + Array(repeating: true, count: 20))

        let now = Date()
        for (name, age) in [("graftty-offer-old", 90_000.0), ("graftty-offer-new", 3_600), ("graftty-preview-old", 90_000), ("mine", 90_000)] {
            let folder = directory.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: folder.path)
        }
        OpenedOfferFiles.removeLeftovers(in: directory, now: now)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["graftty-offer-new", "graftty-preview-old", "mine"])
    }

    @MainActor
    private final class Source: ControlledPaneSource {
        var controlledPanes: [RemoteMacIdentity: Set<ControlledPane>] = [:]
    }
    private final class Attempts: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func next() -> Int { lock.withLock { count += 1; return count } }
        var total: Int { lock.withLock { count } }
    }

    @Test("@spec PORTS-5.104: If this Mac's device identity can't be read when it first controls a pane, then the application shall log it and try again every 10 seconds while it controls a pane.")
    func watchingStartsOnceTheIdentityLoads() async throws {
        let defaults = try #require(UserDefaults(suiteName: "arrivals-\(UUID().uuidString)"))
        let model = RemoteMacsModel(store: RemoteMacStore(storeURL: directory.appendingPathComponent("remotes.json")),
                                    socketApprovals: .init(defaults: nil))
        let attempts = Attempts(), waits = Attempts()
        let arrivals = RemoteOpenArrivals(model: model, opener: LocalResourceOpener { _ in }, showPage: { _, _ in }, present: { _, _, _ in 0 },
                                          store: .init(defaults: defaults), loadDeviceID: {
            guard attempts.next() == 3 else { throw POSIXError(.EIO) }
            return RemoteDeviceID(value: "laptop")
        }, sleep: { duration in
            #expect(duration == .seconds(10))
            _ = waits.next()
        })
        let source = Source()
        source.controlledPanes = [RemoteMacIdentity(id: .init(value: "mini"), fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 7, count: 32))):
                                    [ControlledPane(worktree: "/repo", session: "pane", epoch: 1)]]
        arrivals.controlChanged(in: source)
        for _ in 0..<400 where !arrivals.isWatching { try await Task.sleep(for: .milliseconds(5)) }
        #expect(arrivals.isWatching)
        #expect(attempts.total == 3)
        #expect(waits.total == 2)
        source.controlledPanes = [:]
        arrivals.controlChanged(in: source)
    }

    @Test("@spec PORTS-5.110: If an offer can't open while no window can show why, such as while Graftty is hidden, then this Mac shall ask for the user's attention and show the reason once a window can, and its terminals and connections shall keep working until then.")
    func failuresWaitForAWindow() async {
        let center = NotificationCenter()
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        // An app-modal alert would hold the main actor for good. End it, so that this test fails instead of hanging.
        let watchdog = Timer(timeInterval: 1, repeats: false) { _ in MainActor.assumeIsolated { NSApplication.shared.abortModal() } }
        RunLoop.main.add(watchdog, forMode: .modalPanel)
        defer { watchdog.invalidate() }
        var ready: NSWindow?
        var shown: [SheetAlert.Configuration] = []
        let answer = Task { @MainActor in
            await RemoteOpenArrivals.showAlert(title: "Couldn’t open a link from Mini", message: "Broken",
                                               buttons: ["Try Again", "Open on Mini", "Cancel"], center: center, readyWindow: { ready }) { alert, host in
                #expect(host === window)
                shown.append(alert)
                return .secondary
            }
        }
        // Other main actor work runs while the message waits.
        for _ in 0..<20 { await Task.yield() }
        #expect(shown.isEmpty)
        ready = window
        // The launch grace check also looks again, so this doesn't depend on when the wait began.
        center.post(name: NSWindow.didBecomeMainNotification, object: window)
        #expect(await answer.value == 1)
        #expect(shown.map(\.messageText) == ["Couldn’t open a link from Mini"])
        #expect(shown.map(\.informativeText) == ["Broken"])
        #expect(shown.map(SheetAlert.buttonTitles) == [["Try Again", "Open on Mini", "Cancel"]])
    }

    @Test func alertButtonsMatchTheChoices() async throws {
        let arrivals = arrivals()
        let link = RemoteOpenOffer(id: UUID(), filename: "x", byteCount: 0, url: URL(string: "https://example.com"), paneSessionName: "pane")
        recorder.answer = 1
        #expect(await arrivals.show(OfferFailure("Broken", isLink: true), title: place.couldNotOpen(link), place: place) == .openOnHost)
        #expect(recorder.alerts.last?.title == "Couldn’t open a link from Mini")
        #expect(recorder.alerts.last?.message == "Broken")
        #expect(recorder.alerts.last?.buttons == ["Try Again", "Open on Mini", "Cancel"])
        recorder.answer = 5
        #expect(await arrivals.show(OfferFailure("No", canRetry: false, isLink: false), title: place.couldNotOpen(offer("a.sh", bytes: 1)), place: place) == .dismiss)
        #expect(recorder.alerts.last?.title == "Couldn’t open “a.sh” from Mini")
        #expect(recorder.alerts.last?.buttons == ["OK"])
    }
}
