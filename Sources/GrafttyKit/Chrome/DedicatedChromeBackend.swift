#if os(macOS)
import Foundation
import Darwin
import CryptoKit
import GrafttyProtocol
import ImageIO
import Network

/// Launches isolated Chrome profiles. Never attaches to personal Chrome.
public actor DedicatedChromeBackend: ChromeTabBackend {
    public enum Failure: Error { case unavailable, launchFailed, disconnected, busy, timeout, invalidTab, tooManyTabs, protocolError(String) }
    private let profile: URL
    private let executable: URL
    private let testPipe: ChromeDebugPipe?
    private let testLocalAccess: Bool
    private var localAccess: ChromeLocalDestinationAuthorization?
    private var pipe: ChromeDebugPipe?
    private var proxy: ChromeNetworkProxy?
    private var browserContextID: String?
    private var receiver: Task<Void, Never>?
    private var nextID = 0
    private struct Pending {
        let continuation: CheckedContinuation<Data, Error>
        let timeout: Task<Void, Never>
        var send: Task<Void, Never>?
        var offer: (id: UUID, url: String)?
    }
    private var pending: [Int: Pending] = [:]
    private var offerLaunches: ChromeOfferLaunchLedger
    private var selectedTabID: String?
    private var sessionID: String?
    private var canGoBack: Bool?
    private var canGoForward: Bool?
    private var navigationHistoryDirty = false
    private var latestFrame: ChromeTabFrame?
    private var frameSink: (@Sendable (ChromeTabFrame) async -> Void)?
    private var framePushContinuation: AsyncStream<ChromeTabFrame>.Continuation?
    private var framePushTask: Task<Void, Never>?
    private var viewportWidth = ChromeTabFrame.viewportWidth
    private var viewportHeight = ChromeTabFrame.viewportHeight
    private var viewportID: UInt64 = 0
    private var sequence: UInt64 = 0
    /// A bounded CDP source JPEG may exceed the viewer limit before recompression.
    private static let maximumCaptureJPEGBytes = 1_500_000
    private var busy = false
    private var authorization: (@Sendable () async -> Bool)?

    public init(worktreePath: String) {
        executable = Self.chromeExecutable
        testPipe = nil
        testLocalAccess = false
        let hash = SHA256.hash(data: Data(worktreePath.utf8)).map { String(format: "%02x", $0) }.joined()
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        profile = support.appendingPathComponent("Graftty/ChromeMuxPipe/\(hash)", isDirectory: true)
        let legacyReceipts = support.appendingPathComponent("Graftty/ChromeMux/\(hash)/GrafttyOfferLaunches.json")
        let receipts = FileManager.default.fileExists(atPath: legacyReceipts.path)
            ? legacyReceipts : profile.appendingPathComponent("GrafttyOfferLaunches.json")
        offerLaunches = ChromeOfferLaunchLedger(storageURL: receipts)
    }

    deinit {
        receiver?.cancel()
        pipe?.stop()
        proxy?.stop()
    }

    private static let chromeExecutable = URL(fileURLWithPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")

    init(testProfile: URL, executable: URL = DedicatedChromeBackend.chromeExecutable,
         pipe: ChromeDebugPipe? = nil, allowLoopback: Bool = true) {
        profile = testProfile
        self.executable = executable
        testPipe = pipe
        testLocalAccess = allowLoopback
        offerLaunches = ChromeOfferLaunchLedger(storageURL: profile.appendingPathComponent("GrafttyOfferLaunches.json"))
    }

    public func setLocalDestinationAuthorization(_ authorize: ChromeLocalDestinationAuthorization?) async {
        localAccess = authorize
        if authorize == nil { proxy?.closeLocalConnections() }
    }

    public func shutdown() async {
        await stopCapture()
        if let pipe {
            _ = try? await call("Browser.close", checkAuthorization: false)
            lostPipe(pipe)
            _ = await pipe.waitForExit()
        }
    }

    func shutdownForTesting() async {
        await shutdown()
        resetTestViewport()
    }

    /// Reset a serialized navigation fixture without relaunching Chrome.
    func closeNavigationTabsForTesting(_ ids: [String]) async throws {
        guard testLocalAccess else { throw Failure.unavailable }
        await stopCapture()
        for id in ids {
            _ = try await call("Target.closeTarget", params: ["targetId": id], checkAuthorization: false)
        }
        resetTestViewport()
    }

    private func resetTestViewport() {
        viewportWidth = ChromeTabFrame.viewportWidth
        viewportHeight = ChromeTabFrame.viewportHeight
    }

    func evaluateForTesting(_ expression: String) async throws -> String {
        // Internal test seam. No remote command accepts JavaScript or CDP methods.
        let result = try await call("Runtime.evaluate", params: ["expression": expression, "returnByValue": true], session: sessionID, checkAuthorization: false)
        return String(describing: (result["result"] as? [String: Any])?["value"] ?? "")
    }

    public func perform(_ action: ChromeTabAction, authorize: @escaping @Sendable () async -> Bool) async throws -> ChromeTabState {
        guard action.isValid else { throw Failure.protocolError("Invalid Chrome input.") }
        guard !busy else { throw Failure.busy }
        busy = true
        authorization = authorize
        defer { busy = false; authorization = nil }
        try Task.checkCancellation()
        switch action {
        case .launch(let raw), .launchOffer(_, let raw):
            guard let url = URL(string: raw), let destination = BrowserDestination(url: url) else {
                throw Failure.protocolError("Invalid Chrome URL.")
            }
            if destination.numericHost != nil,
               await ChromeNetworkProxy.allowedEndpoints(destination, authorizeLocal: { [weak self] in
                   await self?.approvedLocalAddress($0)
               }).isEmpty {
                throw Failure.protocolError("Chrome cannot access this destination.")
            }
        default: break
        }
        try await connect()
        var tabs = try await listTabs()
        switch action {
        case .launch(let url):
            guard tabs.count < 32 else { throw Failure.tooManyTabs }
            let result = try await call("Target.createTarget", params: targetParameters(url: url))
            guard let id = result["targetId"] as? String else { throw Failure.launchFailed }
            try await select(id, tabs: try await listTabs())
        case .launchOffer(let offerID, let url):
            if let id = try offerLaunches.tab(for: offerID, url: url) {
                guard tabs.contains(where: { $0.id == id }) else {
                    throw Failure.protocolError("This sign-in tab has closed. Start a new sign-in on the host.")
                }
                try await select(id, tabs: tabs)
            } else {
                guard tabs.count < 32 else { throw Failure.tooManyTabs }
                let result = try await call("Target.createTarget", params: targetParameters(url: url), offer: (offerID, url))
                guard let id = result["targetId"] as? String else { throw Failure.launchFailed }
                try await select(id, tabs: try await listTabs())
            }
        case .select(let id): try await select(id, tabs: tabs)
        case .list:
            if let id = selectedTabID, !tabs.contains(where: { $0.id == id }) { await stopCapture() }
            try await refreshNavigationAvailability()
            return .init(tabs: tabs, selectedTabID: selectedTabID, frame: latestFrame,
                         canGoBack: canGoBack, canGoForward: canGoForward,
                         width: selectedTabID == nil ? nil : viewportWidth,
                         height: selectedTabID == nil ? nil : viewportHeight,
                         viewportID: selectedTabID == nil ? nil : viewportID)
        case .frame(let id, let lastSequence):
            if !tabs.contains(where: { $0.id == id }) { await stopCapture() }
            else { try requireSelected(id, tabs: tabs) }
            try await refreshNavigationAvailability()
            if let lastSequence, let latest = latestFrame, latest.tabID == id, latest.sequence == lastSequence {
                return .init(tabs: tabs, selectedTabID: selectedTabID, frame: nil, frameUnchanged: true,
                             canGoBack: canGoBack, canGoForward: canGoForward,
                             width: selectedTabID == nil ? nil : viewportWidth,
                             height: selectedTabID == nil ? nil : viewportHeight,
                             viewportID: selectedTabID == nil ? nil : viewportID)
            }
            return .init(tabs: tabs, selectedTabID: selectedTabID, frame: latestFrame,
                         canGoBack: canGoBack, canGoForward: canGoForward,
                         width: selectedTabID == nil ? nil : viewportWidth,
                         height: selectedTabID == nil ? nil : viewportHeight,
                         viewportID: selectedTabID == nil ? nil : viewportID)
        case .tap(let id, let x, let y):
            try requireInputReady(id, tabs: tabs)
            let point: [String: Any] = ["x": x * Double(viewportWidth), "y": y * Double(viewportHeight), "button": "left", "clickCount": 1]
            var down = point; down["type"] = "mousePressed"
            var up = point; up["type"] = "mouseReleased"
            _ = try await call("Input.dispatchMouseEvent", params: down, session: sessionID)
            _ = try await call("Input.dispatchMouseEvent", params: up, session: sessionID)
        case .scroll(let id, let x, let y, let dx, let dy):
            try requireInputReady(id, tabs: tabs)
            _ = try await call("Input.dispatchMouseEvent", params: ["type": "mouseWheel", "x": x * Double(viewportWidth), "y": y * Double(viewportHeight), "deltaX": dx, "deltaY": dy], session: sessionID)
        case .text(let id, let text):
            try requireInputReady(id, tabs: tabs)
            _ = try await call("Input.insertText", params: ["text": text], session: sessionID)
        case .key(let id, let key):
            try requireInputReady(id, tabs: tabs)
            let values: (String, String, Int)
            switch key {
            case .enter: values = ("Enter", "Enter", 13)
            case .tab: values = ("Tab", "Tab", 9)
            case .backspace: values = ("Backspace", "Backspace", 8)
            case .escape: values = ("Escape", "Escape", 27)
            }
            _ = try await call("Input.dispatchKeyEvent", params: ["type": "keyDown", "key": values.0, "code": values.1, "windowsVirtualKeyCode": values.2, "text": key == .enter ? "\r" : ""], session: sessionID)
            _ = try await call("Input.dispatchKeyEvent", params: ["type": "keyUp", "key": values.0, "code": values.1, "windowsVirtualKeyCode": values.2], session: sessionID)
        case .back(let id):
            try requireSelected(id, tabs: tabs)
            try await navigateHistory(offset: -1)
        case .forward(let id):
            try requireSelected(id, tabs: tabs)
            try await navigateHistory(offset: 1)
        case .reload(let id):
            try requireSelected(id, tabs: tabs)
            _ = try await call("Page.reload", session: sessionID)
            navigationHistoryDirty = true
        case .viewport(let id, let width, let height):
            try requireSelected(id, tabs: tabs)
            await stopCapture()
            try Task.checkCancellation()
            viewportWidth = width; viewportHeight = height; viewportID &+= 1
            // A new attachment excludes late frames even when returning to a previous size.
            try await select(id, tabs: tabs)
        }
        tabs = try await listTabs()
        if let id = selectedTabID, !tabs.contains(where: { $0.id == id }) { await stopCapture() }
        try await refreshNavigationAvailability()
        return .init(tabs: tabs, selectedTabID: selectedTabID, frame: latestFrame,
                     canGoBack: canGoBack, canGoForward: canGoForward,
                     width: selectedTabID == nil ? nil : viewportWidth,
                     height: selectedTabID == nil ? nil : viewportHeight,
                     viewportID: selectedTabID == nil ? nil : viewportID)
    }

    private func requireSelected(_ id: String, tabs: [ChromeTab]) throws {
        guard id == selectedTabID, sessionID != nil, tabs.contains(where: { $0.id == id }) else { throw Failure.invalidTab }
    }

    private func requireInputReady(_ id: String, tabs: [ChromeTab]) throws {
        try requireSelected(id, tabs: tabs)
        guard latestFrame?.viewportID == viewportID,
              latestFrame?.width == viewportWidth, latestFrame?.height == viewportHeight else {
            throw Failure.protocolError("Waiting for a fresh Chrome viewport frame.")
        }
    }

    private func navigationHistory(session: String) async throws -> (index: Int, entries: [[String: Any]]) {
        let result = try await call("Page.getNavigationHistory", session: session)
        guard session == sessionID, let index = result["currentIndex"] as? Int,
              let entries = result["entries"] as? [[String: Any]], entries.indices.contains(index) else {
            throw Failure.protocolError("Chrome navigation history is unavailable.")
        }
        return (index, entries)
    }

    private func navigateHistory(offset: Int) async throws {
        guard let session = sessionID else { throw Failure.invalidTab }
        let history = try await navigationHistory(session: session)
        let destination = history.index + offset
        guard history.entries.indices.contains(destination) else { return }
        guard let entryID = history.entries[destination]["id"] as? Int else {
            throw Failure.protocolError("Chrome navigation history is unavailable.")
        }
        _ = try await call("Page.navigateToHistoryEntry", params: ["entryId": entryID], session: session)
        navigationHistoryDirty = true
    }

    private func refreshNavigationAvailability() async throws {
        guard navigationHistoryDirty, let session = sessionID else { return }
        // Events arriving while this read is suspended must schedule a later refresh.
        navigationHistoryDirty = false
        do {
            let history = try await navigationHistory(session: session)
            canGoBack = history.index > 0
            canGoForward = history.index + 1 < history.entries.count
        } catch {
            navigationHistoryDirty = sessionID != nil
            // A document swap can briefly leave Page history unavailable after
            // a successful navigation. Refresh on the next poll, but keep
            // ownership and cancellation failures visible.
            guard case Failure.protocolError("Not attached to an active page") = error,
                  session == sessionID, pipe != nil else { throw error }
            try Task.checkCancellation()
            guard let authorization, await authorization() else {
                throw Failure.protocolError("Pane ownership changed.")
            }
            try Task.checkCancellation()
            guard session == sessionID, pipe != nil else { throw error }
        }
    }

    public func setFrameSink(_ sink: (@Sendable (ChromeTabFrame) async -> Void)?) async {
        framePushContinuation?.finish()
        framePushContinuation = nil
        framePushTask?.cancel()
        framePushTask = nil
        frameSink = sink
        guard let sink else { return }
        let (stream, continuation) = AsyncStream<ChromeTabFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        framePushContinuation = continuation
        framePushTask = Task {
            for await frame in stream {
                guard !Task.isCancelled else { return }
                await sink(frame)
            }
        }
    }

    public func stopCapture() async {
        let oldSession = sessionID
        sessionID = nil; selectedTabID = nil; latestFrame = nil
        canGoBack = nil; canGoForward = nil; navigationHistoryDirty = false
        if let oldSession {
            // Cleanup must survive cancellation of the viewer RPC that triggered it.
            await Task { [self] in
                _ = try? await call("Page.stopScreencast", session: oldSession, checkAuthorization: false)
                _ = try? await call("Target.detachFromTarget", params: ["sessionId": oldSession], checkAuthorization: false)
            }.value
        }
    }

    private func select(_ id: String, tabs: [ChromeTab]) async throws {
        guard tabs.contains(where: { $0.id == id }) else { throw Failure.invalidTab }
        if id == selectedTabID, sessionID != nil { return }
        await stopCapture()
        let attached = try await call("Target.attachToTarget", params: ["targetId": id, "flatten": true])
        guard let session = attached["sessionId"] as? String else { throw Failure.invalidTab }
        sessionID = session; selectedTabID = id
        do {
            _ = try await call("Target.activateTarget", params: ["targetId": id])
            _ = try await call("Emulation.setDeviceMetricsOverride", params: ["width": viewportWidth, "height": viewportHeight, "deviceScaleFactor": 1, "mobile": false], session: session)
            _ = try await call("Page.enable", session: session)
            navigationHistoryDirty = true
            _ = try await call("Page.startScreencast", params: ["format": "jpeg", "quality": 65, "maxWidth": viewportWidth, "maxHeight": viewportHeight, "everyNthFrame": 1, "maxFramesInFlight": 1, "sendLastFrame": true], session: session)
        } catch { await stopCapture(); throw error }
    }

    private func targetParameters(url: String) -> [String: String] {
        var parameters = ["url": url]
        parameters["browserContextId"] = browserContextID
        return parameters
    }

    private func listTabs() async throws -> [ChromeTab] {
        let contextID = browserContextID
        guard testPipe != nil || contextID != nil else { throw Failure.disconnected }
        let result = try await call("Target.getTargets")
        let targets = result["targetInfos"] as? [[String: Any]] ?? []
        return targets.filter {
            $0["type"] as? String == "page" && (testPipe != nil || $0["browserContextId"] as? String == contextID)
        }.prefix(32).compactMap {
            guard let id = $0["targetId"] as? String, id.utf8.count <= 128 else { return nil }
            let rawURL = $0["url"] as? String ?? ""
            // Reserve wire space for the JPEG and JSON escaping across all 32 tabs.
            let urlLimit = id == selectedTabID ? 8192 : 2048
            var bytes = Data(rawURL.utf8.prefix(urlLimit))
            // Dropping an incomplete final scalar preserves the byte limit and URL text.
            while String(data: bytes, encoding: .utf8) == nil { bytes.removeLast() }
            return .init(id: id, title: Self.boundedMetadata($0["title"] as? String ?? "", bytes: 256),
                         url: String(decoding: bytes, as: UTF8.self), urlTruncated: rawURL.utf8.count > urlLimit)
        }.sorted { $0.id < $1.id }
    }

    private static func boundedMetadata(_ value: String, bytes: Int) -> String {
        let clean = String(value.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined())
        return String(decoding: clean.utf8.prefix(bytes), as: UTF8.self)
    }

    /// WebKit bypasses SOCKS for loopback even when failover is disabled.
    /// Keep a visible, disposable Chrome context pinned to a single SSH tunnel.
    public typealias AgentTunnel = @Sendable (NWConnection) async throws -> Void
    private var agentTab: String?

    public static func showAgentPage(_ url: URL, tunnel: @escaping AgentTunnel) async throws {
        let profile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let browser = DedicatedChromeBackend(testProfile: profile, allowLoopback: false)
        defer { try? FileManager.default.removeItem(at: profile) }
        do {
            try await browser.openAgentPage(url, tunnel: tunnel)
            await browser.waitForWindow()
        } catch {
            await browser.shutdown()
            throw error
        }
    }

    private func waitForWindow() async {
        let child = pipe
        await receiver?.value
        _ = await child?.waitForExit()
    }

    func openAgentPage(_ url: URL, headless: Bool = false, tunnel: @escaping AgentTunnel) async throws {
        guard pipe == nil, AgentLink.handles(url), let endpoint = BrowserDestination(url: url) else {
            throw Failure.invalidTab
        }
        authorization = { true }
        defer { authorization = nil }
        try await connect(agent: (endpoint, tunnel), headless: headless)
        let result = try await call("Target.createTarget", params: targetParameters(url: url.absoluteString))
        guard let id = result["targetId"] as? String else { throw Failure.launchFailed }
        agentTab = id
        _ = try await call("Target.setDiscoverTargets", params: ["discover": true])
        _ = try await call("Target.activateTarget", params: ["targetId": id])
    }

    private func connect(agent: (BrowserDestination, AgentTunnel)? = nil, headless: Bool = true) async throws {
        if pipe != nil { return }
        if let testPipe {
            startReceiving(testPipe)
            _ = try await call("Browser.getVersion", timeout: .seconds(15))
            return
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw Failure.unavailable }
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard !hasLiveProfileLock() else { throw Failure.protocolError("This dedicated Chrome profile is already running.") }
        let proxy = try ChromeNetworkProxy(agent: agent) { [weak self] in await self?.approvedLocalAddress($0) }
        let port = try await proxy.start()
        let proxyServer = "socks5://127.0.0.1:\(port)"
        do {
            guard let authorization, await authorization(), !Task.isCancelled else {
                throw Failure.protocolError("Pane ownership changed.")
            }
            let pipe = try ChromeDebugPipe.launch(executable: executable, arguments: [
                headless ? "--headless=new" : "--no-startup-window", "--user-data-dir=\(profile.path)", "--remote-debugging-pipe",
                "--proxy-server=\(proxyServer)", "--proxy-bypass-list=<-loopback>",
                "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1",
                "--disable-quic", "--force-webrtc-ip-handling-policy=disable_non_proxied_udp",
                "--disable-extensions", "--disable-background-networking",
                "--no-first-run", "--no-default-browser-check", "--window-size=1024,768"
            ] + (headless ? ["about:blank"] : []))
            self.proxy = proxy
            startReceiving(pipe)
            do {
                _ = try await call("Browser.getVersion", timeout: .seconds(15))
                // Pin the proxy in the network context. Machine proxy policy can
                // override Chrome's command-line proxy settings.
                let result = try await call("Target.createBrowserContext",
                    params: ["proxyServer": proxyServer, "proxyBypassList": "<-loopback>", "disposeOnDetach": true])
                guard let contextID = result["browserContextId"] as? String else { throw Failure.launchFailed }
                browserContextID = contextID
                if agent == nil { _ = try await call("Target.createTarget", params: targetParameters(url: "about:blank")) }
            } catch {
                lostPipe(pipe)
                throw error
            }
        } catch {
            proxy.stop()
            throw error
        }
    }

    private func approvedLocalAddress(_ destination: BrowserDestination) async -> String? {
        if testLocalAccess, destination.isLoopback { return destination.host }
        return await localAccess?(destination)
    }

    private func hasLiveProfileLock() -> Bool {
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path),
              let raw = destination.split(separator: "-").last, let pid = Int32(raw), pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private func startReceiving(_ pipe: ChromeDebugPipe) {
        self.pipe = pipe
        receiver = Task { [weak self] in
            var buffered = Data()
            receiveLoop: while !Task.isCancelled, let chunk = try? await pipe.read() {
                guard !chunk.isEmpty else { break }
                buffered.append(chunk)
                while let terminator = buffered.firstIndex(of: 0) {
                    let message = Data(buffered[..<terminator])
                    buffered.removeSubrange(...terminator)
                    guard message.count <= 2 * 1024 * 1024 else { break receiveLoop }
                    await self?.received(message)
                }
                if buffered.count > 2 * 1024 * 1024 { break }
            }
            await self?.lostPipe(pipe)
        }
    }

    private func lostPipe(_ pipe: ChromeDebugPipe) {
        guard self.pipe === pipe else { return }
        self.pipe = nil
        browserContextID = nil
        receiver?.cancel()
        receiver = nil
        pipe.stop()
        proxy?.stop()
        proxy = nil
        sessionID = nil; selectedTabID = nil; latestFrame = nil
        canGoBack = nil; canGoForward = nil; navigationHistoryDirty = false
        let entries = pending.values; pending.removeAll()
        for entry in entries { entry.timeout.cancel(); entry.send?.cancel(); entry.continuation.resume(throwing: Failure.disconnected) }
    }

    private func call(_ method: String, params: [String: Any] = [:], session: String? = nil, checkAuthorization: Bool = true, timeout: Duration = .seconds(5), offer: (id: UUID, url: String)? = nil) async throws -> [String: Any] {
        if checkAuthorization {
            try Task.checkCancellation()
            guard let authorization, await authorization() else { throw Failure.protocolError("Pane ownership changed.") }
            try Task.checkCancellation()
            if let session, session != sessionID { throw Failure.invalidTab }
        }
        guard let pipe else { throw Failure.disconnected }
        guard pending.count < 8 else { throw Failure.busy }
        nextID += 1
        let id = nextID
        var envelope: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { envelope["sessionId"] = session }
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let reply: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let deadline = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    if !Task.isCancelled { await self?.expireCommand(id: id, pipe: pipe) }
                }
                pending[id] = Pending(continuation: continuation, timeout: deadline, send: nil, offer: offer)
                pending[id]?.send = Task { [weak self] in
                    await self?.sendCommand(id: id, data: data, pipe: pipe, session: session, checkAuthorization: checkAuthorization)
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelCommand(id: id, pipe: pipe) }
        }
        if Task.isCancelled {
            // Closing the debugging pipe detaches a target even when its attach
            // response arrived after the viewer went away.
            lostPipe(pipe)
            throw CancellationError()
        }
        guard let json = try JSONSerialization.jsonObject(with: reply) as? [String: Any] else { throw Failure.disconnected }
        if let error = json["error"] as? [String: Any] { throw Failure.protocolError(String(describing: error["message"] ?? "CDP error")) }
        return json["result"] as? [String: Any] ?? [:]
    }

    private func sendCommand(id: Int, data: Data, pipe: ChromeDebugPipe, session: String?, checkAuthorization: Bool) async {
        var preparedOffer: UUID?
        var sent = false
        do {
            try Task.checkCancellation()
            if checkAuthorization {
                guard let authorization, await authorization() else { throw Failure.protocolError("Pane ownership changed.") }
                if let session, session != sessionID { throw Failure.invalidTab }
            }
            try Task.checkCancellation()
            guard pending[id] != nil, self.pipe === pipe else { return }
            if let offer = pending[id]?.offer {
                try offerLaunches.dispatched(offer.id, url: offer.url)
                preparedOffer = offer.id
                // Persisting the receipt can outlive pane ownership or request cancellation.
                guard let authorization, await authorization() else { throw Failure.protocolError("Pane ownership changed.") }
            }
            try Task.checkCancellation()
            guard pending[id] != nil, self.pipe === pipe else { throw Failure.disconnected }
            sent = true
            try await pipe.send(data)
        } catch {
            if let preparedOffer, !sent { try? offerLaunches.abandonUnsent(preparedOffer) }
            fail(id, error: error)
        }
    }

    private func expireCommand(id: Int, pipe: ChromeDebugPipe) {
        guard pending[id] != nil else { return }
        lostPipe(pipe)
    }

    private func cancelCommand(id: Int, pipe: ChromeDebugPipe) {
        guard pending[id] != nil else { return }
        // This also releases successful but not-yet-observed CDP attachments.
        lostPipe(pipe)
    }

    private func fail(_ id: Int, error: Error) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.timeout.cancel(); entry.send?.cancel(); entry.continuation.resume(throwing: error)
    }

    private func received(_ data: Data) async {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        if let id = json["id"] as? Int, let entry = pending.removeValue(forKey: id) {
            if let offer = entry.offer, let result = json["result"] as? [String: Any], let tabID = result["targetId"] as? String {
                // Save the receipt before resuming a task that may already be cancelled.
                try? offerLaunches.created(offer.id, tabID: tabID)
            }
            entry.timeout.cancel(); entry.send?.cancel(); entry.continuation.resume(returning: data); return
        }
        if let agentTab, json["method"] as? String == "Target.targetDestroyed",
           (json["params"] as? [String: Any])?["targetId"] as? String == agentTab {
            self.agentTab = nil
            Task { await shutdown() }
            return
        }
        guard let method = json["method"] as? String,
              let eventSession = json["sessionId"] as? String, eventSession == sessionID else { return }
        if method == "Page.navigatedWithinDocument" {
            navigationHistoryDirty = true
            return
        }
        if method == "Page.frameNavigated" {
            if let frame = (json["params"] as? [String: Any])?["frame"] as? [String: Any], frame["parentId"] == nil {
                navigationHistoryDirty = true
            }
            return
        }
        guard method == "Page.screencastFrame", let tabID = selectedTabID,
              let params = json["params"] as? [String: Any], let ackID = params["sessionId"] as? Int else { return }
        var pushedFrame: ChromeTabFrame?
        if let metadata = params["metadata"] as? [String: Any],
           metadata["deviceWidth"] as? Double == Double(viewportWidth),
           metadata["deviceHeight"] as? Double == Double(viewportHeight),
           let encoded = params["data"] as? String, encoded.utf8.count <= (Self.maximumCaptureJPEGBytes + 2) / 3 * 4,
           let capture = Data(base64Encoded: encoded), capture.count <= Self.maximumCaptureJPEGBytes,
           let jpeg = Self.boundedViewportJPEG(capture, width: viewportWidth, height: viewportHeight) {
            sequence &+= 1
            let frame = ChromeTabFrame(tabID: tabID, jpeg: jpeg, sequence: sequence,
                                       width: viewportWidth, height: viewportHeight, viewportID: viewportID)
            latestFrame = frame
            pushedFrame = frame
        }
        // ACK after replacing the one-frame cache, including when an oversized frame is dropped.
        nextID += 1
        if let pipe, let ack = try? JSONSerialization.data(withJSONObject: ["id": nextID, "method": "Page.screencastFrameAck", "params": ["sessionId": ackID], "sessionId": eventSession]) {
            try? await pipe.send(ack)
        }
        if let pushedFrame {
            // Non-blocking enqueue onto the single-slot latest-frame-wins pump
            // so `received(_:)` never deadlocks awaiting broker revocation/stopCapture.
            framePushContinuation?.yield(pushedFrame)
        }
    }

    private static func boundedViewportJPEG(_ jpeg: Data, width: Int, height: Int) -> Data? {
        // Chrome can label an old render buffer with new device metrics during resize.
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == width,
              properties[kCGImagePropertyPixelHeight] as? Int == height else { return nil }
        if jpeg.count <= ChromeTabFrame.maximumJPEGBytes { return jpeg }
        // Dimensions are checked before decoding, bounding the bitmap to the allowed viewport.
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        for quality in [0.5, 0.35, 0.2] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= ChromeTabFrame.maximumJPEGBytes {
                return output as Data
            }
        }
        return nil
    }
}
#endif

#if os(macOS)
/// An inherited full-duplex Unix stream. Chrome reads on FD 3 and writes on FD 4.
/// Neither endpoint has an address or a listening socket.
final class ChromeDebugPipe: Sendable {
    private let file: FileHandle
    private let reader = DispatchQueue(label: "graftty.chrome.cdp.read")
    private let writer = DispatchQueue(label: "graftty.chrome.cdp.write")
    private let child: ChromeChildProcess?

    private init(_ descriptor: Int32, child: ChromeChildProcess? = nil) {
        file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        self.child = child
    }

    private static func pair() throws -> (Int32, Int32) {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { throw failure(errno) }
        defer { descriptors.forEach { _ = close($0) } }
        // Keep source descriptors outside the FD 3/4 range for spawn's dup2 actions.
        let parent = fcntl(descriptors[0], F_DUPFD_CLOEXEC, 5)
        guard parent >= 0 else { throw failure(errno) }
        let child = fcntl(descriptors[1], F_DUPFD_CLOEXEC, 5)
        guard child >= 0 else {
            let error = failure(errno)
            close(parent)
            throw error
        }
        var enabled: Int32 = 1
        guard setsockopt(parent, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(child, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            let error = failure(errno)
            close(parent)
            close(child)
            throw error
        }
        return (parent, child)
    }

    static func testPair() throws -> (ChromeDebugPipe, ChromeDebugPipe) {
        let (one, two) = try pair()
        return (ChromeDebugPipe(one), ChromeDebugPipe(two))
    }

    static func launch(executable: URL, arguments: [String]) throws -> ChromeDebugPipe {
        let (parent, child) = try pair()
        defer { close(child) }
        do {
            var actions: posix_spawn_file_actions_t?
            try check(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try check(posix_spawn_file_actions_adddup2(&actions, child, 3))
            try check(posix_spawn_file_actions_adddup2(&actions, child, 4))
            for fd in 0...2 {
                try check(posix_spawn_file_actions_addopen(&actions, Int32(fd), "/dev/null", O_RDWR, 0))
            }
            var attributes: posix_spawnattr_t?
            try check(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            try check(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)))
            var argv = ([executable.path] + arguments).map { strdup($0) }
            defer { argv.forEach { free($0) } }
            guard argv.allSatisfy({ $0 != nil }) else { throw failure(ENOMEM) }
            argv.append(nil)
            var pid: pid_t = 0
            var envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
            defer { envp.forEach { free($0) } }
            guard envp.allSatisfy({ $0 != nil }) else { throw failure(ENOMEM) }
            envp.append(nil)
            try check(posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp))
            return ChromeDebugPipe(parent, child: ChromeChildProcess(pid: pid))
        } catch {
            close(parent)
            throw error
        }
    }

    func read() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            reader.async { [file] in
                var bytes = Data(count: 64 * 1024)
                let count = bytes.withUnsafeMutableBytes { buffer in
                    var count: Int
                    repeat { count = Darwin.read(file.fileDescriptor, buffer.baseAddress, buffer.count) }
                    while count == -1 && errno == EINTR
                    return count
                }
                if count < 0 { continuation.resume(throwing: Self.failure(errno)) }
                else { continuation.resume(returning: bytes.prefix(count)) }
            }
        }
    }

    func send(_ message: Data) async throws {
        var frame = message
        frame.append(0)
        let bytes = frame
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writer.async { [file] in
                continuation.resume(with: Result { try file.write(contentsOf: bytes) })
            }
        }
    }

    func stop() {
        _ = Darwin.shutdown(file.fileDescriptor, SHUT_RDWR)
        child?.scheduleTermination()
    }

    func waitForExit() async -> Bool {
        guard let child else { return true }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: child.waitForExit())
            }
        }
    }

    private static func check(_ code: Int32) throws {
        guard code == 0 else { throw failure(code) }
    }

    private static func failure(_ code: Int32) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}

/// Reap and signal the exact child under one lock. Once reaped, its PID can be
/// assigned to another process and must never be signalled again.
private final class ChromeChildProcess: @unchecked Sendable {
    private let lock = NSLock()
    private let exit = DispatchGroup()
    private let watcher: any DispatchSourceProcess
    private var pid: pid_t?
    private var terminationScheduled = false

    init(pid: pid_t) {
        self.pid = pid
        watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        exit.enter()
        watcher.setEventHandler { [self] in reap() }
        watcher.activate()
        // The child can exit before the process source has registered.
        reap()
    }

    private func reap() {
        lock.withLock {
            guard let pid else { return }
            var result: pid_t
            repeat { result = waitpid(pid, nil, WNOHANG) } while result == -1 && errno == EINTR
            guard result == pid || (result == -1 && errno == ECHILD) else { return }
            self.pid = nil
            watcher.setEventHandler(handler: nil)
            watcher.cancel()
            exit.leave()
        }
    }

    func scheduleTermination() {
        let schedule = lock.withLock {
            guard pid != nil, !terminationScheduled else { return false }
            terminationScheduled = true
            return true
        }
        guard schedule else { return }
        DispatchQueue.global().async { [self] in
            if exit.wait(timeout: .now() + 1) == .timedOut { signal(SIGTERM) }
            if exit.wait(timeout: .now() + 2) == .timedOut { signal(SIGKILL) }
        }
    }

    func waitForExit() -> Bool { exit.wait(timeout: .now() + 4) == .success }

    private func signal(_ number: Int32) {
        lock.withLock {
            if let pid { _ = kill(pid, number) }
        }
    }
}

#endif

#if os(macOS)
/// Chrome has no DIRECT fallback. This SOCKS endpoint resolves each CONNECT
/// and dials the exact address it checked, including for redirect destinations.
private final class ChromeNetworkProxy: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "graftty.chrome.egress")
    private let authorizeLocal: ChromeLocalDestinationAuthorization
    private let registryOwner = UUID()
    private var ready: CheckedContinuation<UInt16, Error>?
    private var connections: [UUID: NWConnection] = [:]
    private var localConnections: Set<UUID> = []
    private var stopped = false

    private let agent: (BrowserDestination, DedicatedChromeBackend.AgentTunnel)?

    init(agent: (BrowserDestination, DedicatedChromeBackend.AgentTunnel)? = nil,
         authorizeLocal: @escaping ChromeLocalDestinationAuthorization) throws {
        self.agent = agent
        self.authorizeLocal = authorizeLocal
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    guard !self.stopped else { continuation.resume(throwing: CancellationError()); return }
                    self.ready = continuation
                    self.listener.stateUpdateHandler = { [weak self] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard let port = self.listener.port?.rawValue else { self.stopOnQueue(); return }
                            ChromeDebugPortRegistry.shared.register(port: Int(port), owner: self.registryOwner)
                            self.ready?.resume(returning: port)
                            self.ready = nil
                        case .failed(let error):
                            self.ready?.resume(throwing: error)
                            self.ready = nil
                            self.stopOnQueue()
                        case .cancelled: self.stopOnQueue()
                        default: break
                        }
                    }
                    self.listener.newConnectionHandler = { [weak self] connection in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                    self.listener.start(queue: self.queue)
                    self.queue.asyncAfter(deadline: .now() + 10) { [weak self] in
                        guard let self, self.ready != nil else { return }
                        self.stopOnQueue()
                    }
                }
            }
        } onCancel: { stop() }
    }

    func stop() { queue.async { self.stopOnQueue() } }

    func closeLocalConnections() {
        queue.async {
            for id in self.localConnections { self.connections[id]?.cancel() }
        }
    }

    private func stopOnQueue() {
        guard !stopped else { return }
        stopped = true
        ready?.resume(throwing: DedicatedChromeBackend.Failure.disconnected)
        ready = nil
        listener.cancel()
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        localConnections.removeAll()
        ChromeDebugPortRegistry.shared.unregister(owner: registryOwner)
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, connections.count < 64 else { connection.cancel(); return }
        let id = UUID()
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                self?.connections[id] = nil
                self?.localConnections.remove(id)
            default: break
            }
        }
        connection.start(queue: queue)
        let handshakeDeadline = DispatchWorkItem { connection.cancel() }
        queue.asyncAfter(deadline: .now() + 15, execute: handshakeDeadline)
        Task {
            var handedOff = false
            defer { handshakeDeadline.cancel(); if !handedOff { connection.cancel() } }
            do {
                let destination = try await Self.readDestination(connection)
                if let agent, destination.isLoopback {
                    guard destination == agent.0 else { throw DedicatedChromeBackend.Failure.invalidTab }
                    // The SSH bridge sends SOCKS success only after host authorization.
                    try await agent.1(connection)
                    handedOff = true
                    return
                }
                if destination.numericHost != nil && !destination.isPublicAddress {
                    // Track an in-flight local connection before checking authorization,
                    // so clearing the viewer also cancels suspended handshakes.
                    await withCheckedContinuation { continuation in
                        queue.async {
                            if self.connections[id] != nil { self.localConnections.insert(id) }
                            continuation.resume()
                        }
                    }
                }
                let endpoints = await Self.allowedEndpoints(destination, authorizeLocal: authorizeLocal)
                guard !endpoints.isEmpty else {
                    try await Self.send(Data([5, 2, 0, 1, 0, 0, 0, 0, 0, 0]), to: connection)
                    return
                }
                let target = try await Self.connect(endpoints, on: queue)
                defer { target.cancel() }
                try await Self.send(Data([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]), to: connection)
                handshakeDeadline.cancel()
                try await withThrowingTaskGroup(of: Void.self) { group in
                    group.addTask { try await Self.relay(from: connection, to: target) }
                    group.addTask { try await Self.relay(from: target, to: connection) }
                    defer { connection.cancel(); target.cancel() }
                    try await group.waitForAll()
                }
            } catch {}
        }
    }

    static func allowedEndpoints(_ destination: BrowserDestination,
                                 authorizeLocal: ChromeLocalDestinationAuthorization) async -> [NWEndpoint] {
        guard !destination.isBlocked, !ChromeDebugPortRegistry.shared.contains(port: Int(destination.port)),
              let port = NWEndpoint.Port(rawValue: destination.port) else { return [] }
        if let numericHost = destination.numericHost {
            if destination.isPublicAddress { return [.hostPort(host: NWEndpoint.Host(numericHost), port: port)] }
            guard let approved = await authorizeLocal(destination),
                  let pinned = BrowserDestination(host: approved, port: Int(destination.port)),
                  !pinned.isBlocked, let host = pinned.numericHost,
                  destination.isLoopback ? pinned.isLoopback : pinned == destination else { return [] }
            let first = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
            return pinned.usesLocalhostName ? [first, .hostPort(host: "::1", port: port)] : [first]
        }
        // Connect to the approved address directly so DNS cannot change the destination.
        let publicIP = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global().async {
                continuation.resume(returning: publicAddress(for: destination))
            }
        }
        guard let publicIP else { return [] }
        return [.hostPort(host: NWEndpoint.Host(publicIP), port: port)]
    }

    private static func connect(_ endpoints: [NWEndpoint], on queue: DispatchQueue) async throws -> NWConnection {
        for endpoint in endpoints {
            let tcp = NWProtocolTCP.Options()
            tcp.connectionTimeout = 10
            let connection = NWConnection(to: endpoint, using: NWParameters(tls: nil, tcp: tcp))
            do {
                try await start(connection, on: queue)
                return connection
            } catch { connection.cancel() }
        }
        throw DedicatedChromeBackend.Failure.disconnected
    }

    private static func publicAddress(for destination: BrowserDestination) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var head: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(destination.host, nil, &hints, &head) == 0, let head else { return nil }
        defer { freeaddrinfo(head) }
        var next: UnsafeMutablePointer<addrinfo>? = head
        while let address = next {
            next = address.pointee.ai_next
            var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address.pointee.ai_addr, address.pointee.ai_addrlen, &name, socklen_t(name.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if let resolved = BrowserDestination(host: ip, port: Int(destination.port)), resolved.isPublicAddress {
                return resolved.numericHost
            }
        }
        return nil
    }

    private static func readDestination(_ connection: NWConnection) async throws -> BrowserDestination {
        let greeting = try await read(2, from: connection)
        guard greeting[0] == 5, greeting[1] > 0,
              try await read(Int(greeting[1]), from: connection).contains(0) else {
            throw DedicatedChromeBackend.Failure.disconnected
        }
        try await send(Data([5, 0]), to: connection)
        let header = try await read(4, from: connection)
        guard header.prefix(3) == [5, 1, 0] else { throw DedicatedChromeBackend.Failure.disconnected }
        let host: String
        switch header[3] {
        case 1: host = try await read(4, from: connection).map(String.init).joined(separator: ".")
        case 3:
            let length = try await read(1, from: connection)
            host = String(decoding: try await read(Int(length[0]), from: connection), as: UTF8.self)
        case 4:
            guard let address = IPv6Address(Data(try await read(16, from: connection))) else {
                throw DedicatedChromeBackend.Failure.disconnected
            }
            host = address.debugDescription
        default: throw DedicatedChromeBackend.Failure.disconnected
        }
        let port = try await read(2, from: connection)
        guard let destination = BrowserDestination(host: host, port: Int(port[0]) * 256 + Int(port[1])) else {
            throw DedicatedChromeBackend.Failure.disconnected
        }
        return destination
    }

    private static func read(_ count: Int, from connection: NWConnection) async throws -> [UInt8] {
        guard count > 0 else { return [] }
        let (bytes, _) = try await receive(from: connection, minimum: count, maximum: count)
        guard bytes?.count == count, let bytes else { throw DedicatedChromeBackend.Failure.disconnected }
        return Array(bytes)
    }

    private static func receive(from connection: NWConnection, minimum: Int, maximum: Int) async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { bytes, _, eof, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: (bytes, eof)) }
            }
        }
    }

    private static func send(_ data: Data?, to connection: NWConnection, eof: Bool = false) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, contentContext: eof ? .finalMessage : .defaultMessage,
                            isComplete: true, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume() }
            })
        }
    }

    private static func relay(from source: NWConnection, to target: NWConnection) async throws {
        do {
            while true {
                let (bytes, eof) = try await receive(from: source, minimum: 1, maximum: 64 * 1024)
                if let bytes, !bytes.isEmpty { try await send(bytes, to: target) }
                if eof { try await send(nil, to: target, eof: true); return }
            }
        } catch {
            source.cancel()
            target.cancel()
            throw error
        }
    }

    private static func start(_ target: NWConnection, on queue: DispatchQueue) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            target.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    target.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error), .waiting(let error):
                    target.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                case .cancelled:
                    target.stateUpdateHandler = nil
                    continuation.resume(throwing: CancellationError())
                default: break
                }
            }
            target.start(queue: queue)
        }
    }
}
#endif
