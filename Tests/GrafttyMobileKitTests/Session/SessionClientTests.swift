#if canImport(UIKit)
import Foundation
import GhosttyTerminal
import Testing
import UIKit
import SwiftUI
@testable import GrafttyMobileKit
import GrafttyProtocol
import GrafttyRemoteClient

@Suite
@MainActor
struct SessionClientTests {
    private actor StartupGridCapture {
        var grids: [DisplayGrid?] = []
        func record(_ grid: DisplayGrid?) { grids.append(grid) }
    }

    @Test("@spec IOS-4.68: When a fullscreen mobile terminal first connects, the application shall wait for its confirmed physical viewport and pass that grid to the transport before shell startup, while cancellation before confirmation shall prevent the dial.", .timeLimit(.minutes(1)), arguments: [false, true])
    func startupDialWaitsForPhysicalViewport(cancel: Bool) async throws {
        let capture = StartupGridCapture()
        let client = SessionClient(sessionName: "startup", webSocketFactory: { FakeWS() },
            webSocketFactoryWithInitialGrid: { grid in
                await capture.record(grid)
                return FakeWS()
            })
        defer { client.stop() }
        client.start()
        // The parser's initial callback alone must not admit a placeholder grid.
        primeViewport(client, columns: 1, rows: 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await capture.grids.isEmpty)
        if cancel { client.stop() }
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 117, rows: 43,
            widthPixels: 1404, heightPixels: 1032, cellWidthPixels: 12, cellHeightPixels: 24))
        for _ in 0..<100 {
            if await !capture.grids.isEmpty { break }
            if cancel { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await capture.grids == (cancel ? [] : [try DisplayGrid(cols: 117, rows: 43)]))
    }

    @Test("A retained follower reconnect reuses its confirmed physical viewport without waiting on the scaled canvas", .timeLimit(.minutes(1)))
    func followerReconnectRetainsStartupViewport() async throws {
        let capture = StartupGridCapture()
        let client = SessionClient(sessionName: "startup", webSocketFactory: { FakeWS() },
            webSocketFactoryWithInitialGrid: { grid in await capture.record(grid); return FakeWS() })
        defer { client.stop() }
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 117, rows: 43,
            widthPixels: 1404, heightPixels: 1032, cellWidthPixels: 12, cellHeightPixels: 24))
        client.start()
        for _ in 0..<100 {
            if await capture.grids.count == 1 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await capture.grids.count == 1)
        client.handleTextFrame(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: .init("desktop"), ownerKind: .mac, cols: 80, rows: 24)).encoded())
        client.suspend()
        client.resume()
        for _ in 0..<100 {
            if await capture.grids.count == 2 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await capture.grids.count == 2)
    }

    @Test("Physical layout confirmed during suspension remains available when the terminal resumes", .timeLimit(.minutes(1)))
    func initialPhysicalViewportSurvivesSuspension() async throws {
        let capture = StartupGridCapture()
        let client = SessionClient(sessionName: "startup", webSocketFactory: { FakeWS() },
            webSocketFactoryWithInitialGrid: { grid in await capture.record(grid); return FakeWS() })
        defer { client.stop() }
        client.start()
        client.suspend()
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 117, rows: 43,
            widthPixels: 1404, heightPixels: 1032, cellWidthPixels: 12, cellHeightPixels: 24))
        client.resume()
        for _ in 0..<100 {
            if await !capture.grids.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(await capture.grids == [try DisplayGrid(cols: 117, rows: 43)])
    }

    @Test("""
    @spec IOS-7.15: When a fullscreen mobile terminal seeds a cached or estimated initial viewport before starting, `SessionClient` shall start `openTerminalSession` immediately in parallel with view mount rather than blocking on `initialViewportWaiter`, and adopt the confirmed physical viewport once layout completes.
    """, .timeLimit(.minutes(1)))
    func seededInitialViewportStartsOpenImmediatelyAndAdoptsConfirmedLayout() async throws {
        let capture = StartupGridCapture()
        let ws = FakeWS()
        let client = SessionClient(
            sessionName: "cold-open",
            webSocketFactory: { ws },
            webSocketFactoryWithInitialGrid: { grid in
                await capture.record(grid)
                return ws
            }
        )
        defer { client.stop() }
        client.seedInitialViewport(cols: 90, rows: 32)
        client.start()
        for _ in 0..<100 {
            if await !capture.grids.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        // Dial started immediately with seeded geometry before physicalViewportDidBecomeReady fired.
        #expect(await capture.grids == [try DisplayGrid(cols: 90, rows: 32)])

        let clientID = try await waitForHelloClientID(ws)
        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 90, rows: 32, epoch: 1)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        ws.clearSent()

        // Pre-layout placeholder resize (1x1) before physicalViewportDidBecomeReady
        // must NOT trigger a premature ownerResize on the live PTY.
        primeViewport(client, columns: 1, rows: 1)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!envelopes(ws).contains {
            if case .ownerResize = $0 { return true }
            return false
        })

        // Once UIKit layout confirms the real physical viewport, ownerResize reconciles it.
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 102, rows: 38,
            widthPixels: 1224, heightPixels: 912,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        try await waitUntil("confirmed physical viewport sent as ownerResize") {
            envelopes(ws).contains {
                if case .ownerResize(_, _, let cols, let rows, _, _) = $0 {
                    return cols == 102 && rows == 38
                }
                return false
            }
        }
    }

    @Test("@spec AGENT-6.145: When a mobile conversation restarts with the same terminal name, the application shall discard the retained previous-assignment client before attaching even if its process-end event has not arrived.")
    func resumedAssignmentReplacesLiveRetainedClient() {
        let pool = RetainedPaneClientPool<RetainedMobilePane>(capacity: 2)
        let key = RetainedPaneClientPool<RetainedMobilePane>.Key(hostID: UUID(), sessionName: "same-session")
        let old = pool.acquire(key) {
            RetainedMobilePane(client: SessionClient(sessionName: "same-session", webSocketFactory: { DelayedReceiveWS() }), assignmentID: "old")
        }
        defer { pool.remove(key) }
        #expect(old.client.connectionState != .ended)
        #expect(!RetainedMobilePane.discardPreviousAssignment(from: pool, key: key, assignmentID: "old"))
        #expect(pool.cached(key) === old)
        #expect(RetainedMobilePane.discardPreviousAssignment(from: pool, key: key, assignmentID: "new"))
        #expect(pool.cached(key) == nil)
        let new = pool.acquire(key) {
            RetainedMobilePane(client: SessionClient(sessionName: "same-session", webSocketFactory: { DelayedReceiveWS() }), assignmentID: "new")
        }
        #expect(new !== old)
        #expect(!RetainedMobilePane.discardPreviousAssignment(from: pool, key: key, assignmentID: "new"))
    }

    @Test("The production reconnect backoff doubles from 1s to a 30s cap over six attempts")
    func productionBackoffScheduleDoublesToCap() {
        #expect(SessionClient.productionBackoffSchedule() == [1, 2, 4, 8, 16, 30])
    }

    @Test("@spec IOS-5.13: When a follower receives output after a viewport resize callback, the application shall confirm native parser grid readiness before parsing that output, even if the callback already reports the target dimensions.")
    func resizeCallbackDoesNotBypassNativeGridReadiness() async throws {
        let ws = DelayedReceiveWS()
        let renderer = PagingRenderer()
        renderer.holdResize = true
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        primeViewport(client, columns: 120, rows: 50)
        client.start()
        defer {
            renderer.resizeContinuation?.resume()
            renderer.resizeContinuation = nil
            client.stop()
            ws.fail(CancellationError())
        }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac,
            cols: 120, rows: 50)
        ws.deliver(.text(WebControlEnvelope.ownership(snapshot).encoded()))
        try await waitUntil("follower output receive") { ws.receiveCalls == 2 }
        ws.deliver(.binary(Data("last column".utf8)))
        try await waitUntil("native grid confirmation") {
            renderer.resizeContinuation != nil || ws.receiveCalls == 3
        }
        #expect(renderer.resizeContinuation != nil)
        #expect(ws.receiveCalls == 2)
        renderer.resizeContinuation?.resume()
        renderer.resizeContinuation = nil
        try await waitUntil("output received after grid readiness") { ws.receiveCalls == 3 }
        #expect(renderer.resized == [.init(cols: 120, rows: 50)])
    }
    @Test("@spec IOS-5.10: When a non-paged mobile follower receives a grid announcement, the application shall drain earlier terminal output before publishing that grid to layout.")
    func nonPagedGridAnnouncementDrainsEarlierOutput() async throws {
        let ws = DelayedReceiveWS()
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        let first = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac,
            cols: 120, rows: 50, epoch: 1, revision: 1)
        ws.deliver(.text(WebControlEnvelope.ownership(first).encoded()))
        try await waitUntil("initial grid") { ws.receiveCalls == 2 }
        ws.deliver(.binary(Data("earlier output".utf8)))
        try await waitUntil("earlier output queued") { ws.receiveCalls == 3 }
        renderer.holdFlush = true
        let next = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac,
            cols: 80, rows: 30, epoch: 1, revision: 2)
        ws.deliver(.text(WebControlEnvelope.ownership(next).encoded()))
        try await waitUntil("grid drain") { renderer.flushContinuation != nil || ws.receiveCalls == 4 }
        #expect(renderer.flushContinuation != nil)
        #expect(client.authoritativeGrid == .init(cols: 120, rows: 50))
        #expect(ws.receiveCalls == 3)
        renderer.flushContinuation?.resume()
        renderer.flushContinuation = nil
        try await waitUntil("drained grid published") { ws.receiveCalls == 4 }
        #expect(client.authoritativeGrid == .init(cols: 80, rows: 30))
    }

    @Test("@spec IOS-5.11: When a mobile transport is suspended while draining output for a grid announcement, the application shall reject that announcement after a replacement transport starts.")
    func cancelledGridDrainCannotReplaceResumedGrid() async throws {
        let first = DelayedReceiveWS()
        let second = DelayedReceiveWS()
        let sockets = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sockets.next() }, pagedRenderer: renderer)
        client.start()
        defer {
            renderer.flushContinuation?.resume()
            renderer.flushContinuation = nil
            client.stop(); first.fail(CancellationError()); second.fail(CancellationError())
        }
        try await waitUntil("initial receive") { first.receiveCalls == 1 }
        renderer.holdFlush = true
        let old = try ownershipSnapshot(ownerClientID: DisplayClientID("old"), ownerKind: .mac,
            cols: 120, rows: 50, epoch: 1)
        first.deliver(.text(WebControlEnvelope.ownership(old).encoded()))
        try await waitUntil("old grid drain") { renderer.flushContinuation != nil || first.receiveCalls == 2 }
        #expect(renderer.flushContinuation != nil)
        client.suspend()
        renderer.holdFlush = false
        client.resume()
        try await waitUntil("resumed receive") { second.receiveCalls == 1 }
        let current = try ownershipSnapshot(ownerClientID: DisplayClientID("current"), ownerKind: .mac,
            cols: 100, rows: 40, epoch: 1)
        second.deliver(.text(WebControlEnvelope.ownership(current).encoded()))
        try await waitUntil("resumed grid") { second.receiveCalls == 2 }
        renderer.flushContinuation?.resume()
        renderer.flushContinuation = nil
        try await waitUntil("cancelled grid drain completed") { renderer.completedFlushes == 2 }
        #expect(client.authoritativeGrid == .init(cols: 100, rows: 40))
        #expect(first.receiveCalls == 1)
    }

    @Test("@spec IOS-5.14: If a mobile terminal stalls while draining or flushing output, preparing a legacy grid, or importing history, then the application shall replace that terminal and retry its channel unless suspended or ended, ignoring late renderer completions.")
    func stalledControlFlushRecoversBeforeNextReceive() async throws {
        let first = DelayedReceiveWS()
        let second = DelayedReceiveWS()
        let sockets = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        renderer.holdFlush = true
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sockets.next() },
                                   backoffSchedule: [0.01], pagedRenderer: renderer, rendererTimeout: .milliseconds(100))
        let original = client.session
        let idle = DelayedReceiveWS()
        let sibling = SessionClient(sessionName: "idle", webSocketFactory: { idle }, rendererTimeout: .milliseconds(100))
        let idleSession = sibling.session
        sibling.start()
        client.start()
        defer {
            renderer.flushContinuation?.resume()
            sibling.stop(); idle.fail(CancellationError())
            client.stop(); first.fail(CancellationError()); second.fail(CancellationError())
        }
        try await waitUntil("initial receives") { first.receiveCalls == 1 && idle.receiveCalls == 1 }
        let old = try ownershipSnapshot(ownerClientID: DisplayClientID("old"), ownerKind: .mac,
            cols: 120, rows: 50, epoch: 9)
        first.deliver(.text(WebControlEnvelope.ownership(old).encoded()))
        try await waitUntil("held ownership flush") { renderer.flushContinuation != nil }
        first.fail(TerminalSessionClient.ClientError.channelClosed)
        renderer.holdFlush = false
        try await waitUntil("replacement receive", timeout: .seconds(2)) { second.receiveCalls == 1 }
        #expect(first.closed)
        #expect(first.receiveCalls == 1)
        #expect(client.session !== original)
        #expect(second.sent.contains { frame in
            guard case .text(let text) = frame,
                  case .hello = try? WebControlEnvelope.parse(Data(text.utf8)) else { return false }
            return true
        })
        second.deliver(.text(WebControlEnvelope.grid(cols: 90, rows: 30).encoded()))
        try await waitUntil("replacement grid") { second.receiveCalls == 2 }
        renderer.flushContinuation?.resume()
        renderer.flushContinuation = nil
        try await waitUntil("stale flush returned") { renderer.completedFlushes == 2 }
        try await expectNever("idle channel closed", for: .milliseconds(200)) { second.closed || idle.closed }
        #expect(sibling.session === idleSession)
        #expect(sibling.connectionState == .live)
        #expect(client.authoritativeGrid == .init(cols: 90, rows: 30))
        #expect(client.connectionState == .live)
    }

    @Test(arguments: ["suspend", "exit", "exit-suspend", "exit-reconnect"])
    func stalledFlushDoesNotReconnectAfterShutdown(reason: String) async throws {
        let first = DelayedReceiveWS()
        let second = DelayedReceiveWS()
        let sockets = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        renderer.holdFlush = true
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sockets.next() },
                                   backoffSchedule: [0.01], pagedRenderer: renderer, rendererTimeout: .milliseconds(100))
        client.start()
        defer {
            renderer.flushContinuation?.resume()
            client.stop(); first.fail(CancellationError()); second.fail(CancellationError())
        }
        try await waitUntil("initial receive") { first.receiveCalls == 1 }
        first.deliver(.text(WebControlEnvelope.grid(cols: 80, rows: 24).encoded()))
        try await waitUntil("held grid flush") { renderer.flushContinuation != nil }
        if reason == "suspend" {
            client.suspend()
        } else {
            first.fail(TerminalSessionClient.ClientError.sessionEnded(exitStatus: 7))
            if reason == "exit-suspend" {
                client.suspend()
                client.resume()
            } else if reason == "exit-reconnect" {
                client.forceReconnectNow()
            }
            try await waitUntil("process exit") { client.connectionState == .ended }
            #expect(client.terminalExitStatus == 7)
        }
        try await expectNever("retry after shutdown", for: .milliseconds(200)) { second.receiveCalls > 0 }
        #expect(first.closed)
    }

    @Test(arguments: ["resize", "legacy", "paged", "drain", "recovery", "history", "history-suspend"])
    func stalledRendererWorkReplacesOnlyFailedSession(operation: String) async throws {
        let paged = operation != "legacy" && operation != "resize"
        let first = DelayedReceiveWS(paged: paged, holdVisibility: operation == "paged")
        let second = DelayedReceiveWS(paged: paged)
        let sockets = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sockets.next() },
                                   backoffSchedule: [0.01], pagedRenderer: renderer, rendererTimeout: .milliseconds(150))
        let original = client.session
        client.start()
        defer {
            renderer.flushContinuation?.resume()
            renderer.resizeContinuation?.resume()
            renderer.importContinuation?.resume()
            first.releaseVisibility()
            client.stop(); first.fail(CancellationError()); second.fail(CancellationError())
        }
        try await waitUntil("initial receive") { first.receiveCalls == 1 }
        if paged {
            first.deliver(.paged(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
                ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false))))
        } else {
            first.deliver(.text(WebControlEnvelope.grid(cols: 80, rows: 24).encoded()))
        }
        try await waitUntil("initial grid") { first.receiveCalls == 2 }
        if operation == "history" || operation == "history-suspend" {
            renderer.nearTop = true
            renderer.holdImport = true
            await client.historyViewportDidChange()
            let request = try #require(first.sent.compactMap { frame -> PagedTerminalHistoryRequest? in
                guard case .text(let text) = frame,
                      case .history(let request) = try? PagedTerminalEnvelope.parse(text).request else { return nil }
                return request
            }.first)
            first.deliver(.paged(.page(.init(incarnation: request.incarnation, checkpointID: request.checkpointID,
                requestID: request.requestID, ordinal: request.ordinal, screen: request.screen, data: Data([1]), complete: true))))
            try await waitUntil("held import") { renderer.importContinuation != nil }
            if operation == "history-suspend" {
                client.suspend()
                client.resume()
            }
        } else if operation == "drain" {
            // Hold the parser before its flush starts so the drain itself must time out.
            client.outputBacklog.setBacklogged(true)
            first.deliver(.binary(Data([1])))
            try await waitUntil("decoupled receive") { first.receiveCalls == 3 }
            first.deliver(.paged(.grid(cols: 100, rows: 40)))
        } else {
            if operation == "paged" {
                client.setVisibility(.hidden)
                try await waitUntil("pending visibility") { first.visibilityPending }
            }
            if operation == "recovery" { client.paging?.invalidateHistory() }
            renderer.holdResize = operation == "resize"
            renderer.holdFlush = !renderer.holdResize
            first.deliver(.binary(Data([1, 2, 3])))
            try await waitUntil("held output") { renderer.resizeContinuation != nil || renderer.flushContinuation != nil }
        }
        try await waitUntil("replacement receive", timeout: .seconds(2)) { second.receiveCalls == 1 }
        #expect(first.closed)
        if operation == "history-suspend" {
            #expect(client.session === original)
        } else {
            #expect(client.session !== original)
        }
        #expect(client.lastResumeCursorForTesting == nil)
        renderer.holdFlush = false
        renderer.holdResize = false
        renderer.flushContinuation?.resume()
        renderer.flushContinuation = nil
        renderer.resizeContinuation?.resume()
        renderer.resizeContinuation = nil
        renderer.importContinuation?.resume()
        renderer.importContinuation = nil
        first.fail(TerminalSessionClient.ClientError.sessionEnded(exitStatus: 7))
        second.deliver(.text(WebControlEnvelope.grid(cols: 90, rows: 30).encoded()))
        try await waitUntil("new grid after late completion") { second.receiveCalls == 2 }
        #expect(client.authoritativeGrid == .init(cols: 90, rows: 30))
        #expect(client.connectionState == .live)
        if operation == "paged" {
            client.setVisibility(.visible)
            try await waitUntil("visible on replacement") {
                second.sent.contains(.text(WebControlEnvelope.visibility(.visible).encoded()))
            }
            first.releaseVisibility()
        }
        if paged {
            second.deliver(.paged(.checkpoint(.init(incarnation: 2, id: 2, cols: 90, rows: 30,
                ready: Data([2]), hasPrimaryHistory: false, hasAlternateHistory: false))))
            try await waitUntil("fresh checkpoint") { second.receiveCalls == 3 }
        }
        second.deliver(.binary(Data([4, 5])))
        try await waitUntil("replacement output credit") { second.consumedBytes > 0 }
        #expect(second.consumedBytes == 2)
        if paged { #expect(client.lastResumeCursorForTesting?.lastSeq == 2) }
    }

    @Test("@spec IOS-5.12: While a mobile follower has spare height above its live screen, the application shall display resident scrollback in that space while preserving the source grid.", .enabled(if: MobilePagedTerminalRenderer.isSupported))
    func previewShowsResidentHistoryWithoutChangingSourceGrid() async throws {
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac,
            cols: 120, rows: 24)
        let lines = (0..<60).map { String(format: "resident row %02d", $0) }
        let replay = "\u{1b}[2J\u{1b}[H" + lines.joined(separator: "\r\n")
        let ws = ImmediateReplayWS(frames: [.text(WebControlEnvelope.ownership(snapshot).encoded()), .binary(Data(replay.utf8))])
        let client = SessionClient(sessionName: "left", webSocketFactory: { ws }, role: .preview)
        let layout = PaneLayoutNode.split(direction: .horizontal, ratio: 0.5,
            left: .leaf(sessionName: "left", title: "Replay", attentionText: nil, isBusy: false, attentionSource: nil),
            right: .leaf(sessionName: "right", title: "Shell", attentionText: nil, isBusy: false, attentionSource: nil))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIHostingController(rootView: PaneLayoutView(layout: layout, baseConfig: "font-size = 11",
            previewClient: { $0 == "left" ? client : nil }, onSelect: { _ in }))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { client.stop(); window.isHidden = true }
        func containers(_ view: UIView) -> [TerminalInputContainerView] {
            (view as? TerminalInputContainerView).map { [$0] } ?? view.subviews.flatMap(containers)
        }
        // The first preview creates Ghostty and its Metal renderer. Finish
        // mounting before measuring replay so cold startup cannot consume
        // the replay deadline on a hosted simulator.
        try await waitUntil("preview terminal surface", timeout: .seconds(8)) {
            containers(host.view).first?.terminalView.surface != nil
        }
        let container = try #require(containers(host.view).first)
        client.start()
        try await waitUntil("resident replay", timeout: .seconds(8)) {
            client.session.readViewportText()?.contains("resident row 59") == true
        }
        try await waitUntil("visible resident history") {
            container.snapshotScrollView.refreshAdditionalHistory()
            return container.snapshotScrollView.additionalHistoryTextForTesting?.contains("resident row 35") == true
        }
        #expect(container.terminalGridMetrics?.columns == 120)
        #expect(container.terminalGridMetrics?.rows == 24)
        let historyFrame = try #require(container.snapshotScrollView.additionalHistoryFrameForTesting)
        #expect(historyFrame.height > 0)
        #expect(historyFrame.maxY <= container.terminalView.frame.minY + 0.5)
        #expect(historyFrame.minY >= 0)
    }

    @Test(.enabled(if: MobilePagedTerminalRenderer.isSupported))
    func fullscreenFollowerFitsLeaderWidthAndFillsHeightWithHistory() async throws {
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac,
            cols: 120, rows: 24)
        let lines = (0..<300).map { row in
            String(format: "LEFT-%03d", row) + String(repeating: ".", count: 103) + String(format: "RIGHT-%03d", row)
        }
        let replay = "\u{1b}[2J\u{1b}[H" + lines.joined(separator: "\r\n")
        let ws = ImmediateReplayWS(frames: [.text(WebControlEnvelope.ownership(snapshot).encoded()), .binary(Data(replay.utf8))])
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.authoritativeGrid = client.snapshotCanvasGrid
        container.snapshotScrollView.showsAdditionalHistory = true
        container.terminalView.controller = MobileTerminalControllerFactory.make(configText: "font-size = 11")
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        host.view.addSubview(container)
        container.layoutIfNeeded()
        defer { client.stop(); container.removeFromSuperview(); window.isHidden = true }
        try await waitUntil("fullscreen terminal surface", timeout: .seconds(8)) {
            container.terminalView.surface != nil
        }
        client.start()
        try await waitUntil("both edges of follower replay", timeout: .seconds(8)) {
            let text = client.session.readViewportText() ?? ""
            return text.contains("LEFT-299") && text.contains("RIGHT-299")
        }
        try await waitUntil("fullscreen resident history") {
            container.snapshotScrollView.refreshAdditionalHistory()
            return container.snapshotScrollView.additionalHistoryTextForTesting?.contains("RIGHT-275") == true
        }
        #expect(!client.isOwner)
        #expect(container.terminalGridMetrics?.columns == 120)
        #expect(container.terminalGridMetrics?.rows == 24)
        #expect(abs(container.terminalView.frame.width - container.bounds.width) < 0.1)
        let historyFrame = try #require(container.snapshotScrollView.additionalHistoryFrameForTesting)
        #expect(historyFrame.maxY <= container.terminalView.frame.minY + 0.5)
        #expect(historyFrame.minY <= container.snapshotScrollView.bounds.minY + 10,
                "History \(historyFrame) must reach the visible top \(container.snapshotScrollView.bounds)")
    }

    @Test("@spec IOS-5.9: When a mobile preview receives an ownerless ownership snapshot before any display has claimed the session, the application shall wait for the source grid before parsing replay instead of using the preview's echoed hello dimensions.")
    func ownerlessHelloGridDoesNotSizeReplay() async throws {
        let snapshot = try ownershipSnapshot(ownerClientID: nil, ownerKind: nil, cols: 108, rows: 177, epoch: 0)
        let ws = ImmediateReplayWS(frames: [
            .text(WebControlEnvelope.ownership(snapshot).encoded()),
            .binary(Data("\u{1b}[2J\u{1b}[H\u{1b}[1;120HR\u{1b}[2;1Hnext row".utf8)),
            .text(WebControlEnvelope.grid(cols: 120, rows: 67).encoded())])
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, role: .preview)
        let pane = RetainedMobilePane(client: client)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 187, height: 700))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.terminalView.controller = MobileTerminalControllerFactory.makePreview(configText: "", fontSize: 3.7)
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        window.rootViewController!.view.addSubview(container)
        container.layoutIfNeeded()
        pane.container = container
        pane.start()
        defer { pane.stop(); window.isHidden = true }
        try await waitUntil("source-sized replay") { client.session.readViewportText()?.contains("next row") == true }
        #expect(client.authoritativeGrid == .init(cols: 120, rows: 67))
        #expect(client.session.readViewportText()?.hasPrefix(String(repeating: " ", count: 119) + "R\nnext row") == true)
    }

    @Test("@spec IOS-5.8: While a mobile follower is displayed in a worktree preview tile, the application shall preserve full-width replay lines and soft wraps at the leader's grid throughout SwiftUI mounting and layout.", arguments: [80, 91, 120])
    func previewReplayPreservesFullWidthRows(columns: Int) async throws {
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: UInt16(columns), rows: 50)
        let lines = (0..<30).map { String(format: "row %02d ", $0) + String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 12).prefix(columns - 7) }
        let wrappedLine = String(repeating: "abcdefghijklmnopqrstuvwxyz", count: 15).prefix(columns * 2 + 11)
        let text = lines.joined(separator: "\r\n") + "\r\n" + wrappedLine + "\r\nEND"
        let ws = ImmediateReplayWS(frames: [.text(WebControlEnvelope.ownership(snapshot).encoded()), .binary(Data("\u{1b}[2J\u{1b}[H\(text)".utf8))])
        let client = SessionClient(sessionName: "left", webSocketFactory: { ws }, role: .preview)
        let layout = PaneLayoutNode.split(direction: .horizontal, ratio: 0.5,
            left: .leaf(sessionName: "left", title: "Replay", attentionText: nil, isBusy: false, attentionSource: nil),
            right: .leaf(sessionName: "right", title: "Shell", attentionText: nil, isBusy: false, attentionSource: nil))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        let host = UIHostingController(rootView: PaneLayoutView(layout: layout, baseConfig: "font-size = 11", previewClient: { $0 == "left" ? client : nil }, onSelect: { _ in }))
        window.rootViewController = host
        window.makeKeyAndVisible()
        client.start()
        defer { client.stop(); window.isHidden = true }
        try await waitUntil("preview replay", timeout: .seconds(8)) { client.session.readViewportText()?.contains("END") == true }
        let actual = client.session.readViewportText() ?? "nil"
        #expect(actual.hasPrefix(lines.joined(separator: "\n") + "\n" + wrappedLine + "\nEND"), "Preview replay: \(actual.debugDescription)")
        func containers(_ view: UIView) -> [TerminalInputContainerView] {
            (view as? TerminalInputContainerView).map { [$0] } ?? view.subviews.flatMap(containers)
        }
        let container = try #require(containers(host.view).first)
        #expect(container.terminalGridMetrics?.columns == UInt16(columns))
        #expect(container.terminalGridMetrics?.rows == 50)
    }

    @Test("@spec IOS-5.7: When a non-paged mobile follower attaches or receives an authoritative grid change, the application shall apply the leader's columns and rows before parsing replay or live output.", arguments: [false, true], [390.0, 1024.0])
    func nonPagedReplayWaitsForAuthoritativeGrid(replayBeforeGrid: Bool, width: Double) async throws {
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: 120, rows: 50)
        let line = String(repeating: " ", count: 119) + "R"
        let grid = WebSocketFrame.text(WebControlEnvelope.ownership(snapshot).encoded())
        let output = WebSocketFrame.binary(Data("\u{1b}[2J\u{1b}[H\u{1b}[1;120HR\u{1b}[2;1Hnext row".utf8))
        let ws = ImmediateReplayWS(frames: replayBeforeGrid ? [output, grid] : [grid, output])
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pane = RetainedMobilePane(client: client)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 700))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.terminalView.controller = MobileTerminalControllerFactory.make(configText: "font-size = 11")
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        host.view.addSubview(container)
        container.layoutIfNeeded()
        pane.container = container
        defer { pane.stop(); container.removeFromSuperview(); window.isHidden = true }
        pane.start()
        try await waitUntil("replayed output") { client.session.readViewportText()?.contains("next row") == true }
        try await waitUntil("authoritative layout") { container.terminalGridMetrics?.columns == 120 }
        #expect(client.session.readViewportText()?.hasPrefix(line + "\nnext row") == true,
                "Replay must position R in the leader's last column: \(client.session.readViewportText()?.debugDescription ?? "nil")")
    }

    @Test("@spec IOS-4.60: While a mobile terminal's parser is behind by its backlog threshold, the application shall pace further terminal output with waits bounded to one second, while continuing to apply control frames that arrive ahead of that output.")
    func parserBacklogHoldsOutputUntilItClears() async throws {
        let ws = DelayedReceiveWS()
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        primeViewport(client, columns: 120, rows: 50)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        func ownership(cols: UInt16) throws -> WebSocketFrame {
            .text(WebControlEnvelope.ownership(try ownershipSnapshot(
                ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: cols, rows: 50)).encoded())
        }
        ws.deliver(try ownership(cols: 120))
        try await waitUntil("first control frame") { ws.receiveCalls == 2 }
        client.outputBacklog.setBacklogged(true)
        ws.deliver(.text(WebControlEnvelope.grid(cols: 120, rows: 50).encoded()))
        try await waitUntil("control frame during backlog") { ws.receiveCalls == 3 }
        let before = client.session.pendingOutputByteCount
        ws.deliver(.binary(Data("held".utf8)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(client.session.pendingOutputByteCount == before)
        #expect(ws.receiveCalls == 3)
        client.outputBacklog.setBacklogged(false)
        try await waitUntil("output released") { ws.receiveCalls == 4 }
        #expect(client.session.pendingOutputByteCount > before)
    }

    @Test("A parser that cannot clear its backlog still releases later ordered frames")
    func parserBacklogTimeoutAllowsLaterControl() async throws {
        let ws = DelayedReceiveWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: PagingRenderer())
        primeViewport(client, columns: 120, rows: 50)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        ws.deliver(.text(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: 120, rows: 50)).encoded()))
        try await waitUntil("ownership") { ws.receiveCalls == 2 }
        client.outputBacklog.setBacklogged(true)
        ws.deliver(.binary(Data("held".utf8)))
        try await waitUntil("bounded parser wait", timeout: .seconds(5)) { ws.receiveCalls == 3 }
        let clearedAt = ContinuousClock.now
        await client.outputBacklog.waitUntilClear(timeout: .seconds(3))
        #expect(clearedAt.duration(to: .now) < .seconds(1),
            "A stale high-water state must clear when the native queue is below low-water")
        ws.deliver(.text(WebControlEnvelope.grid(cols: 120, rows: 50).encoded()))
        try await waitUntil("later control") { ws.receiveCalls == 4 }
    }

    @Test("Backlogged output confirms the native grid only when it is about to parse")
    func parserBacklogWaitsBeforeConfirmingTheGrid() async throws {
        let ws = DelayedReceiveWS()
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        primeViewport(client, columns: 120, rows: 50)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        ws.deliver(.text(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: 100, rows: 30)).encoded()))
        try await waitUntil("control frame") { ws.receiveCalls == 2 }
        #expect(client.snapshotCanvasGrid == .init(cols: 100, rows: 30))
        client.outputBacklog.setBacklogged(true)
        ws.deliver(.binary(Data("held".utf8)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(renderer.resized.isEmpty)
        client.outputBacklog.setBacklogged(false)
        try await waitUntil("output released") { ws.receiveCalls == 3 }
        #expect(renderer.resized == [.init(cols: 100, rows: 30)])
    }

    @Test("Pacing reduces the native backlog during a title-update flood", .timeLimit(.minutes(2)), arguments: [false, true])
    func realParserBacklogStaysBounded(staleClearCallback: Bool) async throws {
        let ws = DelayedReceiveWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.terminalView.controller = MobileTerminalControllerFactory.make(configText: "font-size = 11")
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        host.view.addSubview(container)
        defer { container.removeFromSuperview(); window.isHidden = true }
        container.layoutIfNeeded()
        try await waitUntil("terminal surface") { container.terminalView.surface != nil }
        let grid = try #require(container.terminalGridMetrics)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        // As the owner there is no per-frame grid readiness flush, so nothing
        // but the gate paces this path, as with paged output.
        try await waitUntil("hello") { ws.sent.contains { frame in
            if case .text(let text) = frame, case .hello? = try? WebControlEnvelope.parse(Data(text.utf8)) { return true }
            return false
        } }
        let owner = try ws.sent.compactMap { frame -> DisplayClientID? in
            guard case .text(let text) = frame,
                  case .hello(let id, _, _, _, _, _, _) = try WebControlEnvelope.parse(Data(text.utf8)) else { return nil }
            return id
        }.first
        guard let owner else {
            Issue.record("The client sent no hello frame.")
            return
        }
        ws.deliver(.text(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: owner, ownerKind: .ios,
            cols: UInt16(grid.columns), rows: UInt16(grid.rows))).encoded()))
        try await waitUntil("control frame") { ws.receiveCalls == 2 }
        // Dense title updates are the slowest measured parser input.
        let line = Data((0..<20).map { "\u{1b}]0;title \($0)\u{07}line\r\n" }.joined().utf8)
        var chunk = Data()
        while chunk.count < 256 * 1024 { chunk.append(line) }
        let total = 8 * 1024 * 1024
        var fed = 0
        var calls = 2
        var peak = 0
        let start = ContinuousClock.now
        while fed < total {
            if staleClearCallback { client.outputBacklog.setBacklogged(false) }
            ws.deliver(.binary(chunk))
            fed += chunk.count
            calls += 1
            let expected = calls
            try await waitUntil("next receive", timeout: .seconds(60), interval: .milliseconds(1)) {
                peak = max(peak, client.session.pendingOutputByteCount)
                return ws.receiveCalls >= expected
            }
        }
        let feedDuration = start.duration(to: .now).components
        client.session.waitForPendingOutput()
        print("[terminal-flow] {\"scenario\":\"sessionClientParserBacklog\",\"fedBytes\":\(fed),\"peakPendingBytes\":\(peak),\"feedSeconds\":\(feedDuration.seconds)}")
        // The high mark plus the frame in hand when the gate closes.
        #expect(peak <= 3 * 1024 * 1024 + 2 * chunk.count)
    }

    final class ImmediateReplayWS: WebSocketClient, @unchecked Sendable {
        private let lock = NSLock()
        private var frames: [WebSocketFrame]
        var supportsWebControlTextFrames: Bool { true }
        init(frames: [WebSocketFrame]) { self.frames = frames }
        func receive() async throws -> WebSocketFrame {
            if let frame = lock.withLock({ frames.isEmpty ? nil : frames.removeFirst() }) { return frame }
            try await Task.sleep(for: .seconds(10))
            throw CancellationError()
        }
        func send(_ frame: WebSocketFrame) async throws {}
        func close() {}
    }

    @Test("@spec IOS-11.26: When a retained terminal pane detaches its controls, the application shall discard browser callbacks and cached link actions while preserving its renderer and ownership.", arguments: [true, false])
    func retainedPaneKeepsRendererAndOwnership(hasContext: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pane = RetainedMobilePane(client: client)
        pane.start()
        defer { pane.stop() }
        try await confirmOwner(client, ws: ws)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.terminalView.controller = MobileTerminalControllerFactory.make(configText: "font-size = 11")
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        host.view.addSubview(container)
        defer { container.removeFromSuperview(); window.isHidden = true }
        container.layoutIfNeeded()
        try await waitUntil("terminal surface") { container.terminalView.surface != nil }
        pane.container = container
        let surface = container.terminalView.surface
        container.onBackRequested = { }
        var opened: [URL] = []
        var copied: [URL] = []
        container.openURL = { opened.append($0) }
        container.openURLOnHost = { opened.append($0) }
        container.copyLink = { copied.append($0) }
        container.linkContext = hasContext ? AnyHashable("original pane") : nil
        let grid = try #require(container.terminalGridMetrics)
        // Build saved actions with unambiguous synthetic cell coordinates;
        // the live renderer stays mounted and keeps its original native grid.
        container.terminalDidResize(TerminalGridMetrics(
            columns: grid.columns, rows: grid.rows,
            widthPixels: UInt32(grid.columns) * grid.cellWidthPixels,
            heightPixels: UInt32(grid.rows) * grid.cellHeightPixels,
            cellWidthPixels: grid.cellWidthPixels, cellHeightPixels: grid.cellHeightPixels))
        let scale = Double(container.terminalView.contentScaleFactor)
        let point = CGPoint(x: Double(grid.cellWidthPixels) * 10.5 / scale, y: Double(grid.cellHeightPixels) / (2 * scale))
        container.prepareLongPressMenu(at: point, text: "https://example.com/detached")
        let actions = container.longPressMenuForTesting(hasPasteContent: false).children
            .compactMap { $0 as? UIAction }.filter { ["Open Link", "Open on Host", "Copy Link"].contains($0.title) }
        #expect(actions.count == 3)
        container.terminalDidResize(grid)
        let menuButton = UIButton()
        for action in actions { menuButton.addAction(action, for: .touchUpInside) }
        container.removeFromSuperview()
        pane.detachControls()
        #expect(container.onBackRequested == nil)
        menuButton.sendActions(for: .touchUpInside)
        #expect(copied.isEmpty && opened.isEmpty)
        container.openURLOnHost(URL(string: "https://example.com/detached")!)
        container.terminalDidRequestOpenURL("https://example.com/detached", kind: .text)
        #expect(opened.isEmpty)
        #expect(container.linkContext == nil)
        client.session.receive("output while away")
        try await waitUntil("output on detached surface") {
            client.session.readViewportText()?.contains("output while away") == true
        }
        #expect(client.isOwner)
        pane.resume()
        #expect(client.isOwner)
        #expect(container.terminalView.surface === surface)
        host.view.addSubview(container)
        #expect(client.session.readViewportText()?.contains("output while away") == true)
        pane.suspend()
        #expect(pane.requiresValidation)
        #expect(!client.isOwner)
    }

    @Test("@spec IOS-5.6: While the iOS client follows an authoritative terminal grid, the application shall preserve the leader's exact columns and rows on a canvas fitted to the available width, including non-paged streams, so terminal redraws and wrapping match the leader.", arguments: [390.0, 1024.0])
    func nonPagedFollowerPreservesExactNativeGrid(width: Double) async throws {
        let client = SessionClient(sessionName: "s", webSocketFactory: { FakeWS() })
        defer { client.stop() }
        client.handleTextFrame(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: DisplayClientID("desktop"), ownerKind: .web,
            cols: 200, rows: 50, epoch: 1
        )).encoded())
        #expect(client.snapshotCanvasGrid == .init(cols: 200, rows: 50))

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 700))
        let host = UIViewController()
        window.rootViewController = host
        window.makeKeyAndVisible()
        let container = TerminalInputContainerView(frame: window.bounds)
        container.authoritativeGrid = client.snapshotCanvasGrid
        let controller = MobileTerminalControllerFactory.make(configText: "font-size = 11")
        container.terminalView.controller = controller
        container.terminalView.configuration = .init(backend: .inMemory(client.session))
        host.view.addSubview(container)
        defer { container.removeFromSuperview(); window.isHidden = true }
        for _ in 0..<100 {
            container.setNeedsLayout()
            container.layoutIfNeeded()
            if container.terminalGridMetrics?.columns == 200,
               container.terminalGridMetrics?.rows == 50 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(container.terminalGridMetrics?.columns == 200)
        #expect(container.terminalGridMetrics?.rows == 50)
        #expect(abs(container.terminalView.frame.width - width) < 0.1)
        let canvasSize = container.terminalView.bounds.size
        container.frame.size = CGSize(width: width / 2, height: 500)
        container.setNeedsLayout()
        container.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        #expect(container.terminalView.bounds.size == canvasSize)
        #expect(container.terminalGridMetrics?.columns == 200)
        #expect(container.terminalGridMetrics?.rows == 50)
    }

    final class DelayedFirstWebSocketFactory: @unchecked Sendable {
        private let lock = NSLock()
        private let first: FakeWS
        private let second: FakeWS
        private var callCount = 0
        private var firstContinuation: CheckedContinuation<FakeWS, Never>?
        private var firstReleased = false

        init(first: FakeWS, second: FakeWS) {
            self.first = first
            self.second = second
        }

        var isFirstCallPending: Bool { lock.withLock { firstContinuation != nil } }

        func make() async -> FakeWS {
            let call = lock.withLock {
                callCount += 1
                return callCount
            }
            guard call == 1 else { return second }
            return await withCheckedContinuation { continuation in
                let alreadyReleased = lock.withLock {
                    guard !firstReleased else { return true }
                    firstContinuation = continuation
                    return false
                }
                if alreadyReleased { continuation.resume(returning: first) }
            }
        }

        func releaseFirst() {
            let continuation = lock.withLock {
                firstReleased = true
                defer { firstContinuation = nil }
                return firstContinuation
            }
            continuation?.resume(returning: first)
        }
    }

    final class WebSocketSequence: @unchecked Sendable {
        private let lock = NSLock()
        private var sockets: [any WebSocketClient]

        init(_ sockets: [any WebSocketClient]) {
            self.sockets = sockets
        }

        func next() throws -> any WebSocketClient {
            try lock.withLock {
                guard !sockets.isEmpty else {
                    throw URLError(.cannotConnectToHost)
                }
                return sockets.removeFirst()
            }
        }
    }

    final class DelayedReceiveWS: WebSocketClient, @unchecked Sendable {
        let supportsPagedHistory: Bool
        private let holdVisibility: Bool
        init(paged: Bool = false, holdVisibility: Bool = false) {
            supportsPagedHistory = paged
            self.holdVisibility = holdVisibility
        }
        private var visibilityWaiter: CheckedContinuation<Void, Never>?
        var visibilityPending: Bool { lock.withLock { visibilityWaiter != nil } }
        func sendVisibility(_ visibility: TerminalVisibility) async {
            if holdVisibility {
                await withCheckedContinuation { continuation in
                    lock.withLock { visibilityWaiter = continuation }
                }
            }
            try? await send(.text(WebControlEnvelope.visibility(visibility).encoded()))
        }
        func releaseVisibility() {
            lock.withLock {
                visibilityWaiter?.resume()
                visibilityWaiter = nil
            }
        }
        private let lock = NSLock()
        private var _sent: [WebSocketFrame] = []
        private var receiveContinuation: CheckedContinuation<WebSocketFrame, any Error>?
        private var queuedFailure: (any Error)?
        private var creditedBytes = 0
        var consumedBytes: Int { lock.withLock { creditedBytes } }
        func acknowledgeOutputConsumed(bytes: Int, processingNanoseconds: UInt64?) {
            lock.withLock { creditedBytes += bytes }
        }
        var reportedExitStatus: Int? {
            lock.withLock {
                guard case TerminalSessionClient.ClientError.sessionEnded(let status)? = queuedFailure else { return nil }
                return status
            }
        }
        private var receiveCallCount = 0
        var sent: [WebSocketFrame] { lock.withLock { _sent } }
        var receiveCalls: Int { lock.withLock { receiveCallCount } }
        var supportsWebControlTextFrames: Bool { true }
        var closed = false

        func send(_ frame: WebSocketFrame) async throws {
            lock.withLock { _sent.append(frame) }
        }

        func receive() async throws -> WebSocketFrame {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    if let queuedFailure {
                        continuation.resume(throwing: queuedFailure)
                    } else {
                        receiveContinuation = continuation
                    }
                    // Tests deliver frames as soon as this call is visible.
                    receiveCallCount += 1
                }
            }
        }

        func close() { closed = true }

        func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async {
            try? await send(.text(WebControlEnvelope.takeControl(
                clientID: clientID, kind: kind, cols: UInt16(cols), rows: UInt16(rows)
            ).encoded()))
        }

        func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
            try? await send(.text(WebControlEnvelope.ownerResize(
                clientID: clientID, epoch: epoch, cols: UInt16(cols), rows: UInt16(rows)
            ).encoded()))
        }

        func sendHello(
            clientID: DisplayClientID,
            kind: DisplayClientKind,
            role: DisplayClientRole,
            visible: Bool,
            cols: Int,
            rows: Int
        ) async {
            let payload = WebControlEnvelope.hello(
                clientID: clientID,
                kind: kind,
                role: role,
                visible: visible,
                cols: UInt16(cols),
                rows: UInt16(rows)
            ).encoded()
            try? await send(.text(payload))
        }

        func deliver(_ frame: WebSocketFrame) {
            let continuation = lock.withLock {
                defer { receiveContinuation = nil }
                return receiveContinuation
            }
            continuation?.resume(returning: frame)
        }

        func fail(_ error: any Error) {
            let continuation = lock.withLock {
                queuedFailure = error
                defer { receiveContinuation = nil }
                return receiveContinuation
            }
            continuation?.resume(throwing: error)
        }
    }

    final class FakeWS: WebSocketClient, @unchecked Sendable {
        private let lock = NSLock()
        private let receiver: DelayedReceiveWS?
        init(receiver: DelayedReceiveWS? = nil) { self.receiver = receiver }
        private var _sent: [WebSocketFrame] = []
        private var pauseNextFrame = false
        private var pausedSend: CheckedContinuation<Void, Never>?
        var hasPausedSend: Bool { lock.withLock { pausedSend != nil } }
        func pauseNextSend() { lock.withLock { pauseNextFrame = true } }
        func releaseSend() {
            let continuation = lock.withLock {
                let result = pausedSend
                pausedSend = nil
                return result
            }
            continuation?.resume()
        }
        var sent: [WebSocketFrame] {
            lock.withLock { _sent }
        }
        func clearSent() {
            lock.withLock { _sent.removeAll() }
        }
        var supportsWebControlTextFrames: Bool { true }
        var closed = false
        func send(_ frame: WebSocketFrame) async throws {
            let shouldPause = lock.withLock {
                let result = pauseNextFrame
                pauseNextFrame = false
                return result
            }
            if shouldPause {
                // Deliberately ignore cancellation: an in-flight transport write
                // may complete after suspend. Later queued bytes must still stop.
                await withCheckedContinuation { continuation in
                    lock.withLock { pausedSend = continuation }
                }
            }
            lock.withLock { _sent.append(frame) }
        }
        func receive() async throws -> WebSocketFrame {
            if let receiver { return try await receiver.receive() }
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw CancellationError()
        }
        func close() { closed = true; receiver?.fail(CancellationError()) }
        func sendHello(
            clientID: DisplayClientID,
            kind: DisplayClientKind,
            role: DisplayClientRole,
            visible: Bool,
            cols: Int,
            rows: Int
        ) async {
            let payload = WebControlEnvelope.hello(
                clientID: clientID,
                kind: kind,
                role: role,
                visible: visible,
                cols: UInt16(cols),
                rows: UInt16(rows)
            ).encoded()
            try? await send(.text(payload))
        }
        func ownerResize(clientID: DisplayClientID, epoch: UInt64, cols: Int, rows: Int) async {
            let payload = WebControlEnvelope.ownerResize(
                clientID: clientID,
                epoch: epoch,
                cols: UInt16(cols),
                rows: UInt16(rows)
            ).encoded()
            try? await send(.text(payload))
        }
        func takeControl(clientID: DisplayClientID, kind: DisplayClientKind, cols: Int, rows: Int) async {
            let payload = WebControlEnvelope.takeControl(
                clientID: clientID,
                kind: kind,
                cols: UInt16(cols),
                rows: UInt16(rows)
            ).encoded()
            try? await send(.text(payload))
        }
    }

    @Test("@spec IOS-6.39: When mobile terminal writes suspend, the application shall preserve input order through subsequent typing, control keys, owner-transition resizes, and image paste, and discard unsent input when its transport is replaced, its ownership tenure changes or its terminal is hidden.")
    func suspendedTerminalWritePreservesTypingAndControlOrder() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        ws.clearSent()
        ws.pauseNextSend()
        client.sendSoftwareKeyboardText("V")
        try await waitUntil("first character suspended") { ws.hasPausedSend }
        client.sendSoftwareKeyboardText("I")
        client.submitReturn()
        client.deleteBackward()
        try await expectNever("later input overtook suspended character") { !binaryFrames(ws).isEmpty }
        ws.releaseSend()
        try await waitUntil("ordered input delivered") { binaryFrames(ws).count == 4 }
        #expect(binaryFrames(ws) == [Data("V".utf8), Data("I".utf8), Data([0x0D]), Data([0x7F])])
    }

    @Test(arguments: ["suspend", "explicit", "automatic"])
    func suspendedTerminalWriteDropsUnsentInputAfterReplacement(reconnect: String) async throws {
        let receiver = DelayedReceiveWS()
        let first = FakeWS(receiver: receiver)
        let second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() }, backoffSchedule: [0])
        client.start()
        defer { client.stop(); first.releaseSend(); second.releaseSend() }
        try await confirmOwner(client, ws: first)
        try await waitUntil("original receive waiting") { receiver.receiveCalls == 1 }
        first.clearSent()
        first.pauseNextSend()
        client.sendSoftwareKeyboardText("old")
        try await waitUntil("old transport write suspended") { first.hasPausedSend }
        client.sendSoftwareKeyboardText("discard")
        client.submitReturn()
        switch reconnect {
        case "automatic": receiver.fail(URLError(.networkConnectionLost))
        case "explicit": client.forceReconnectNow()
        default: client.suspend(); client.resume()
        }
        try await confirmOwner(client, ws: second)
        second.pauseNextSend()
        client.sendSoftwareKeyboardText("new")
        try await waitUntil("replacement write started independently of old writer") { second.hasPausedSend }
        client.submitReturn()
        first.releaseSend()
        try await waitUntil("old in-flight write finished") { binaryFrames(first).contains(Data("old".utf8)) }
        try await expectNever("unsent old input survived transport replacement") {
            binaryFrames(first).count != 1 || !binaryFrames(second).isEmpty
        }
        second.releaseSend()
        try await waitUntil("replacement queue survived late old completion") { binaryFrames(second).count == 2 }
        #expect(binaryFrames(second) == [Data("new".utf8), Data([0x0D])])
    }

    @Test
    func liveInputCannotOvertakeSuspendedOwnerPromotionResize() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        try confirmFollower(client, cols: 94, rows: 44)
        client.sendSoftwareKeyboardText("old")
        try await waitUntil("takeover request") { envelopes(ws).contains { if case .takeControl = $0 { return true }; return false } }
        ws.clearSent()
        ws.pauseNextSend()
        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 94, rows: 44, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080,
            cellWidthPixels: 12, cellHeightPixels: 24))
        try await waitUntil("promotion resize suspended") { ws.hasPausedSend }
        client.sendSoftwareKeyboardText("new")
        client.submitReturn()
        try await expectNever("live input overtook promotion resize") { !binaryFrames(ws).isEmpty }
        ws.releaseSend()
        try await waitUntil("promotion input delivered") { binaryFrames(ws).count == 3 }
        #expect(binaryFrames(ws) == [Data("old".utf8), Data("new".utf8), Data([0x0D])])
        #expect(ws.sent.first == .text(WebControlEnvelope.ownerResize(clientID: clientID, epoch: 2, cols: 47, rows: 45).encoded()))
    }

    @Test
    func imagePasteWaitsForEarlierInputAndDrainsBeforeLaterTyping() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        ws.clearSent()
        ws.pauseNextSend()
        client.sendSoftwareKeyboardText("before")
        try await waitUntil("input preceding paste suspended") { ws.hasPausedSend }
        client.sendImagePaste(Data([1, 2, 3]))
        client.sendSoftwareKeyboardText("after")
        try await expectNever("image upload overtook preceding input") { !ws.sent.isEmpty }
        ws.releaseSend()
        try await waitUntil("image upload committed") { imageCommitID(ws) != nil }
        #expect(ws.sent.first == .binary(Data("before".utf8)))
        let id = try #require(imageCommitID(ws))
        ws.pauseNextSend()
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
        try await waitUntil("paste input drain suspended") { ws.hasPausedSend }
        client.sendSoftwareKeyboardText("later")
        client.submitReturn()
        try await expectNever("new input overtook paste drain") { binaryFrames(ws).count != 1 }
        ws.releaseSend()
        try await waitUntil("paste input and later typing delivered") { binaryFrames(ws).count == 4 }
        #expect(binaryFrames(ws) == [Data("before".utf8), Data("after".utf8), Data("later".utf8), Data([0x0D])])
    }

    @Test(arguments: [false, true])
    func imagePasteWaitsForPromotionAndRechecksOwnership(losesOwnership: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        try confirmFollower(client, cols: 94, rows: 44)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendSoftwareKeyboardText("before")
        try await waitUntil("takeover requested") { envelopes(ws).contains { if case .takeControl = $0 { return true }; return false } }
        ws.clearSent()
        ws.pauseNextSend()
        client.sendImagePaste(Data([1, 2, 3]))
        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 94, rows: 44, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080,
            cellWidthPixels: 12, cellHeightPixels: 24))
        try await waitUntil("promotion resize suspended before paste") { ws.hasPausedSend }
        try await expectNever("image upload bypassed promotion resize") { !ws.sent.isEmpty }
        if losesOwnership { try confirmFollower(client, epoch: 3) }
        ws.releaseSend()
        if losesOwnership {
            try await waitUntil("paste rejected after control changed") { client.imagePasteError != nil }
            #expect(!envelopes(ws).contains { if case .imagePaste(.begin) = $0 { return true }; return false })
        } else {
            try await waitUntil("image upload progressed after promotion") { imageCommitID(ws) != nil }
            #expect(ws.sent.prefix(2) == [
                .text(WebControlEnvelope.ownerResize(clientID: clientID, epoch: 2, cols: 47, rows: 45).encoded()),
                .binary(Data("before".utf8)),
            ])
            let id = try #require(imageCommitID(ws))
            client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
            #expect(client.imagePasteError == nil)
            #expect(client.imagePasteProgress == nil)
        }
    }

    @Test(arguments: [false, true])
    func queuedInputDoesNotSurviveOwnershipTenureChange(observesLoss: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await confirmOwner(client, ws: ws)
        primeViewport(client, columns: 47, rows: 45)
        try await waitUntil("original owner resize delivered") { envelopes(ws).contains { if case .ownerResize = $0 { return true }; return false } }
        ws.clearSent()
        ws.pauseNextSend()
        client.sendSoftwareKeyboardText("in-flight")
        try await waitUntil("original tenure write suspended") { ws.hasPausedSend }
        client.sendSoftwareKeyboardText("discard")
        client.submitReturn()
        if observesLoss { try confirmFollower(client, epoch: 2) }
        let reacquired = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, epoch: 3)
        client.handleTextFrame(WebControlEnvelope.ownership(reacquired).encoded())
        if observesLoss {
            client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
                columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080,
                cellWidthPixels: 12, cellHeightPixels: 24))
        }
        client.sendSoftwareKeyboardText("fresh")
        client.submitReturn()
        ws.releaseSend()
        try await waitUntil("previously submitted write completed") { binaryFrames(ws).contains(Data("in-flight".utf8)) }
        try await waitUntil("fresh ownership input delivered") { binaryFrames(ws).contains(Data("fresh".utf8)) }
        try await waitUntil("fresh submit delivered") {
            binaryFrames(ws).filter { $0 != Data("in-flight".utf8) }.last == Data([0x0D])
        }
        // The already submitted frame can finish independently; only the
        // unsent tail is discardable, and all fresh input follows the new resize.
        #expect(binaryFrames(ws).filter { $0 != Data("in-flight".utf8) } == [Data("fresh".utf8), Data([0x0D])])
        #expect(ws.sent.filter { $0 != .binary(Data("in-flight".utf8)) } == [
            .text(WebControlEnvelope.ownerResize(clientID: clientID, epoch: 3, cols: 47, rows: 45).encoded()),
            .binary(Data("fresh".utf8)), .binary(Data([0x0D])),
        ])
    }

    @Test
    func imagePasteCannotAdoptReacquiredOwnershipWhileWaitingForEarlierWrite() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        ws.clearSent()
        ws.pauseNextSend()
        client.sendSoftwareKeyboardText("before")
        try await waitUntil("write preceding paste suspended") { ws.hasPausedSend }
        client.sendImagePaste(Data([1, 2, 3]))
        try await expectNever("paste started before preceding input completed") { !ws.sent.isEmpty }
        try confirmFollower(client, epoch: 2)
        let reacquired = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, epoch: 3)
        client.handleTextFrame(WebControlEnvelope.ownership(reacquired).encoded())
        // The new tenure has not released its follower canvas or measured a
        // physical viewport. An old paste must not adopt this new epoch.
        ws.releaseSend()
        try await waitUntil("old input finished") { binaryFrames(ws).contains(Data("before".utf8)) }
        try await expectNever("old paste uploaded in a new ownership tenure") {
            envelopes(ws).contains { if case .imagePaste(.begin) = $0 { return true }; return false }
        }
        #expect(client.imagePasteError != nil)
        #expect(client.imagePasteProgress == nil)
    }

    @Test("""
@spec IOS-7.1: When the application enters the background, it shall close every active authenticated terminal channel and invalidate each paired host connection while preserving each mounted `InMemoryTerminalSession` and Ghostty surface. The zmx daemon remains alive per `ZMX-4.4`, so reconnect picks up the same session without freeing a renderer that QuartzCore may still reference.
""")
    func backgroundSuspensionClosesTransportAndPreservesSession() async throws {
        let first = FakeWS()
        let sequence = WebSocketSequence([first])
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { try sequence.next() }
        )
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(first)
        let session = client.session

        client.suspend()

        #expect(first.closed)
        #expect(client.session === session)
        #expect(client.renderPace == .reduced(interval: SessionClient.reducedRenderPaceInterval))
    }

    @Test("""
@spec IOS-10.1: While `scenePhase` is transiently `.inactive`, the application shall preserve active terminal channels so Control Center, app-switcher transitions, and system interruptions do not cause visible reconnect churn. When the scene enters `.background`, the application shall close terminal channels and suspend every paired host connection while keeping live `TerminalPaneView` instances mounted; when the scene becomes active and unlocked, it shall resume transport through the same `SessionClient` and `InMemoryTerminalSession` so foregrounding does not free and remount Ghostty renderers during a QuartzCore transaction.
""")
    func suspendAndResumePreservesMountedSessionIdentity() async throws {
        let first = FakeWS()
        let second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { try sequence.next() }
        )
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(first)
        let session = client.session

        #expect(!LiveSessionReadiness.shouldSuspendTransport(scene: .inactive))
        #expect(LiveSessionReadiness.shouldSuspendTransport(scene: .background))
        #expect(SingleSessionView.ConnectionState.suspended.presentation == .terminal)
        client.suspend()
        #expect(first.closed)
        #expect(client.renderPace == .reduced(interval: SessionClient.reducedRenderPaceInterval))
        client.resume()
        _ = try await waitForHelloClientID(second)

        #expect(client.session === session)
        #expect(client.renderPace == .full)
    }

    @Test("""
@spec IOS-7.6: When a mobile terminal channel is replaced after its mounted terminal has received output, the application shall cancel unfinished VT parsing and reset the retained terminal before applying the replacement zmx attach's first replay bytes, so the replay replaces the existing screen and scrollback instead of appending a duplicate copy.
""")
    func replacementTransportReplayResetsRetainedTerminalExactlyOnce() {
        var replay = RetainedTerminalReplay()
        let initialReplay = Data("first replay".utf8)
        let liveTail = Data(" live tail".utf8)
        let replacementReplay = Data("replacement replay".utf8)

        replay.transportDidOpen()
        #expect(replay.prepare(initialReplay) == initialReplay)
        #expect(replay.prepare(liveTail) == liveTail)

        replay.transportDidOpen()
        #expect(replay.prepare(Data()).isEmpty)
        #expect(
            replay.prepare(replacementReplay)
                == RetainedTerminalReplay.resetSequence + replacementReplay
        )
        #expect(replay.prepare(liveTail) == liveTail)
    }

    @Test("A legacy attachment replaces a previously imported paged snapshot")
    func legacyReplayAfterPagedSnapshotResets() {
        var replay = RetainedTerminalReplay()
        replay.transportDidOpen()
        replay.snapshotDidInstall()
        replay.transportDidOpen()
        let payload = Data("legacy replay".utf8)
        #expect(replay.prepare(payload) == RetainedTerminalReplay.resetSequence + payload)
        #expect(replay.prepare(payload) == payload)
    }

    @Test("""
@spec IOS-7.8: When a terminal receive or replay fails, the application shall close and discard that channel before reconnecting so failed attachments cannot submit input or accumulate on the host.
""")
    func failedReplayClosesChannelBeforeReconnect() async throws {
        let first = DelayedReceiveWS(paged: true)
        let client = SessionClient(sessionName: "s", webSocketFactory: { first }, pagedRenderer: PagingRenderer())
        client.start()
        defer { client.stop() }
        try await waitUntil("initial receive") { first.receiveCalls == 1 }
        // Output before READY is a protocol failure on a still-open channel.
        first.deliver(.binary(Data("unexpected output".utf8)))
        try await waitUntil("reconnect backoff") { client.connectionState != .live }
        #expect(first.closed)
    }

    @Test("@spec IOS-7.10: If a mobile checkpoint restore or source-grid update exceeds its deadline, then the application shall retain its latest checkpoint diagnostic, replace its native terminal session before reconnecting, rebind retained surfaces to the replacement, and ignore callbacks from the failed session.", arguments: ["checkpoint", "grid"])
    func restoreTimeoutReplacesNativeSession(operation: String) async throws {
        let first = DelayedReceiveWS(paged: true)
        let second = DelayedReceiveWS(paged: true)
        let sequence = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        if operation == "checkpoint" {
            renderer.installError = PagedTerminalCoordinator.RestoreError.timedOut
        } else {
            renderer.resizeError = PagedTerminalCoordinator.RestoreError.timedOut
        }
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() },
                                   backoffSchedule: [0.01], pagedRenderer: renderer)
        let failedSession = client.session
        let failedBacklog = client.outputBacklog
        let retained = RetainedMobilePane(client: client)
        let container = TerminalInputContainerView(frame: .zero)
        container.terminalView.configuration = .init(backend: .inMemory(failedSession))
        retained.container = container
        client.start()
        defer { client.stop(); first.fail(CancellationError()); second.fail(CancellationError()) }
        try await waitUntil("first receive") { first.receiveCalls == 1 }
        let checkpoint = PagedTerminalCheckpoint(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: false, hasAlternateHistory: false)
        let event: PagedTerminalEvent = operation == "checkpoint" ? .checkpoint(checkpoint) : .grid(cols: 80, rows: 24)
        first.deliver(.text(try PagedTerminalEnvelope(event: event).encoded()))
        try await waitUntil("replacement receive") { second.receiveCalls == 1 }
        #expect(first.closed)
        #expect(client.session !== failedSession)
        #expect(client.outputBacklog !== failedBacklog)
        if operation == "checkpoint" {
            #expect(client.lastRestoreDiagnostic?.outcome == .timedOut)
        }
        try await waitUntil("retained surface rebound") {
            guard case .inMemory(let mountedSession) = container.terminalView.configuration.backend else { return false }
            return mountedSession === client.session && container.scrollbackSession === client.session
        }
        renderer.installError = nil
        renderer.resizeError = nil
        second.deliver(.text(try PagedTerminalEnvelope(event: .checkpoint(checkpoint)).encoded()))
        try await waitUntil("replacement checkpoint") { second.receiveCalls == 2 }
        #expect(client.paging?.status == .complete)
        #expect(client.lastRestoreDiagnostic?.outcome == .installed)
        let hello = try #require(second.sent.compactMap { frame -> WebControlEnvelope? in
            guard case .text(let text) = frame else { return nil }
            return try? WebControlEnvelope.parse(Data(text.utf8))
        }.first)
        guard case .hello(let clientID, _, _, _, _, _, _) = hello else { Issue.record("Expected hello"); return }
        client.handleTextFrame(WebControlEnvelope.ownership(try ownershipSnapshot(
            ownerClientID: clientID, ownerKind: .ios, cols: 80, rows: 24)).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 80, rows: 24,
            widthPixels: 800, heightPixels: 480, cellWidthPixels: 10, cellHeightPixels: 20))
        failedSession.sendInput(Data("stale".utf8))
        client.session.sendInput(Data("current".utf8))
        try await waitUntil("replacement input") { second.sent.contains(.binary(Data("current".utf8))) }
        #expect(!second.sent.contains(.binary(Data("stale".utf8))))
    }

    final class PagingRenderer: PagedTerminalRenderer {
        var installed: [UInt64] = []
        var generations: [UInt64] = []
        var nearTop = false
        var activeScreen: UInt16 = 0
        var pages = 0
        var holdResize = false
        var holdImport = false
        var importContinuation: CheckedContinuation<Void, Never>?
        var holdFlush = false
        var flushContinuation: CheckedContinuation<Void, Never>?
        var completedFlushes = 0
        func flushOutput() async throws {
            if holdFlush { await withCheckedContinuation { flushContinuation = $0 } }
            completedFlushes += 1
        }
        var resizeContinuation: CheckedContinuation<Void, Never>?
        var resized: [SessionClient.GridSize] = []
        var installError: (any Error)?
        var resizeError: (any Error)?
        func resize(cols: UInt16, rows: UInt16) async throws {
            if let resizeError { throw resizeError }
            if holdResize { await withCheckedContinuation { resizeContinuation = $0 } }
            resized.append(.init(cols: cols, rows: rows))
        }
        func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws {
            if let installError { throw installError }
            installed.append(checkpoint.id)
            generations.append(generation)
        }
        func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult {
            if holdImport { await withCheckedContinuation { importContinuation = $0 } }
            pages += 1
            return .applied
        }
        func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool { nearTop && screen == activeScreen }
        func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool { nearTop && screen == activeScreen }
    }

    @Test("@spec IOS-6.49: While mobile history requires recovery, the application shall refresh recovery visibility after live output is parsed even if a screen switch leaves scrollbar dimensions unchanged.")
    func recoveryVisibilityFollowsParsedOutputWithoutScrollbarChange() async throws {
        let ws = DelayedReceiveWS(paged: true)
        let renderer = PagingRenderer()
        renderer.nearTop = true
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        client.start()
        defer {
            renderer.flushContinuation?.resume()
            renderer.flushContinuation = nil
            client.stop()
            ws.fail(CancellationError())
        }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        ws.deliver(.paged(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false))))
        try await waitUntil("checkpoint installed") { ws.receiveCalls == 2 }
        await client.historyViewportDidChange()
        client.paging?.invalidateHistory()
        #expect(client.paging?.showsHistoryRecovery == true)

        for (screen, output) in [(UInt16(1), "\u{1b}[?1049h"), (UInt16(0), "\u{1b}[?1049l")] {
            let receiveCount = ws.receiveCalls
            renderer.holdFlush = true
            ws.deliver(.binary(Data(output.utf8)))
            try await waitUntil("output drain") {
                renderer.flushContinuation != nil || ws.receiveCalls > receiveCount
            }
            #expect(renderer.flushContinuation != nil, "Refresh must wait for the native parser")
            renderer.activeScreen = screen
            renderer.flushContinuation?.resume()
            renderer.flushContinuation = nil
            try await waitUntil("output processed") { ws.receiveCalls > receiveCount }
            #expect(client.paging?.showsHistoryRecovery == (screen == 0))
        }
        #expect(client.paging?.status == .requiresRecovery)
    }

    @Test("Non-paged output waits for grid readiness and a suspended attachment cannot resume parsing")
    func suspendedNonPagedGridWaitDoesNotReadMoreOutput() async throws {
        let ws = DelayedReceiveWS()
        let renderer = PagingRenderer()
        renderer.holdResize = true
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("initial receive") { ws.receiveCalls == 1 }
        let snapshot = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .mac, cols: 120, rows: 50)
        ws.deliver(.text(WebControlEnvelope.ownership(snapshot).encoded()))
        try await waitUntil("receive after ownership announcement") { ws.receiveCalls == 2 }
        ws.deliver(.binary(Data("replay".utf8)))
        try await waitUntil("native grid wait") { renderer.resizeContinuation != nil }
        #expect(ws.receiveCalls == 2)
        client.suspend()
        renderer.resizeContinuation?.resume()
        try await waitUntil("resize completion") { !renderer.resized.isEmpty }
        #expect(ws.receiveCalls == 2)
    }

    @Test("""
@spec IOS-7.7: When a paging-capable mobile attachment opens or reconnects, the application shall install its current-screen checkpoint before live output, request older history on viewport demand, and keep live output and authorized input usable while that history is pending.
""", arguments: [false, true])
    func pagedScreenLiveInputAndReconnect(binary: Bool) async throws {
        let first = DelayedReceiveWS(paged: true)
        let second = DelayedReceiveWS(paged: true)
        let sequence = WebSocketSequence([first, second])
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() }, pagedRenderer: renderer)
        let retainedSession = client.session
        client.start()
        defer {
            client.stop()
            first.fail(CancellationError())
            second.fail(CancellationError())
        }
        try await waitUntil("initial paged receive") { first.receiveCalls == 1 }
        let checkpoint = PagedTerminalCheckpoint(incarnation: 1, id: 1, cols: 120, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)
        first.deliver(binary ? .paged(.checkpoint(checkpoint)) : .text(try PagedTerminalEnvelope(event: .checkpoint(checkpoint)).encoded()))
        try await waitUntil("installed current screen") { renderer.installed == [1] && first.receiveCalls == 2 }
        #expect(client.paging?.status == .available)
        #expect(first.sent.compactMap { frame -> PagedTerminalEnvelope? in
            guard case .text(let text) = frame else { return nil }
            return try? PagedTerminalEnvelope.parse(text)
        }.isEmpty)
        renderer.nearTop = true
        await client.historyViewportDidChange()
        #expect(client.paging?.status == .loading)

        renderer.holdResize = true
        first.deliver(.text(try PagedTerminalEnvelope(event: .grid(cols: 100, rows: 30)).encoded()))
        try await waitUntil("ordered resize to reach the renderer") { renderer.resizeContinuation != nil }
        #expect(first.receiveCalls == 2)
        renderer.resizeContinuation?.resume()
        try await waitUntil("resize applied before reading subsequent output") { first.receiveCalls == 3 }
        #expect(client.snapshotCanvasGrid == .init(cols: 100, rows: 30))
        #expect(renderer.resized == [.init(cols: 100, rows: 30)])
        first.deliver(.binary(Data("live output while history withheld".utf8)))
        try await waitUntil("live output consumed without a history reply") { first.receiveCalls == 4 }
        let hello = try #require(first.sent.compactMap { frame -> WebControlEnvelope? in
            guard case .text(let text) = frame else { return nil }
            return try? WebControlEnvelope.parse(Data(text.utf8))
        }.first)
        guard case .hello(let clientID, _, _, _, _, _, _) = hello else {
            Issue.record("Expected hello"); return
        }
        let ownership = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 120, rows: 24)
        client.handleTextFrame(WebControlEnvelope.ownership(ownership).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 100, rows: 30,
            widthPixels: 1200, heightPixels: 720, cellWidthPixels: 12, cellHeightPixels: 24))
        client.session.sendInput(Data("input".utf8))
        try await waitUntil("input forwarded while history remains pending") {
            first.sent.contains(.binary(Data("input".utf8)))
        }
        #expect(renderer.pages == 0)
        #expect(client.paging?.status == .loading)
        client.suspend()
        renderer.nearTop = false
        client.resume()
        try await waitUntil("replacement paged receive") { second.receiveCalls == 1 }
        second.deliver(binary ? .paged(.checkpoint(checkpoint)) : .text(try PagedTerminalEnvelope(event: .checkpoint(checkpoint)).encoded()))
        try await waitUntil("replacement checkpoint") { renderer.installed == [1, 1] && second.receiveCalls == 2 }
        #expect(client.session === retainedSession)
        #expect(renderer.generations[1] > renderer.generations[0])
        #expect(client.paging?.status == .available)
    }

    @Test("a cancelled pre-background dial cannot attach after resume")
    func staleDialIsRejectedAfterResume() async throws {
        let first = FakeWS()
        let second = FakeWS()
        let factory = DelayedFirstWebSocketFactory(first: first, second: second)
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { await factory.make() }
        )
        client.start()
        defer {
            factory.releaseFirst()
            client.stop()
        }
        try await waitUntil("the first dial to begin") {
            factory.isFirstCallPending
        }

        client.suspend()
        client.resume()
        _ = try await waitForHelloClientID(second)
        factory.releaseFirst()
        try await waitUntil("the stale dial to be rejected") {
            first.closed
        }

        #expect(first.closed)
        #expect(!second.closed)
    }

    @Test("a cancelled pre-background receive cannot apply state after resume")
    func staleReceiveFrameIsRejectedAfterResume() async throws {
        let first = DelayedReceiveWS()
        let second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { try sequence.next() }
        )
        client.start()
        defer { client.stop() }
        try await waitUntil("the first receive to begin") {
            first.receiveCalls == 1
        }

        client.suspend()
        client.resume()
        _ = try await waitForHelloClientID(second)
        let staleSnapshot = try DisplayOwnershipSnapshot(
            sessionName: "s",
            ownerClientID: DisplayClientID("stale-owner"),
            ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24),
            epoch: 1,
            revision: 1
        )
        first.deliver(.text(WebControlEnvelope.ownership(staleSnapshot).encoded()))
        try await expectNever("stale ownership or connection state") {
            client.ownershipSnapshot != nil || client.connectionState != .live
        }
    }

    @Test("a cancelled pre-background receive cannot end the resumed transport")
    func staleReceiveEndIsRejectedAfterResume() async throws {
        let first = DelayedReceiveWS()
        let second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { try sequence.next() }
        )
        client.start()
        defer { client.stop() }
        try await waitUntil("the first receive to begin") {
            first.receiveCalls == 1
        }

        client.suspend()
        client.resume()
        _ = try await waitForHelloClientID(second)
        first.fail(TerminalSessionClient.ClientError.sessionEnded(exitStatus: 0))
        try await expectNever("stale terminal end") {
            client.connectionState != .live || second.closed
        }
    }

    final class LegacyWS: WebSocketClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _sent: [WebSocketFrame] = []
        private var _resizes: [(cols: Int, rows: Int)] = []
        var sent: [WebSocketFrame] { lock.withLock { _sent } }
        var resizes: [(cols: Int, rows: Int)] { lock.withLock { _resizes } }
        var closed = false

        func send(_ frame: WebSocketFrame) async throws {
            lock.withLock { _sent.append(frame) }
        }

        func receive() async throws -> WebSocketFrame {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            throw CancellationError()
        }

        func close() { closed = true }

        func resize(cols: Int, rows: Int) async {
            lock.withLock { _resizes.append((cols, rows)) }
        }
    }

    private func textFrames(_ ws: FakeWS) -> [String] {
        ws.sent.compactMap { frame in
            if case let .text(text) = frame { return text }
            return nil
        }
    }

    private func envelopes(_ ws: FakeWS) -> [WebControlEnvelope] {
        textFrames(ws).compactMap { try? WebControlEnvelope.parse(Data($0.utf8)) }
    }

    private func binaryFrames(_ ws: FakeWS) -> [Data] {
        ws.sent.compactMap { frame in
            if case let .binary(data) = frame { return data }
            return nil
        }
    }

    private func binaryFrames(_ ws: LegacyWS) -> [Data] {
        ws.sent.compactMap { frame in
            if case let .binary(data) = frame { return data }
            return nil
        }
    }

    private func firstHelloClientID(_ ws: FakeWS) -> DisplayClientID? {
        for envelope in envelopes(ws) {
            if case let .hello(clientID, _, _, _, _, _, _) = envelope {
                return clientID
            }
        }
        return nil
    }

    private struct UnexpectedAsyncCondition: Error, CustomStringConvertible {
        let stage: String
        let observationWindow: Duration

        var description: String {
            "Unexpectedly observed \(stage) within \(observationWindow)"
        }
    }

    private func waitUntil(
        _ stage: String,
        timeout: Duration = .seconds(5),
        interval: Duration = .milliseconds(2),
        condition: () -> Bool
    ) async throws {
        do {
            try await RemoteConnectionTestSupport.pollUntil(
                timeout: timeout,
                interval: interval,
                stage: stage
            ) {
                condition()
            }
        } catch let error as RemoteConnectionTestSupport.PollTimeout {
            if condition() { return }
            throw error
        }
    }

    /// Negative async assertions have no success event to await. Observe a
    /// short quiet window and fail as soon as the forbidden effect appears.
    private func expectNever(
        _ stage: String,
        for observationWindow: Duration = .milliseconds(100),
        interval: Duration = .milliseconds(10),
        condition: () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: observationWindow)
        while clock.now < deadline {
            if condition() {
                throw UnexpectedAsyncCondition(
                    stage: stage,
                    observationWindow: observationWindow
                )
            }
            try await Task.sleep(for: interval)
        }
        if condition() {
            throw UnexpectedAsyncCondition(
                stage: stage,
                observationWindow: observationWindow
            )
        }
    }

    private func waitForHelloClientID(_ ws: FakeWS) async throws -> DisplayClientID {
        try await waitUntil("the initial WebSocket hello") {
            firstHelloClientID(ws) != nil
        }
        return try #require(firstHelloClientID(ws))
    }

    private func ownershipSnapshot(
        sessionName: String = "s",
        ownerClientID: DisplayClientID?,
        ownerKind: DisplayClientKind?,
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        epoch: UInt64 = 1,
        revision: UInt64 = 0
    ) throws -> DisplayOwnershipSnapshot {
        try DisplayOwnershipSnapshot(
            sessionName: sessionName,
            ownerClientID: ownerClientID,
            ownerKind: ownerKind,
            grid: DisplayGrid(cols: cols, rows: rows),
            epoch: epoch,
            revision: revision
        )
    }

    @discardableResult
    private func confirmOwner(
        _ client: SessionClient,
        ws: FakeWS,
        cols: UInt16 = 80,
        rows: UInt16 = 24,
        epoch: UInt64 = 1
    ) async throws -> DisplayClientID {
        let clientID = try await waitForHelloClientID(ws)
        let snapshot = try ownershipSnapshot(
            ownerClientID: clientID,
            ownerKind: .ios,
            cols: cols,
            rows: rows,
            epoch: epoch
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        #expect(client.isOwner)
        return clientID
    }

    private func confirmFollower(
        _ client: SessionClient,
        cols: UInt16 = 100,
        rows: UInt16 = 30,
        epoch: UInt64 = 1
    ) throws {
        let snapshot = try ownershipSnapshot(
            ownerClientID: DisplayClientID("other-client"),
            ownerKind: .web,
            cols: cols,
            rows: rows,
            epoch: epoch
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        #expect(client.isFollower)
    }

    @Test
    func sendingBytesFromTerminalGoesOutAsBinary() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        // Simulate libghostty surface emitting bytes.
        let input = Data([0x68, 0x69])   // "hi"
        client.session.sendInput(input)
        try await waitUntil("terminal input to reach the WebSocket") {
            binaryFrames(ws).contains(input)
        }
    }

    /// The committed software-keyboard path maps Return's LF to CR, while raw
    /// libghostty bytes remain untouched so Ctrl+J can still emit LF. IOS-6.3.
    @Test("""
    @spec IOS-6.3: When committed software-keyboard input supplies a newline, the application shall translate it to a single CR byte (`0x0D`) before sending it to the server. Bytes emitted by libghostty's terminal session shall otherwise pass through unchanged, including Ctrl+J's LF byte (`0x0A`).
    """)
    func softwareReturnMapsToCRWithoutChangingRawTerminalLF() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)

        client.sendSoftwareKeyboardText("\n")
        try await waitUntil("software-keyboard Return to reach the WebSocket as CR") {
            binaryFrames(ws).contains(Data([0x0D]))
        }

        client.session.sendInput(Data([0x0A]))
        try await waitUntil("raw terminal LF to reach the WebSocket unchanged") {
            binaryFrames(ws).contains(Data([0x0A]))
        }

        #expect(binaryFrames(ws).contains(Data([0x0D])))
        #expect(binaryFrames(ws).contains(Data([0x0A])))
    }

    /// The in-app "Newline" button has to send a literal LF — it exists
    /// precisely to reach the newline code that the keyboard's Return
    /// can no longer emit after IOS-6.3. IOS-6.4.
    @Test("""
    @spec IOS-6.4: When the user taps the terminal control bar's "Insert newline" control, the application shall send a single literal LF byte (`0x0A`) to the remote session via `SessionClient.insertNewline()`. This is the explicit way to insert a multi-line boundary into a TUI prompt after software Return has been reserved for submission.
    """)
    func insertNewlineSendsLiteralLF() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.insertNewline()
        try await waitUntil("literal newline to reach the WebSocket") {
            binaryFrames(ws).contains(Data([0x0A]))
        }
        #expect(binaryFrames(ws).contains(Data([0x0A])))
    }

    /// The visible return-arrow control in the terminal chrome is used as
    /// "submit" by prompt-driven TUIs, so it must send CR directly.
    @Test
    func submitReturnSendsCR() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.submitReturn()
        try await waitUntil("submit Return to reach the WebSocket") {
            binaryFrames(ws).contains(Data([0x0D]))
        }
        #expect(binaryFrames(ws).contains(Data([0x0D])))
    }

    @Test
    func softwareKeyboardTextSendsRawUTF8WithoutPasteWrappers() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendSoftwareKeyboardText("abc")
        try await waitUntil("software-keyboard text to reach the WebSocket") {
            binaryFrames(ws).contains(Data("abc".utf8))
        }
        #expect(binaryFrames(ws).contains(Data("abc".utf8)))
        #expect(!binaryFrames(ws).contains(Data("\u{1B}[200~".utf8)))
        #expect(!binaryFrames(ws).contains(Data("\u{1B}[201~".utf8)))
    }

    @Test("@spec IOS-6.51: When committed keyboard text contains a carriage return within a larger edit, the application shall send the entire edit as one bracketed paste so that no partial line submits.",
          arguments: ["first\rsecond", "first\r\nsecond", "\r\n"])
    func embeddedReturnStaysInsideKeyboardEdit(_ text: String) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        let before = binaryFrames(ws).count
        client.sendSoftwareKeyboardText(text)
        client.sendSoftwareKeyboardText("\r")
        try await waitUntil("keyboard edit and separate Return") {
            binaryFrames(ws).count >= before + 2
        }
        #expect(Array(binaryFrames(ws).dropFirst(before)) == [
            Data("\u{1B}[200~\(text)\u{1B}[201~".utf8), Data([0x0D])
        ])
    }

    @Test
    func softwareKeyboardNewlineSubmitsAsCR() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendSoftwareKeyboardText("\n")
        try await waitUntil("software-keyboard newline to reach the WebSocket as CR") {
            binaryFrames(ws).contains(Data([0x0D]))
        }
        #expect(binaryFrames(ws).contains(Data([0x0D])))
        #expect(!binaryFrames(ws).contains(Data([0x0A])))
    }

    @Test
    func softwareKeyboardDeleteSendsDEL() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.deleteBackward()
        try await waitUntil("delete byte to reach the WebSocket") {
            binaryFrames(ws).contains(Data([0x7F]))
        }
        #expect(binaryFrames(ws).contains(Data([0x7F])))
    }

    @Test
    func terminalControlKeysSendExpectedEscapeSequences() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendEscape()
        client.sendTab()
        client.sendArrow(.up)
        client.sendArrow(.down)
        client.sendArrow(.left)
        client.sendArrow(.right)
        try await waitUntil("all terminal control keys to reach the WebSocket") {
            let frames = binaryFrames(ws)
            return frames.contains(Data([0x1B]))
                && frames.contains(Data([0x09]))
                && frames.contains(Data("\u{1B}[A".utf8))
                && frames.contains(Data("\u{1B}[B".utf8))
                && frames.contains(Data("\u{1B}[D".utf8))
                && frames.contains(Data("\u{1B}[C".utf8))
        }
        #expect(binaryFrames(ws).contains(Data([0x1B])))
        #expect(binaryFrames(ws).contains(Data([0x09])))
        #expect(binaryFrames(ws).contains(Data("\u{1B}[A".utf8)))
        #expect(binaryFrames(ws).contains(Data("\u{1B}[B".utf8)))
        #expect(binaryFrames(ws).contains(Data("\u{1B}[D".utf8)))
        #expect(binaryFrames(ws).contains(Data("\u{1B}[C".utf8)))
    }

    @Test
    func terminalControlCharactersSendControlBytes() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendControl(.c)
        client.sendControl(.d)
        try await waitUntil("terminal control characters to reach the WebSocket") {
            let frames = binaryFrames(ws)
            return frames.contains(Data([0x03])) && frames.contains(Data([0x04]))
        }
        #expect(binaryFrames(ws).contains(Data([0x03])))
        #expect(binaryFrames(ws).contains(Data([0x04])))
    }

    @Test("shifted tray navigation reaches the remote session unchanged")
    func shiftedTrayNavigationSendsExpectedSequences() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendTab(shift: true)
        client.sendArrow(.up, shift: true)
        client.sendArrow(.down, shift: true)
        client.sendArrow(.left, shift: true)
        client.sendArrow(.right, shift: true)
        let expected = ["\u{1B}[Z", "\u{1B}[1;2A", "\u{1B}[1;2B", "\u{1B}[1;2D", "\u{1B}[1;2C"]
            .map { Data($0.utf8) }
        try await waitUntil("shifted tray keys to reach the WebSocket") {
            binaryFrames(ws).count == expected.count
        }
        #expect(Set(binaryFrames(ws)) == Set(expected))
    }

    /// Multi-byte terminal buffers with embedded LFs pass through unchanged.
    @Test
    func multiByteBufferWithEmbeddedLFIsNotTranslated() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        let paste = Data([0x68, 0x0A, 0x69])   // "h\ni"
        client.session.sendInput(paste)
        try await waitUntil("multi-byte input to reach the WebSocket") {
            binaryFrames(ws).contains(paste)
        }
        #expect(binaryFrames(ws).contains(paste))
    }

    @Test("""
    @spec IOS-11.9: When pasting clipboard text, the application shall remove embedded paste delimiters and unsafe control characters, preserve tabs and line endings, and send one bracketed-paste frame.
    """)
    func sendPasteWrapsInBracketedPasteDelimiters() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendPaste("he\u{1B}[201~l\u{0}l\u{1B}[200~o")
        let expected = Data("\u{1B}[200~hello\u{1B}[201~".utf8)
        try await waitUntil("bracketed paste to reach the WebSocket") {
            binaryFrames(ws).contains(expected)
        }
        #expect(binaryFrames(ws).contains(expected))
    }

    @Test("""
    @spec IOS-11.8: When the user taps Paste in the long-press menu, the application shall upload a clipboard image when present, otherwise send non-empty clipboard text as bracketed paste; an empty clipboard shall be a silent no-op.
    """)
    func pasteFromClipboardSelectsImagesBeforeText() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pasteboard = try #require(UIPasteboard(name: .init(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        pasteboard.string = "hello"
        #expect(client.pasteFromClipboard(pasteboard))
        try await waitUntil("clipboard text") { !binaryFrames(ws).isEmpty }
        let initialFrames = binaryFrames(ws)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        pasteboard.items = [["public.png": try #require(image.pngData()), "public.utf8-plain-text": "image text"]]
        #expect(!client.pasteFromClipboard(pasteboard))
        // No capability was advertised, so an image produces an error and
        // cannot accidentally fall through to the clipboard's text flavor.
        #expect(client.imagePasteError != nil)
        #expect(binaryFrames(ws) == initialFrames)
        pasteboard.items = []
        #expect(!client.pasteFromClipboard(pasteboard))
        #expect(binaryFrames(ws) == initialFrames)
    }

    @Test("""
    @spec IOS-11.21: When the user sends Ctrl+V with an image on the mobile clipboard, the application shall upload that image; if the clipboard has no image, then Ctrl+V shall retain its terminal control-byte behavior.
    """)
    func controlVPastesLocalImageOrPreservesControlByte() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pasteboard = try #require(UIPasteboard(name: .init(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendControlByte(0x16, pasteboard: pasteboard)
        try await waitUntil("ordinary Ctrl+V") { binaryFrames(ws).contains(Data([0x16])) }
        ws.clearSent()
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        pasteboard.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        client.sendControlByte(0x16, pasteboard: pasteboard)
        try await waitUntil("Ctrl+V image upload") { client.imagePasteProgress == 1 }
        #expect(binaryFrames(ws).isEmpty)
    }

    @Test
    func stickyControlVPastesImageAndPreservesMultiByteInput() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pasteboard = try #require(UIPasteboard(name: .init(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        client.imagePasteboard = pasteboard
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        pasteboard.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let rawInput = Data([0x61, 0x16, 0x62])
        client.session.sendInput(rawInput)
        try await waitUntil("raw multi-byte input") { binaryFrames(ws).contains(rawInput) }
        ws.clearSent()
        // libghostty's sticky Ctrl modifier writes through this session callback.
        client.session.sendInput(Data([0x16]))
        try await waitUntil("sticky Ctrl+V processed") {
            client.imagePasteProgress != nil || !binaryFrames(ws).isEmpty
        }
        #expect(client.imagePasteProgress != nil)
        #expect(binaryFrames(ws).isEmpty)
    }

    @Test("""
    @spec IOS-11.22: While an image paste awaits host confirmation, the mobile application shall queue subsequent terminal input in order and send it only after a successful confirmation; if image paste fails or the input queue exceeds its limit, then the application shall discard queued input and explain the failure. When the terminal is hidden before that confirmation, the application shall discard queued input.
    """, arguments: [false, true])
    func imagePasteOrdersLaterInputAfterConfirmation(fails: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        client.sendSoftwareKeyboardText("describe this")
        client.submitReturn()
        try await waitUntil("image upload finished") { imageCommitID(ws) != nil }
        // Give unrelated input Tasks time to run before checking the barrier.
        for _ in 0..<20 { await Task.yield() }
        #expect(binaryFrames(ws).isEmpty)
        let id = try #require(imageCommitID(ws))
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: fails ? "Rejected" : nil)).encoded())
        if fails {
            try await waitUntil("failed paste cancellation") {
                ws.sent.contains { frame in
                    guard case .text(let text) = frame,
                          case .imagePaste(.cancel(let cancelledID)) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return false }
                    return cancelledID == id
                }
            }
            #expect(binaryFrames(ws).isEmpty)
            #expect(client.imagePasteError?.contains("discarded") == true)
        } else {
            // Duplicate acknowledgement must not cancel or restart delivery.
            client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
            try await waitUntil("queued input delivered") { binaryFrames(ws).count == 2 }
            #expect(binaryFrames(ws) == [Data("describe this".utf8), Data([0x0D])])
        }
    }

    @Test("@spec IOS-11.40: When mobile pastes a clipboard image into a Linux pane, the application shall upload a named PNG only if the pane advertises file uploads, even when an older runner advertises a clipboard.", arguments: [false, true], [false, true])
    func linuxImageUsesFileUpload(files: Bool, clipboard: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.isLinuxHost = true
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        if clipboard { client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded()) }
        if files { client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded()) }
        let board = try #require(UIPasteboard(name: .init(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: board.name) }
        board.image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { context in
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        client.sendControlByte(0x16, pasteboard: board)
        if files {
            try await waitUntil("image committed as file") { imageCommitID(ws) != nil }
            #expect(uploadBegins(ws).first?.fileName == "clipboard.png")
        } else {
            #expect(client.imagePasteError != nil)
            #expect(uploadBegins(ws).isEmpty)
        }
        #expect(binaryFrames(ws).isEmpty)
    }

    private func stagedFiles(_ contents: [String: Data]) throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try contents.keys.sorted().map { name in
            let url = folder.appendingPathComponent(name)
            try contents[name]!.write(to: url)
            return url
        }
    }

    private func uploadBegins(_ ws: FakeWS) -> [(id: UUID, fileName: String?)] {
        ws.sent.compactMap { frame in
            guard case .text(let text) = frame,
                  case .imagePaste(.begin(let id, _, let fileName)) = try? WebControlEnvelope.parse(Data(text.utf8))
            else { return nil }
            return (id, fileName)
        }
    }

    @Test("""
    @spec IOS-11.34: When the user pastes or drops files on mobile, the application shall upload each file in turn to the pane's host under its own name and remove the copy saved on the device, holding later typing until the host has typed every file's path. If the terminal is hidden first, then the application shall stop uploading, remove the remaining copies and say what was not pasted.
    """)
    func filePasteUploadsEachFileThenReleasesTyping() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        let files = try stagedFiles(["a.pdf": Data("one".utf8), "b.txt": Data("two".utf8)])
        client.sendFilePaste(files)
        client.sendSoftwareKeyboardText("read these")

        try await waitUntil("first file committed") { imageCommitID(ws) != nil }
        let first = try #require(uploadBegins(ws).first)
        #expect(first.fileName == "a.pdf")
        #expect(!FileManager.default.fileExists(atPath: files[0].path))
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: first.id, error: nil)).encoded())

        try await waitUntil("second file begun") { uploadBegins(ws).count == 2 }
        let second = uploadBegins(ws)[1]
        #expect(second.fileName == "b.txt")
        try await waitUntil("second file committed") {
            ws.sent.contains { frame in
                guard case .text(let text) = frame,
                      case .imagePaste(.commit(let id)) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return false }
                return id == second.id
            }
        }
        #expect(binaryFrames(ws).isEmpty)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: second.id, error: nil)).encoded())
        try await waitUntil("held typing delivered") { binaryFrames(ws).count == 1 }
        #expect(binaryFrames(ws) == [Data("read these".utf8)])
        #expect(!FileManager.default.fileExists(atPath: files[1].path))
        #expect(client.imagePasteError == nil)
    }

    @Test("""
    @spec IOS-11.35: If the pane's host does not accept file uploads or a pasted or dropped file is larger than 10 MB, then the mobile application shall explain why, remove the device copies, and type nothing.
    """, arguments: [false, true])
    func filePasteRefusesWithoutTypingADevicePath(oversized: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        if oversized { client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded()) }
        let size = oversized ? ImagePasteMessage.maxImageBytes + 1 : 3
        let files = try stagedFiles(["a.pdf": Data(count: size)])
        client.sendFilePaste(files)
        #expect(client.imagePasteError?.contains(oversized ? "10 MB" : "updated Graftty host") == true)
        #expect(client.imagePasteProgress == nil)
        #expect(!FileManager.default.fileExists(atPath: files[0].path))
        try await expectNever("anything sent") { !binaryFrames(ws).isEmpty || !uploadBegins(ws).isEmpty }
    }

    @Test
    func refusedFilePasteStaysExplainedAfterTheCurrentPasteFinishes() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        let first = try stagedFiles(["a.pdf": Data("one".utf8)])
        client.sendFilePaste(first)
        let late = try stagedFiles(["b.pdf": Data("two".utf8)])
        client.sendFilePaste(late)
        #expect(!FileManager.default.fileExists(atPath: late[0].path))

        try await waitUntil("first file committed") { imageCommitID(ws) != nil }
        let id = try #require(uploadBegins(ws).first?.id)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
        #expect(client.imagePasteProgress == nil)
        #expect(client.imagePasteError?.contains("Wait for the current paste") == true)
    }

    @Test
    func filePasteSendsTheNameTheFileHadBeforeStaging() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        // TerminalFileStaging names a staged copy `<name>-<seconds>[-n].<ext>`.
        client.sendFilePaste(try stagedFiles(["My Report-1733500000-2.pdf": Data("one".utf8)]))
        try await waitUntil("file begun") { !uploadBegins(ws).isEmpty }
        #expect(uploadBegins(ws).first?.fileName == "My Report.pdf")
    }

    @Test
    func interruptedFilePasteSaysFile() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        client.sendFilePaste(try stagedFiles(["a.pdf": Data("one".utf8)]))
        try await waitUntil("file committed") { imageCommitID(ws) != nil }
        let other = try ownershipSnapshot(ownerClientID: DisplayClientID("other"), ownerKind: .mac,
                                          cols: 80, rows: 24, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(other).encoded())
        #expect(client.imagePasteError?.hasPrefix("File paste was interrupted") == true)
    }

    @Test
    func emptyFilePasteSaysTheFileIsEmpty() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        client.sendFilePaste(try stagedFiles(["empty.bin": Data()]))
        try await waitUntil("refused") { client.imagePasteError != nil }
        #expect(client.imagePasteError?.contains("empty") == true)
        #expect(uploadBegins(ws).isEmpty)
    }

    private func imageCommitID(_ ws: FakeWS) -> UUID? { imageCommits(ws).first }
    private func imageCommits(_ ws: FakeWS) -> [UUID] {
        ws.sent.compactMap { frame -> UUID? in
            guard case .text(let text) = frame,
                  case .imagePaste(.commit(let id)) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return nil }
            return id
        }
    }

    @Test
    func imagePasteChecksCapabilityBeforeDecodingClipboardImage() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        let pasteboard = try #require(UIPasteboard(name: .init(UUID().uuidString), create: true))
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        pasteboard.items = [["public.png": Data([1, 2, 3])]]
        #expect(pasteboard.hasImages)
        client.pasteFromClipboard(pasteboard)
        #expect(client.imagePasteError?.contains("updated Graftty host") == true)
        #expect(client.imagePasteProgress == nil)
    }

    @Test
    func imagePasteQueueOverflowCancelsInsteadOfSubmittingPartialInput() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        client.sendSoftwareKeyboardText("describe this")
        client.sendSoftwareKeyboardText(String(repeating: "x", count: 1_048_576))
        #expect(client.imagePasteProgress == nil)
        #expect(client.imagePasteError?.contains("discarded") == true)
        for _ in 0..<20 { await Task.yield() }
        #expect(binaryFrames(ws).isEmpty)
        #expect(imageCommitID(ws) == nil)
    }

    @Test
    func imagePasteDropsQueuedReturnWhenOwnershipChangesBeforeFlush() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        client.sendSoftwareKeyboardText("describe this")
        client.submitReturn()
        try await waitUntil("image commit") { imageCommitID(ws) != nil }
        let id = try #require(imageCommitID(ws))
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
        try confirmFollower(client, epoch: 2)
        for _ in 0..<20 { await Task.yield() }
        #expect(binaryFrames(ws).isEmpty)
        #expect(client.imagePasteError?.contains("discarded") == true)
    }

    @Test
    func suspendCancelsImagePasteAndDoesNotReplayIt() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        client.submitReturn()
        client.suspend()
        #expect(client.imagePasteProgress == nil)
        #expect(client.imagePasteError != nil)
        await Task.yield()
        #expect(!ws.sent.contains { frame in
            guard case .text(let text) = frame,
                  case .imagePaste(.commit) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return false }
            return true
        })
        #expect(binaryFrames(ws).isEmpty)
    }

    @Test("""
    @spec IOS-11.19: When the user pastes an image to a capable host, the mobile application shall send image control frames, show upload progress until the host replies, and shall not inject image bytes or Ctrl+V into the PTY itself.
    """)
    func imagePasteUsesControlFramesAndWaitsForHost() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        try await waitUntil("image upload commit") {
            ws.sent.contains { frame in
                guard case .text(let text) = frame,
                      case .imagePaste(.commit) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return false }
                return true
            }
        }
        #expect(client.imagePasteProgress == 1)
        #expect(binaryFrames(ws).isEmpty)
        let id = try #require(ws.sent.compactMap { frame -> UUID? in
            guard case .text(let text) = frame,
                  case .imagePaste(.commit(let id)) = try? WebControlEnvelope.parse(Data(text.utf8)) else { return nil }
            return id
        }.first)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: nil)).encoded())
        #expect(client.imagePasteProgress == nil)
        #expect(client.imagePasteError == nil)
    }

    @Test("""
    @spec IOS-11.20: If a host lacks the required paste capability (file upload on Linux or clipboard image paste on Mac), then the mobile application shall explain the requirement and shall not send the image or Ctrl+V.
    """)
    func imagePasteRequiresHostSupport() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendImagePaste(Data([1]))
        #expect(client.imagePasteError != nil)
        #expect(client.imagePasteProgress == nil)
        #expect(binaryFrames(ws).isEmpty)
    }

    @Test
    func sendPastePreservesEmbeddedNewlinesVerbatim() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        client.sendPaste("a\nb")
        let expected = Data("\u{1B}[200~a\nb\u{1B}[201~".utf8)
        try await waitUntil("multi-line bracketed paste to reach the WebSocket") {
            binaryFrames(ws).contains(expected)
        }
        #expect(binaryFrames(ws).contains(expected))
        // IOS-6.3's committed software Return normalization does not apply here.
        #expect(!binaryFrames(ws).contains(Data("\u{1B}[200~a\rb\u{1B}[201~".utf8)))
    }

    @Test
    func sendPasteSkipsEmptyPayload() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws)
        let before = binaryFrames(ws).count
        client.sendPaste("")
        try await expectNever("a frame for an empty paste") {
            binaryFrames(ws).count != before
        }
        #expect(binaryFrames(ws).count == before)
    }

    @Test
    func stopClosesWebSocket() async throws {
        let ws = FakeWS()
        let factory = DelayedFirstWebSocketFactory(first: ws, second: FakeWS())
        let client = SessionClient(sessionName: "s", webSocketFactory: { await factory.make() })
        client.start()
        defer {
            factory.releaseFirst()
            client.stop()
        }
        try await waitUntil("the socket factory to suspend") { factory.isFirstCallPending }
        client.stop()
        // Complete an already-running factory after cancellation. A dial
        // cancelled before its factory starts has no socket to close.
        factory.releaseFirst()
        try await waitUntil("the stopped client's pending WebSocket to close") {
            ws.closed
        }
        #expect(ws.closed)
    }

    @Test("A delayed socket factory retains cleanup requested before its continuation is installed")
    func delayedFactoryRetainsEarlyRelease() async throws {
        let first = FakeWS()
        let factory = DelayedFirstWebSocketFactory(first: first, second: FakeWS())
        factory.releaseFirst()
        var received: FakeWS?
        let operation = Task { @MainActor in received = await factory.make() }
        defer {
            factory.releaseFirst()
            operation.cancel()
        }
        try await waitUntil("the factory to honor its early release") { received != nil }
        #expect(received === first)
    }

    @Test("""
    @spec IOS-4.18: While a `SessionClient` is operating as a worktree-detail pane preview (`IOS-4.10`, `IOS-4.12`), it shall identify itself with `DisplayClientRole.preview`, report `visible=false`, never claim display ownership, never forward libghostty bytes to the server, and never send takeover or `ownerResize` frames. Preview sizing shall render the authoritative grid locally; only fullscreen terminal input or an explicit fullscreen Take Control action can change the display owner.
    """)
    func previewRoleDoesNotForwardLibghosttyBytes() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, role: .preview)
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(ws)
        client.session.sendInput(Data([0x68, 0x69]))
        try await expectNever("a preview terminal-input frame") {
            !binaryFrames(ws).isEmpty
        }
        #expect(binaryFrames(ws).isEmpty)
    }

    @Test
    func previewRoleSendsPreviewHelloAndInvisible() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, role: .preview)
        client.handleViewport(InMemoryTerminalViewport(
            columns: 100, rows: 30,
            widthPixels: 0, heightPixels: 0,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(ws)
        guard case let .hello(_, kind, role, visible, cols, rows, _)? = envelopes(ws).first else {
            Issue.record("Expected preview hello text frame")
            return
        }
        #expect(kind == .ios)
        #expect(role == .preview)
        #expect(!visible)
        #expect(cols == 100)
        #expect(rows == 30)
    }

    @Test
    func previewRoleDoesNotEmitResizeOrTakeoverOnViewportOrFirstByte() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, role: .preview)
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(ws)
        client.handleViewport(InMemoryTerminalViewport(
            columns: 80, rows: 24,
            widthPixels: 0, heightPixels: 0,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        client.session.sendInput(Data([0x68]))
        client.handleViewport(InMemoryTerminalViewport(
            columns: 60, rows: 24,
            widthPixels: 0, heightPixels: 0,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        try await expectNever("a preview resize or takeover frame") {
            envelopes(ws).contains { envelope in
                switch envelope {
                case .resize, .ownerResize, .takeControl:
                    return true
                case .hello, .grid, .ownership, .imagePaste, .visibility, .pause, .resume, .streamSync, .resumeAck:
                    return false
                }
            }
        }
        let controlAttempts = envelopes(ws).filter { envelope in
            switch envelope {
            case .resize, .ownerResize, .takeControl:
                return true
            case .hello, .grid, .ownership, .imagePaste, .visibility, .pause, .resume, .streamSync, .resumeAck:
                return false
            }
        }
        #expect(controlAttempts.isEmpty)
    }

    @Test
    func sendsHelloOnOpenWithFreshInteractiveIdentity() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.handleViewport(InMemoryTerminalViewport(
            columns: 100, rows: 30,
            widthPixels: 0, heightPixels: 0,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(ws)
        guard case let .hello(clientID, kind, role, visible, cols, rows, _)? = envelopes(ws).first else {
            Issue.record("Expected hello text frame")
            return
        }
        #expect(!clientID.rawValue.isEmpty)
        #expect(kind == .ios)
        #expect(role == .interactive)
        #expect(visible)
        #expect(cols == 100)
        #expect(rows == 30)
    }

    /// Drives `client.lastIOSViewport` to a known `(cols, rows)` so ownership
    /// controls and owner resizes have a deterministic grid to report.
    private func primeViewport(_ client: SessionClient, columns: UInt16, rows: UInt16) {
        client.handleViewport(InMemoryTerminalViewport(
            columns: columns, rows: rows,
            widthPixels: 0, heightPixels: 0,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
    }

    @Test("Follower input attempts request takeover but do not send binary frames before confirmation")
    func followerInputAttemptsRequestTakeoverWithoutSendingBinaryFramesBeforeConfirmation() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 80, rows: 24)
        _ = try await waitForHelloClientID(ws)
        try confirmFollower(client)
        ws.clearSent()

        client.session.sendInput(Data([0x68]))
        client.sendSoftwareKeyboardText("abc")
        client.deleteBackward()
        client.sendEscape()
        client.sendTab()
        client.sendArrow(.up)
        client.sendControl(.c)
        client.sendPaste("paste")
        client.insertNewline()
        client.submitReturn()
        try await waitUntil("the follower's single takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        try await expectNever("follower binary input or a duplicate takeover before confirmation") {
            !binaryFrames(ws).isEmpty || envelopes(ws).filter {
                if case .takeControl = $0 { return true }
                return false
            }.count > 1
        }

        #expect(binaryFrames(ws).isEmpty)
        let takeovers = envelopes(ws).filter {
            if case .takeControl = $0 { return true }
            return false
        }
        #expect(takeovers.count == 1)
    }

    @Test("@spec IOS-4.72: When a mobile terminal client is released during a suspended socket send, the application shall close the socket and release the client.", arguments: [false, true])
    func deinitClosesSocketWithSuspendedSend(pauseHello: Bool) async throws {
        let ws = FakeWS()
        var client: SessionClient? = SessionClient(sessionName: "s", webSocketFactory: { ws })
        weak let released = client
        defer {
            client?.stop()
            ws.releaseSend()
        }
        if pauseHello { ws.pauseNextSend() }
        client?.start()
        if let client {
            primeViewport(client, columns: 80, rows: 24)
            if !pauseHello {
                try await confirmOwner(client, ws: ws, cols: 80, rows: 24)
                ws.pauseNextSend()
                client.sendSoftwareKeyboardText("pending")
            }
        }
        try await waitUntil("suspended send") { ws.hasPausedSend }

        client = nil
        try await waitUntil("client deinit closes its socket") { released == nil && ws.closed }
    }

    @Test("@spec IOS-4.71: When a mobile client types before its first ownership snapshot, the application shall allow a fresh takeover after a later ownership change.")
    func earlyInputCanRecoverFromLostTakeover() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 80, rows: 24)
        _ = try await waitForHelloClientID(ws)

        client.sendSoftwareKeyboardText("early")
        try confirmFollower(client, epoch: 1)
        func takeovers() -> Int {
            envelopes(ws).filter { if case .takeControl = $0 { return true }; return false }.count
        }
        try await waitUntil("first takeover") { takeovers() == 1 }
        try confirmFollower(client, epoch: 2)
        client.sendSoftwareKeyboardText("retry")
        try await waitUntil("fresh takeover after ownership changes") { takeovers() == 2 }
    }

    @Test("Follower input claims ownership and flushes queued bytes after confirmation")
    func followerInputClaimsOwnershipAndFlushesQueuedBytesAfterConfirmation() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 90, rows: 28)
        let clientID = try await waitForHelloClientID(ws)
        try confirmFollower(client, cols: 120, rows: 40, epoch: 1)
        ws.clearSent()

        client.sendSoftwareKeyboardText("a")
        client.deleteBackward()
        client.sendPaste("p")
        try await waitUntil("the follower's takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        try await expectNever("follower binary input or a duplicate takeover before confirmation") {
            !binaryFrames(ws).isEmpty || envelopes(ws).filter {
                if case .takeControl = $0 { return true }
                return false
            }.count > 1
        }

        #expect(binaryFrames(ws).isEmpty)
        let takeovers = envelopes(ws).filter {
            if case .takeControl = $0 { return true }
            return false
        }
        #expect(takeovers.count == 1)
        // IOS-4.40: a follower canvas is active (120x40), so the claim carries
        // that authoritative grid, not the memoized pre-canvas viewport.
        #expect(takeovers.first == .takeControl(clientID: clientID, kind: .ios, cols: 120, rows: 40))

        let owned = try ownershipSnapshot(
            ownerClientID: clientID,
            ownerKind: .ios,
            cols: 120,
            rows: 40,
            epoch: 2
        )
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 90, rows: 28, widthPixels: 1080, heightPixels: 672,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        let expectedPaste = Data("\u{1B}[200~p\u{1B}[201~".utf8)
        try await waitUntil("queued follower input to flush after ownership confirmation") {
            let frames = binaryFrames(ws)
            return frames.contains(Data("a".utf8))
                && frames.contains(Data([0x7F]))
                && frames.contains(expectedPaste)
        }

        #expect(binaryFrames(ws).contains(Data("a".utf8)))
        #expect(binaryFrames(ws).contains(Data([0x7F])))
        #expect(binaryFrames(ws).contains(expectedPaste))
    }

    @Test
    func explicitTakeControlSendsTakeoverWithCanvasGrid() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 80, rows: 24)
        _ = try await waitForHelloClientID(ws)
        try confirmFollower(client, cols: 120, rows: 40)

        client.takeControl()
        try await waitUntil("the explicit takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }

        let takeovers = envelopes(ws).compactMap { envelope -> (DisplayClientID, DisplayClientKind, UInt16, UInt16)? in
            if case let .takeControl(clientID, kind, cols, rows) = envelope {
                return (clientID, kind, cols, rows)
            }
            return nil
        }
        #expect(takeovers.count == 1)
        #expect(takeovers.first?.1 == .ios)
        #expect(takeovers.first?.2 == 120)
        #expect(takeovers.first?.3 == 40)
    }

    @Test("@spec IOS-13.26: When the user swipes an iPhone question card to open an identified agent pane, the application shall open that pane and request control once its terminal is shown and connected.", .timeLimit(.minutes(1)))
    func terminalOpenedBySwipeClaimsControlAfterOwnershipArrives() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "swipe-open", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 80, rows: 24)
        let clientID = try await waitForHelloClientID(ws)
        let host = Host(label: "Mac", baseURL: URL(string: "https://fixture.invalid")!)
        let step = SessionStep(host: host, sessionName: client.sessionName, title: "Agent", takesControl: true)
        let view = SingleSessionView(step: step, navigationPath: .constant(NavigationPath()), initialClient: client)
            .environment(\.scenePhase, .inactive)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 700))
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        window.rootViewController?.view.layoutIfNeeded()
        let takeover = WebControlEnvelope.takeControl(clientID: clientID, kind: .ios, cols: 120, rows: 40)
        #expect(!envelopes(ws).contains(takeover))

        try confirmFollower(client, cols: 120, rows: 40)
        try await waitUntil("takeover after the ownership snapshot") { envelopes(ws).contains(takeover) }
        #expect(envelopes(ws).filter { $0 == takeover }.count == 1)
    }

    @Test("A request for control waits until the host knows that the terminal is visible, even if it is hidden again first",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func controlFollowsAPendingVisibilityReport(returnsToChat: Bool) async throws {
        let ws = DelayedReceiveWS(holdVisibility: true)
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { ws.releaseVisibility(); client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("a connection") { ws.receiveCalls == 1 }
        try confirmFollower(client)

        func controls() -> [WebControlEnvelope] {
            ws.sent.compactMap { frame in
                guard case .text(let text) = frame, let envelope = try? WebControlEnvelope.parse(Data(text.utf8)) else { return nil }
                switch envelope {
                case .visibility, .takeControl: return envelope
                default: return nil
                }
            }
        }
        func requests() -> Int { controls().filter { if case .takeControl = $0 { true } else { false } }.count }
        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        client.takeControl()
        try await waitUntil("the held report") { ws.visibilityPending }
        try await expectNever("a request before the report", for: .milliseconds(200)) { !controls().isEmpty }
        if returnsToChat {
            client.setVisibility(.hidden)
            ws.releaseVisibility()
            try await waitUntil("the report that it is hidden") { ws.visibilityPending && controls() == [.visibility(.visible)] }
            ws.releaseVisibility()
            try await waitUntil("the host to know") { controls().last == .visibility(.hidden) }
            try await expectNever("a request while hidden", for: .milliseconds(200)) { requests() > 0 }
            client.setVisibility(.visible)
            try await waitUntil("the next held report") { ws.visibilityPending }
            try await expectNever("a request before that report", for: .milliseconds(200)) { requests() > 0 }
        }
        ws.releaseVisibility()
        try await waitUntil("the request") { requests() > 0 }
        #expect(controls().dropLast().last == .visibility(.visible))
        try await expectNever("a second request", for: .milliseconds(200)) { requests() > 1 }
    }

    @Test("@spec IOS-4.40: When a follower presenting an authoritative canvas requests display control, the application shall claim at the canvas's authoritative grid rather than a memoized pre-canvas viewport, so the claim itself never resizes the PTY; the confirmed physical viewport that follows carries the owner's real grid.")
    func followerCanvasClaimUsesAuthoritativeGridNotStalePlaceholderViewport() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        // A pre-layout placeholder tick (observed on device as 31x10) is the
        // last memoized viewport before the follower canvas takes over.
        primeViewport(client, columns: 31, rows: 10)
        let clientID = try await waitForHelloClientID(ws)
        try confirmFollower(client, cols: 94, rows: 44)
        ws.clearSent()

        client.takeControl()
        try await waitUntil("the takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        let takeovers = envelopes(ws).filter {
            if case .takeControl = $0 { return true }
            return false
        }
        #expect(takeovers == [.takeControl(clientID: clientID, kind: .ios, cols: 94, rows: 44)])
    }

    @Test
    func ownerlessSessionCanExplicitlyTakeControl() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 90, rows: 28)
        let clientID = try await waitForHelloClientID(ws)
        let snapshot = try ownershipSnapshot(
            ownerClientID: nil,
            ownerKind: nil,
            cols: 120,
            rows: 40,
            epoch: 3
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        #expect(client.isOwnerless)
        #expect(client.canTakeControl)

        client.takeControl()
        try await waitUntil("the ownerless session's takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }

        let takeover = envelopes(ws).first {
            if case .takeControl = $0 { return true }
            return false
        }
        // IOS-4.40: an ownerless session with history is presented on a canvas
        // at the previous owner's 120x40 grid, so the claim carries that grid.
        #expect(takeover == .takeControl(
            clientID: clientID,
            kind: .ios,
            cols: 120,
            rows: 40
        ))
    }

    @Test("""
    @spec IOS-6.15: When a fullscreen iOS session reconnects, the application shall adopt the host-confirmed retained leadership or follower state without sending an automatic takeover.
    """, arguments: ["retained", "other", "ownerless"])
    func reconnectAdoptsHostLeadershipWithoutTakeover(owner: String) async throws {
        let first = FakeWS()
        let ws = FakeWS()
        let sequence = WebSocketSequence([first, ws])
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: first)
        client.suspend()
        client.resume()
        let newID = try await waitForHelloClientID(ws)
        ws.clearSent()
        let resumed = try ownershipSnapshot(
            ownerClientID: owner == "retained" ? newID : owner == "other" ? DisplayClientID("desktop") : nil,
            ownerKind: owner == "retained" ? .ios : owner == "other" ? .mac : nil,
            cols: 120, rows: 40, epoch: 3
        )
        client.handleTextFrame(WebControlEnvelope.ownership(resumed).encoded())
        #expect(client.isOwner == (owner == "retained"))
        primeViewport(client, columns: 90, rows: 28)
        try await expectNever("takeover merely from reconnecting or receiving a viewport") {
            envelopes(ws).contains { if case .takeControl = $0 { return true }; return false }
        }
    }

    @Test
    func interruptedConnectionResumesLeaderWithoutTakeControl() async throws {
        let first = DelayedReceiveWS()
        let second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() }, clock: clock)
        client.start()
        defer { client.stop(); first.fail(CancellationError()) }
        try await waitUntil("initial connection") { first.receiveCalls == 1 }
        let firstID = try #require(first.sent.compactMap { frame -> DisplayClientID? in
            guard case let .text(text) = frame,
                  let envelope = try? WebControlEnvelope.parse(Data(text.utf8)),
                  case let .hello(id, _, _, _, _, _, _) = envelope else { return nil }
            return id
        }.last)
        let initial = try ownershipSnapshot(ownerClientID: firstID, ownerKind: .ios, cols: 80, rows: 24, epoch: 1)
        client.handleTextFrame(WebControlEnvelope.ownership(initial).encoded())
        #expect(client.isOwner)
        first.fail(URLError(.networkConnectionLost))
        try await waitUntil("reconnect backoff") { clock.hasPendingSleep(for: 1) }
        clock.advance(by: 1)
        let newID = try await waitForHelloClientID(second)
        #expect(first.closed)
        #expect(newID != firstID)
        let restored = try ownershipSnapshot(ownerClientID: newID, ownerKind: .ios, cols: 80, rows: 24, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(restored).encoded())
        #expect(client.isOwner)
        #expect(!envelopes(second).contains { if case .takeControl = $0 { return true }; return false })
    }

    @Test("""
    @spec IPAD-8.5: When an iPad terminal opens as a follower, the application shall preserve the current owner through display updates and terminal-generated replies until user input or an explicit Take Control action requests ownership.
    """)
    func terminalRepliesDoNotClaimOwnership() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        _ = try await waitForHelloClientID(ws)
        try confirmFollower(client)
        primeViewport(client, columns: 90, rows: 28)
        client.wakeRenderer()
        client.sendSoftwareKeyboardText("")
        // The native write callback also carries automatic DSR/focus replies.
        client.session.sendInput(Data("\u{1b}[1;1R".utf8))
        try await expectNever("terminal-generated takeover or input while following") {
            !binaryFrames(ws).isEmpty || envelopes(ws).contains {
                if case .takeControl = $0 { return true }; return false
            }
        }
        client.sendSoftwareKeyboardText("a")
        try await waitUntil("user input requesting control") {
            envelopes(ws).contains { if case .takeControl = $0 { return true }; return false }
        }
        try await confirmOwner(client, ws: ws, cols: 80, rows: 24, epoch: 2)
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 90, rows: 28, widthPixels: 1080, heightPixels: 672,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        try await waitUntil("only the user's input is flushed") { binaryFrames(ws).contains(Data("a".utf8)) }
        #expect(!binaryFrames(ws).contains(Data("\u{1b}[1;1R".utf8)))
    }

    private func checkForExtraResizes(clock: VirtualClock, ws: FakeWS) async throws {
        // Advancing the clock removes due sleepers before their writes run.
        #expect(!clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow))
        clock.advance(by: SessionClient.ownerResizeQuietWindow * 3)
        try await expectNever("a second owner resize") {
            clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow) ||
                envelopes(ws).filter { if case .ownerResize = $0 { return true }; return false }.count > 1
        }
    }

    @Test("@spec IOS-4.39: While this iOS client owns the display and its viewport changes repeatedly within one quiet window (keyboard animation, rotation), the application shall coalesce those changes and send at most one trailing ownerResize carrying the latest grid, so the remote PTY is not resized once per layout tick.")
    func rapidOwnerViewportChangesCoalesceIntoOneTrailingOwnerResize() async throws {
        let ws = FakeWS()
        let clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop() }
        let clientID = try await confirmOwner(client, ws: ws, cols: 80, rows: 24, epoch: 42)
        ws.clearSent()

        // A software keyboard animating in shrinks the viewport over several
        // layout ticks; observed on device as 40 → 36 → 31 → 28 → 26 → 25 rows
        // within one second, each one a daemon PTY resize and TUI repaint.
        for rows in [40, 36, 31, 28, 26, 25] {
            primeViewport(client, columns: 47, rows: UInt16(rows))
        }
        try await waitUntil("scheduled trailing resize") { clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow) }
        clock.advance(by: SessionClient.ownerResizeQuietWindow)
        try await waitUntil("the trailing owner resize") {
            envelopes(ws).contains {
                if case .ownerResize = $0 { return true }
                return false
            }
        }
        // Give a further quiet window to prove nothing else trails it.
        try await checkForExtraResizes(clock: clock, ws: ws)

        let resizes = envelopes(ws).filter {
            if case .ownerResize = $0 { return true }
            return false
        }
        #expect(resizes == [.ownerResize(clientID: clientID, epoch: 42, cols: 47, rows: 25)])
    }

    private func ownerResizes(_ ws: FakeWS) -> [WebControlEnvelope] {
        envelopes(ws).filter { if case .ownerResize = $0 { true } else { false } }
    }

    private func passQuietWindow(
        _ clock: VirtualClock, _ window: TimeInterval = SessionClient.ownerResizeQuietWindow
    ) async throws {
        try await waitUntil("a held resize") { clock.hasPendingSleep(for: window) }
        clock.advance(by: window)
    }

    @Test("@spec IOS-4.82: While the terminal is hidden, as it is behind Chat, the application shall send no resize, even for a layout from before it was hidden. When the terminal is visible again and this device still controls it, the application shall send one resize with the latest grid, unless the host already got that size over the same connection.",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func aHiddenTerminalKeepsItsResizeForLater(isQueuedBehindInput: Bool) async throws {
        let ws = FakeWS(), clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await confirmOwner(client, ws: ws, epoch: 42)
        ws.clearSent()
        if isQueuedBehindInput {
            // The quiet window ends in time, but the resize waits behind a slow write.
            ws.pauseNextSend()
            client.sendSoftwareKeyboardText("a")
            try await waitUntil("a slow write") { ws.hasPausedSend }
        }
        primeViewport(client, columns: 47, rows: 40)
        if isQueuedBehindInput {
            try await passQuietWindow(clock)
            try await waitUntil("the end of the window") { !clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow) }
            client.sendSoftwareKeyboardText("b")
            client.setVisibility(.hidden)
            ws.releaseSend()
            try await waitUntil("the input that had left") { binaryFrames(ws) == [Data("a".utf8)] }
        } else {
            client.setVisibility(.hidden)
            primeViewport(client, columns: 47, rows: 25)
            try await passQuietWindow(clock)
        }
        try await expectNever("a resize while hidden") { !ownerResizes(ws).isEmpty }

        client.setVisibility(.visible)
        try await passQuietWindow(clock)
        let latest = WebControlEnvelope.ownerResize(clientID: clientID, epoch: 42, cols: 47, rows: isQueuedBehindInput ? 40 : 25)
        try await waitUntil("the resize") { !ownerResizes(ws).isEmpty }
        #expect(ownerResizes(ws) == [latest])

        // A keyboard that comes back with the terminal ends at the same size.
        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        primeViewport(client, columns: 47, rows: 30)
        primeViewport(client, columns: 47, rows: isQueuedBehindInput ? 40 : 25)
        try await passQuietWindow(clock, SessionClient.ownerResizeQuietWindowAfterShowing)
        try await checkForExtraResizes(clock: clock, ws: ws)
        #expect(ownerResizes(ws) == [latest])
        #expect(binaryFrames(ws) == (isQueuedBehindInput ? [Data("a".utf8)] : []))
    }

    @Test("@spec IOS-4.86: When the terminal shows after this device gained control of it while it was hidden, the application shall send the terminal's size before any input typed since. When the host already has the size, input shall leave at once and no resize shall follow.",
          .timeLimit(.minutes(1)))
    func controlGainedWhileHiddenSendsItsSizeBeforeInput() async throws {
        let ws = FakeWS(), clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 40)
        func report(_ owner: DisplayClientID?, epoch: UInt64) throws {
            let snapshot = try ownershipSnapshot(ownerClientID: owner, ownerKind: owner.map { _ in .ios }, epoch: epoch)
            client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        }
        try report(nil, epoch: 1)
        client.setVisibility(.hidden)
        try report(clientID, epoch: 2)
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 40, widthPixels: 564, heightPixels: 960, cellWidthPixels: 12, cellHeightPixels: 24))
        try await passQuietWindow(clock)
        try await expectNever("a resize while hidden") { !ownerResizes(ws).isEmpty }

        client.setVisibility(.visible)
        client.sendSoftwareKeyboardText("a")
        try await expectNever("input before the size") { !binaryFrames(ws).isEmpty }
        try await passQuietWindow(clock)
        try await waitUntil("the input") { binaryFrames(ws) == [Data("a".utf8)] }
        let size = WebControlEnvelope.ownerResize(clientID: clientID, epoch: 2, cols: 47, rows: 40)
        #expect(ownerResizes(ws) == [size])
        #expect(ws.sent.last == .binary(Data("a".utf8)))

        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        client.sendSoftwareKeyboardText("b")
        try await waitUntil("input at once") { binaryFrames(ws) == [Data("a".utf8), Data("b".utf8)] }
        try await checkForExtraResizes(clock: clock, ws: ws)
        #expect(ownerResizes(ws) == [size])
    }

    enum TypingWithoutControl: CaseIterable { case hiddenBeforeTheRequestLeaves, anotherDeviceTakesControl, controlArrivesWhileHidden, neverHidden }

    @Test("@spec IOS-4.85: When a mobile terminal is hidden, as it is behind Chat, the application shall drop every typed or pasted byte that it has not yet sent to the host, so that it cannot answer a later prompt, and shall keep a request for control that has not been sent until the terminal shows, unless control changes hands or the connection is replaced first.",
          .timeLimit(.minutes(1)), arguments: TypingWithoutControl.allCases)
    func aHiddenTerminalDropsUnsentTyping(_ typing: TypingWithoutControl) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        try confirmFollower(client, cols: 94, rows: 44)
        func requests() -> Int { envelopes(ws).filter { if case .takeControl = $0 { true } else { false } }.count }
        func grantControl(epoch: UInt64) throws {
            let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 94, rows: 44, epoch: epoch)
            client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        }

        client.sendSoftwareKeyboardText("y")
        switch typing {
        case .neverHidden:
            try await waitUntil("the request") { requests() == 1 }
            client.submitReturn()
            try grantControl(epoch: 2)
        case .controlArrivesWhileHidden:
            try await waitUntil("the request") { requests() == 1 }
            client.setVisibility(.hidden)
            try grantControl(epoch: 2)
            // The keyboard can commit its last word as it leaves.
            client.sendSoftwareKeyboardText("late")
            client.setVisibility(.visible)
        case .hiddenBeforeTheRequestLeaves, .anotherDeviceTakesControl:
            client.setVisibility(.hidden)
            client.sendSoftwareKeyboardText("late")
            try await expectNever("a request while hidden") { requests() > 0 }
            if typing == .anotherDeviceTakesControl { try confirmFollower(client, epoch: 5) }
            client.setVisibility(.visible)
            if typing == .anotherDeviceTakesControl {
                try await expectNever("a request against the other device") { requests() > 0 }
                client.takeControl()
            }
            try await waitUntil("the request") { requests() == 1 }
            try grantControl(epoch: 6)
        }
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080, cellWidthPixels: 12, cellHeightPixels: 24))
        try await waitUntil("the size") { !ownerResizes(ws).isEmpty }
        let expected = typing == .neverHidden ? [Data("y".utf8), Data([0x0D])] : []
        try await waitUntil("the input") { binaryFrames(ws).count >= expected.count }
        try await expectNever("more input") { binaryFrames(ws).count > expected.count }
        #expect(binaryFrames(ws) == expected)
        #expect(requests() == 1)

        // Typing works again at once.
        client.sendSoftwareKeyboardText("n")
        try await waitUntil("new typing") { binaryFrames(ws) == expected + [Data("n".utf8)] }
    }

    @Test("Typing behind a resize that is being sent is dropped when the terminal is hidden", .timeLimit(.minutes(1)))
    func aHiddenTerminalDropsTypingBehindASlowResize() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        let nobody = try ownershipSnapshot(ownerClientID: nil, ownerKind: nil, epoch: 1)
        client.handleTextFrame(WebControlEnvelope.ownership(nobody).encoded())
        client.sendSoftwareKeyboardText("y")
        client.submitReturn()
        try await waitUntil("the request") { envelopes(ws).contains { if case .takeControl = $0 { true } else { false } } }
        ws.pauseNextSend()
        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080, cellWidthPixels: 12, cellHeightPixels: 24))
        try await waitUntil("a slow resize") { ws.hasPausedSend }
        client.setVisibility(.hidden)
        ws.releaseSend()
        try await waitUntil("the resize") { !ownerResizes(ws).isEmpty }
        try await expectNever("the typing behind it") { !binaryFrames(ws).isEmpty }
    }

    @Test("A key committed after the terminal is hidden does not join a write that is still being sent", .timeLimit(.minutes(1)), arguments: [false, true])
    func aHiddenTerminalAddsNothingToAWriteInProgress(showsBeforeTheWriteEnds: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        ws.pauseNextSend()
        client.sendSoftwareKeyboardText("y")
        try await waitUntil("a slow key") { ws.hasPausedSend }
        client.setVisibility(.hidden)
        client.sendSoftwareKeyboardText("late")
        if showsBeforeTheWriteEnds { client.setVisibility(.visible) }
        ws.releaseSend()
        try await waitUntil("the slow key") { binaryFrames(ws).first == Data("y".utf8) }
        try await expectNever("the late key") { binaryFrames(ws).count > 1 }
        client.setVisibility(.visible)
        client.sendSoftwareKeyboardText("n")
        try await waitUntil("new typing") { binaryFrames(ws) == [Data("y".utf8), Data("n".utf8)] }
    }

    @Test("A file paste that the host does not have yet stops when the terminal is hidden, and says so", .timeLimit(.minutes(1)))
    func aHiddenTerminalCancelsAnUnfinishedUpload() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        ws.pauseNextSend()
        let files = try stagedFiles(["a.pdf": Data("one".utf8), "b.txt": Data("two".utf8)])
        client.sendFilePaste(files)
        try await waitUntil("a slow upload") { ws.hasPausedSend }
        client.sendSoftwareKeyboardText("y")
        client.setVisibility(.hidden)
        ws.releaseSend()
        func isCancelled() -> Bool { envelopes(ws).contains { if case .imagePaste(.cancel) = $0 { true } else { false } } }
        try await waitUntil("the host to hear") { isCancelled() }
        #expect(client.imagePasteProgress == nil)
        #expect(client.imagePasteError == "File paste was cancelled because you left the terminal. Queued input was discarded.")
        #expect(!FileManager.default.fileExists(atPath: files[1].path))

        // A drop can finish loading after the terminal is hidden.
        let late = try stagedFiles(["late.txt": Data("late".utf8)])
        #expect(!client.sendFilePaste(late))
        #expect(client.imagePasteError == "Nothing was pasted because you left the terminal.")
        #expect(!FileManager.default.fileExists(atPath: late[0].path))
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.sendImagePaste(Data([1, 2, 3]))
        #expect(client.imagePasteProgress == nil)

        client.setVisibility(.visible)
        try await expectNever("the old paste") { imageCommitID(ws) != nil || uploadBegins(ws).count > 1 || !binaryFrames(ws).isEmpty }
        client.sendFilePaste(try stagedFiles(["c.txt": Data("three".utf8)]))
        try await waitUntil("a new paste") { imageCommitID(ws) == uploadBegins(ws).last?.id && uploadBegins(ws).count == 2 }
    }

    @Test("A paste that the host already has can finish while the terminal is hidden, without the files and typing behind it",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func aHiddenTerminalKeepsASentUpload(isTypingAlreadyLeaving: Bool) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        let contents = ["a.pdf": Data("one".utf8), "b.txt": Data("two".utf8)]
        client.sendFilePaste(try stagedFiles(isTypingAlreadyLeaving ? ["a.pdf": Data("one".utf8)] : contents))
        client.sendSoftwareKeyboardText("y")
        client.submitReturn()
        try await waitUntil("the upload") { imageCommitID(ws) != nil }
        let result = WebControlEnvelope.imagePaste(.result(id: try #require(imageCommitID(ws)), error: nil)).encoded()
        if isTypingAlreadyLeaving {
            ws.pauseNextSend()
            client.handleTextFrame(result)
            try await waitUntil("the first key") { ws.hasPausedSend }
            client.setVisibility(.hidden)
            ws.releaseSend()
        } else {
            client.setVisibility(.hidden)
            client.handleTextFrame(result)
        }
        try await waitUntil("the end of the paste") { client.imagePasteProgress == nil }
        client.setVisibility(.visible)
        try await expectNever("more of the paste") { uploadBegins(ws).count > 1 || binaryFrames(ws).count > (isTypingAlreadyLeaving ? 1 : 0) }
        #expect(client.imagePasteError == (isTypingAlreadyLeaving ? nil : "1 file was not pasted because you left the terminal."))
        #expect(!envelopes(ws).contains { if case .imagePaste(.cancel) = $0 { true } else { false } })
        client.sendSoftwareKeyboardText("n")
        try await waitUntil("new typing") { binaryFrames(ws).last == Data("n".utf8) }
    }

    enum RefusedPaste: CaseIterable { case image, oneFile, twoFiles }

    @Test("When the host refuses a sent paste after the terminal is hidden, the notice says that the person left and counts every file",
          .timeLimit(.minutes(1)), arguments: RefusedPaste.allCases)
    func aHiddenTerminalCountsARefusedPaste(_ paste: RefusedPaste) async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop(); ws.releaseSend() }
        try await confirmOwner(client, ws: ws)
        client.handleTextFrame(WebControlEnvelope.imagePaste(.available).encoded())
        client.handleTextFrame(WebControlEnvelope.imagePaste(.fileAvailable).encoded())
        func refuse() throws {
            let id = try #require(uploadBegins(ws).last?.id)
            client.handleTextFrame(WebControlEnvelope.imagePaste(.result(id: id, error: "The host refused.")).encoded())
        }
        let contents = ["a.pdf": Data("one".utf8), "b.txt": Data("two".utf8)]
        switch paste {
        case .image: client.sendImagePaste(Data([1, 2, 3]))
        case .oneFile: client.sendFilePaste(try stagedFiles(["a.pdf": Data("one".utf8)]))
        case .twoFiles: client.sendFilePaste(try stagedFiles(contents))
        }
        client.sendSoftwareKeyboardText("y")
        try await waitUntil("the upload") { imageCommitID(ws) != nil }
        client.setVisibility(.hidden)
        try refuse()
        #expect(client.imagePasteProgress == nil)
        let notice = switch paste {
        case .image: "The image was not pasted because you left the terminal."
        case .oneFile: "1 file was not pasted because you left the terminal."
        case .twoFiles: "2 files were not pasted because you left the terminal."
        }
        #expect(client.imagePasteError == notice)

        // A later paste that fails while the terminal shows gives the host's reason.
        client.setVisibility(.visible)
        client.sendFilePaste(try stagedFiles(["c.txt": Data("three".utf8)]))
        try await waitUntil("a new paste") { imageCommits(ws).count == 2 }
        try refuse()
        #expect(client.imagePasteError == "The host refused.")
    }

    @Test("@spec IOS-4.84: When the terminal shows again after the host got a size from this device, and its layout changes within about a second, the application shall send the new size only once the layout has stayed unchanged for half a second, so that the keyboard that comes back with the terminal does not resize it on the way.",
          .timeLimit(.minutes(1)))
    func aTerminalThatShowsAgainSettlesBeforeItResizes() async throws {
        let ws = FakeWS(), clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop() }
        let clientID = try await confirmOwner(client, ws: ws, epoch: 42)
        func size(_ rows: UInt16) -> WebControlEnvelope { .ownerResize(clientID: clientID, epoch: 42, cols: 47, rows: rows) }
        primeViewport(client, columns: 47, rows: 40)
        try await passQuietWindow(clock)
        try await waitUntil("the first size") { ownerResizes(ws) == [size(40)] }

        // The keyboard pauses on its way back to the same place.
        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        for rows: UInt16 in [41, 46, 40] {
            primeViewport(client, columns: 47, rows: rows)
            try await expectNever("a resize on the way", for: .milliseconds(50)) { ownerResizes(ws).count > 1 }
            clock.advance(by: SessionClient.ownerResizeQuietWindow * 2)
            try await expectNever("a resize on the way", for: .milliseconds(50)) { ownerResizes(ws).count > 1 }
        }
        clock.advance(by: SessionClient.ownerResizeQuietWindowAfterShowing)
        try await expectNever("a resize to the size it had") { ownerResizes(ws).count > 1 }

        // Later changes wait only the usual time.
        primeViewport(client, columns: 47, rows: 30)
        try await passQuietWindow(clock)
        try await waitUntil("a later size") { ownerResizes(ws) == [size(40), size(30)] }

        // A size that did change goes out once it settles.
        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        primeViewport(client, columns: 47, rows: 25)
        try await passQuietWindow(clock, SessionClient.ownerResizeQuietWindowAfterShowing)
        try await waitUntil("the new size") { ownerResizes(ws) == [size(40), size(30), size(25)] }

        // A change long after the terminal showed waits only the usual time.
        client.setVisibility(.hidden)
        client.setVisibility(.visible)
        clock.advance(by: 1.1)
        primeViewport(client, columns: 90, rows: 20)
        try await passQuietWindow(clock)
        try await waitUntil("the rotation") { ownerResizes(ws).count == 4 }
    }

    @Test("A reconnect sends the terminal's size again, even if the host restarted and repeats an epoch", .timeLimit(.minutes(1)))
    func aReconnectSendsAKnownSizeAgain() async throws {
        let receiver = DelayedReceiveWS()
        let first = FakeWS(receiver: receiver), second = FakeWS()
        let sequence = WebSocketSequence([first, second])
        let client = SessionClient(sessionName: "s", webSocketFactory: { try sequence.next() }, backoffSchedule: [0])
        client.start()
        defer { client.stop() }
        primeViewport(client, columns: 47, rows: 40)
        for ws in [first, second] {
            let clientID = try await confirmOwner(client, ws: ws, epoch: 1)
            try await waitUntil("the size") { !ownerResizes(ws).isEmpty }
            #expect(ownerResizes(ws) == [.ownerResize(clientID: clientID, epoch: 1, cols: 47, rows: 40)])
            if ws === first {
                try await waitUntil("the first connection to listen") { receiver.receiveCalls == 1 }
                receiver.fail(URLError(.networkConnectionLost))
                try await waitUntil("a lost connection") { !client.isOwner }
            }
        }
    }

    @Test("A host without terminal control also gets no resize while the terminal is hidden", .timeLimit(.minutes(1)))
    func aHiddenLegacyTerminalKeepsItsResizeForLater() async throws {
        let ws = LegacyWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await waitUntil("a connection") { client.isOwner }
        primeViewport(client, columns: 132, rows: 44)
        client.sendSoftwareKeyboardText("x")
        try await waitUntil("the first size") { ws.resizes.count == 1 }

        client.setVisibility(.hidden)
        primeViewport(client, columns: 120, rows: 40)
        primeViewport(client, columns: 120, rows: 25)
        try await expectNever("a resize while hidden") { ws.resizes.count > 1 }
        client.setVisibility(.visible)
        try await waitUntil("the latest size") { ws.resizes.count > 1 }
        try await expectNever("another resize") { ws.resizes.count > 2 }
        #expect(ws.resizes.last.map { [$0.cols, $0.rows] } == [120, 25])
    }

    @Test("A resize held while the terminal is hidden is dropped when another device takes control", .timeLimit(.minutes(1)))
    func aHeldResizeEndsWithControl() async throws {
        let ws = FakeWS(), clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop() }
        _ = try await confirmOwner(client, ws: ws, epoch: 42)
        primeViewport(client, columns: 47, rows: 40)
        client.setVisibility(.hidden)
        try await passQuietWindow(clock)
        try await expectNever("a resize while hidden") { !ownerResizes(ws).isEmpty }
        try confirmFollower(client, epoch: 43)
        client.setVisibility(.visible)
        try await expectNever("a resize without control") {
            clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow) || !ownerResizes(ws).isEmpty
        }
    }

    @Test("@spec IOS-4.41: When owner promotion's confirmed physical viewport is followed within the quiet window by further viewport changes (the software keyboard sliding in), the application shall send one ownerResize carrying the latest grid and then the queued input, preserving the IOS-4.24 ordering without an intermediate resize.")
    func promotionViewportAndKeyboardBurstCollapseIntoOneResizeAheadOfQueuedInput() async throws {
        let ws = FakeWS()
        let clock = VirtualClock()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, clock: clock)
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        try confirmFollower(client, cols: 94, rows: 44)
        client.sendSoftwareKeyboardText("a")
        try await waitUntil("the follower's takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        ws.clearSent()

        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 94, rows: 44, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        #expect(client.isOwner)
        // Physical viewport confirmed before the keyboard appears, then the
        // keyboard animation shrinks it over several ticks (observed on device).
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        for rows in [36, 31, 28, 26, 25] {
            primeViewport(client, columns: 47, rows: UInt16(rows))
        }
        try await waitUntil("scheduled trailing resize") { clock.hasPendingSleep(for: SessionClient.ownerResizeQuietWindow) }
        clock.advance(by: SessionClient.ownerResizeQuietWindow)
        try await waitUntil("the queued input") { !binaryFrames(ws).isEmpty }
        try await checkForExtraResizes(clock: clock, ws: ws)

        let resizes = envelopes(ws).filter {
            if case .ownerResize = $0 { return true }
            return false
        }
        #expect(resizes == [.ownerResize(clientID: clientID, epoch: 2, cols: 47, rows: 25)])
        let resizeIndex = ws.sent.firstIndex { frame in
            if case let .text(text) = frame,
               case .ownerResize = try? WebControlEnvelope.parse(Data(text.utf8)) { return true }
            return false
        }
        let inputIndex = ws.sent.firstIndex { frame in
            if case .binary = frame { return true }
            return false
        }
        #expect(resizeIndex != nil && inputIndex != nil && resizeIndex! < inputIndex!)
        #expect(binaryFrames(ws).contains(Data("a".utf8)))
    }

    @Test("@spec IOS-4.42: While the terminal is visible and the owner-transition resize is parked behind the quiet window, the application shall queue input typed by the new owner behind it, so the trailing ownerResize still precedes every byte and bytes queued before promotion stay ahead of bytes typed after it.")
    func inputTypedDuringParkedOwnerTransitionResizeStaysBehindItAndEarlierQueuedInput() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        primeViewport(client, columns: 47, rows: 45)
        try confirmFollower(client, cols: 94, rows: 44)
        client.sendSoftwareKeyboardText("a")
        try await waitUntil("the follower's takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        ws.clearSent()

        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 94, rows: 44, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 47, rows: 45, widthPixels: 564, heightPixels: 1080,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        // The user keeps typing while the transition resize is parked.
        client.sendSoftwareKeyboardText("b")
        try await waitUntil("both input frames") { binaryFrames(ws).count == 2 }

        let relevant = ws.sent.filter { frame in
            if case .binary = frame { return true }
            if case .text(let text) = frame,
               case .ownerResize = try? WebControlEnvelope.parse(Data(text.utf8)) { return true }
            return false
        }
        #expect(relevant == [
            .text(WebControlEnvelope.ownerResize(clientID: clientID, epoch: 2, cols: 47, rows: 45).encoded()),
            .binary(Data("a".utf8)), .binary(Data("b".utf8)),
        ])
    }

    @Test
    func ownerResizeSendsOwnerResizeWithCurrentEpoch() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        let clientID = try await confirmOwner(client, ws: ws, cols: 80, rows: 24, epoch: 42)

        primeViewport(client, columns: 100, rows: 30)
        try await waitUntil("the owner resize frame") {
            envelopes(ws).contains {
                if case .ownerResize = $0 { return true }
                return false
            }
        }

        let ownerResize = envelopes(ws).first { envelope in
            if case .ownerResize = envelope { return true }
            return false
        }
        #expect(ownerResize == .ownerResize(clientID: clientID, epoch: 42, cols: 100, rows: 30))
    }

    @Test
    func legacyTransportSendsInputAndWindowChangeWithoutOwnershipSnapshot() async throws {
        let ws = LegacyWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await waitUntil("the legacy WebSocket to become ready") {
            client.isOwner
        }

        client.sendSoftwareKeyboardText("abc")
        primeViewport(client, columns: 132, rows: 44)
        try await waitUntil("legacy input and resize to reach the WebSocket") {
            binaryFrames(ws).contains(Data("abc".utf8))
                && ws.resizes.contains { $0.cols == 132 && $0.rows == 44 }
        }

        #expect(client.isOwner)
        #expect(binaryFrames(ws).contains(Data("abc".utf8)))
        #expect(ws.resizes.contains { $0.cols == 132 && $0.rows == 44 })
    }

    @Test("""
    @spec IOS-6.12: While connected to a legacy (non-owner-aware) server, the application shall not resize the remote PTY until the user first engages with the session (keystroke, paste, or control key); a mere connection or layout tick shall leave the shared PTY size untouched so an already-attached client's column width is not stolen. On first engagement it shall send the current iOS viewport as the legacy window size.
    """)
    func legacyTransportDefersResizeUntilUserEngages() async throws {
        let ws = LegacyWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await waitUntil("the legacy WebSocket to become ready") {
            client.isOwner
        }

        // Layout tick on connect, before the user has engaged — must not resize.
        primeViewport(client, columns: 132, rows: 44)
        try await expectNever("a legacy resize before user engagement") {
            !ws.resizes.isEmpty
        }
        #expect(ws.resizes.isEmpty)

        // First engagement applies the current viewport and unlocks later ticks.
        client.sendSoftwareKeyboardText("x")
        try await waitUntil("the first engaged legacy resize") {
            ws.resizes.contains { $0.cols == 132 && $0.rows == 44 }
        }
        #expect(ws.resizes.contains { $0.cols == 132 && $0.rows == 44 })

        primeViewport(client, columns: 120, rows: 40)
        try await waitUntil("the subsequent legacy resize") {
            ws.resizes.contains { $0.cols == 120 && $0.rows == 40 }
        }
        #expect(ws.resizes.contains { $0.cols == 120 && $0.rows == 40 })
    }

    @Test("""
    @spec IOS-4.23: When an ownership snapshot arrives whose epoch is older than the most recently applied snapshot, the application shall ignore it, so a reordered broadcast cannot revert the owner or grid the client already advanced past. Owner resizes keep the same epoch; an equal-epoch snapshot is applied only when its revision is not lower than the last applied (see IOS-4.27).
    """)
    func ignoresLowerEpochOwnershipSnapshot() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws, cols: 80, rows: 24, epoch: 7)
        #expect(client.isOwner)

        // A reordered, older-epoch snapshot names a different owner.
        let stale = try ownershipSnapshot(
            ownerClientID: DisplayClientID("other-client"),
            ownerKind: .web,
            cols: 80, rows: 24,
            epoch: 5
        )
        client.handleTextFrame(WebControlEnvelope.ownership(stale).encoded())

        // The stale frame was dropped — this client is still owner.
        #expect(client.isOwner)
    }

    @Test("""
    @spec IOS-4.27: When an ownership snapshot arrives with the same epoch as the last applied snapshot but a lower revision, the application shall ignore it, so a reordered same-epoch owner resize cannot roll the grid back to a stale size. A same-epoch snapshot with an equal or higher revision is still applied.
    """)
    func ignoresSameEpochLowerRevisionSnapshot() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        try await confirmOwner(client, ws: ws, cols: 80, rows: 24, epoch: 3)

        let other = DisplayClientID("other-client")
        // Follower of another owner; establish a newer same-epoch grid at revision 5.
        let newer = try ownershipSnapshot(
            ownerClientID: other, ownerKind: .web,
            cols: 120, rows: 30, epoch: 4, revision: 5
        )
        client.handleTextFrame(WebControlEnvelope.ownership(newer).encoded())
        #expect(client.ownershipSnapshot?.grid == (try DisplayGrid(cols: 120, rows: 30)))

        // A reordered SAME-epoch snapshot with a LOWER revision (stale 80x24 grid).
        let stale = try ownershipSnapshot(
            ownerClientID: other, ownerKind: .web,
            cols: 80, rows: 24, epoch: 4, revision: 4
        )
        client.handleTextFrame(WebControlEnvelope.ownership(stale).encoded())
        #expect(client.ownershipSnapshot?.grid == (try DisplayGrid(cols: 120, rows: 30)),
                "a lower-revision same-epoch snapshot must not roll the grid back")

        // A same-epoch snapshot with a HIGHER revision is still applied.
        let fresh = try ownershipSnapshot(
            ownerClientID: other, ownerKind: .web,
            cols: 160, rows: 40, epoch: 4, revision: 6
        )
        client.handleTextFrame(WebControlEnvelope.ownership(fresh).encoded())
        #expect(client.ownershipSnapshot?.grid == (try DisplayGrid(cols: 160, rows: 40)),
                "a higher-revision same-epoch snapshot must apply")
    }

    @Test("""
    @spec IOS-4.24: When an ownership snapshot promotes this client from non-owner to display owner while the terminal is visible, the application shall send an `ownerResize` carrying its current iOS viewport before queued input, waiting for the physical viewport after releasing a follower canvas.
    """)
    func becomingOwnerPushesCurrentViewport() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)

        // Establish an iOS viewport while a follower of another owner.
        primeViewport(client, columns: 110, rows: 33)
        let follower = try ownershipSnapshot(
            ownerClientID: DisplayClientID("other-client"),
            ownerKind: .web,
            cols: 80, rows: 24,
            epoch: 1
        )
        client.handleTextFrame(WebControlEnvelope.ownership(follower).encoded())
        #expect(client.isFollower)

        // Now this client becomes owner at a newer epoch.
        let owned = try ownershipSnapshot(
            ownerClientID: clientID,
            ownerKind: .ios,
            cols: 80, rows: 24,
            epoch: 2
        )
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        #expect(client.snapshotCanvasGrid == nil)
        #expect(!envelopes(ws).contains { if case .ownerResize = $0 { return true }; return false })
        client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(
            columns: 110, rows: 33, widthPixels: 1320, heightPixels: 792,
            cellWidthPixels: 12, cellHeightPixels: 24
        ))
        try await waitUntil("the resize sent on owner promotion") {
            envelopes(ws).contains {
                if case .ownerResize = $0 { return true }
                return false
            }
        }

        #expect(client.isOwner)
        let ownerResize = envelopes(ws).first { envelope in
            if case .ownerResize = envelope { return true }
            return false
        }
        #expect(ownerResize == .ownerResize(clientID: clientID, epoch: 2, cols: 110, rows: 33))
    }

    @Test("Follower takeover holds input through repeated ownership frames until the physical viewport is ready", arguments: [false, true], [false, true])
    func pagedTakeoverWaitsForPhysicalViewport(loseOwnership: Bool, paged: Bool) async throws {
        let ws = DelayedReceiveWS(paged: paged)
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: PagingRenderer())
        primeViewport(client, columns: 80, rows: 40)
        client.start()
        defer { client.stop(); ws.fail(CancellationError()) }
        try await waitUntil("paged connection hello") { ws.receiveCalls == 1 }
        let hello = try #require(ws.sent.compactMap { frame -> WebControlEnvelope? in
            guard case .text(let text) = frame else { return nil }
            return try? WebControlEnvelope.parse(Data(text.utf8))
        }.first)
        guard case .hello(let clientID, _, _, _, _, _, _) = hello else {
            Issue.record("expected hello"); return
        }
        let checkpoint = PagedTerminalCheckpoint(incarnation: 1, id: 1, cols: 120, rows: 50,
            ready: Data([1]), hasPrimaryHistory: false, hasAlternateHistory: false)
        if paged {
            ws.deliver(.text(try PagedTerminalEnvelope(event: .checkpoint(checkpoint)).encoded()))
            try await waitUntil("checkpoint installed") { ws.receiveCalls == 2 }
        }
        let follower = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .web,
            cols: 120, rows: 50, epoch: 1)
        client.handleTextFrame(WebControlEnvelope.ownership(follower).encoded())
        client.sendSoftwareKeyboardText("first")
        let owned = try ownershipSnapshot(ownerClientID: clientID, ownerKind: .ios, cols: 80, rows: 40, epoch: 2)
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        client.handleTextFrame(WebControlEnvelope.ownership(owned).encoded())
        // A native resize queued while the follower canvas was still mounted
        // can arrive after ownership flips but before UIKit releases it.
        primeViewport(client, columns: 120, rows: 50)
        client.sendSoftwareKeyboardText("second")
        try await expectNever("input or stale resize before the physical viewport") {
            ws.sent.contains { frame in
                if case .binary = frame { return true }
                if case .text(let text) = frame,
                   case .ownerResize = try? WebControlEnvelope.parse(Data(text.utf8)) { return true }
                return false
            }
        }
        if loseOwnership {
            let lost = try ownershipSnapshot(ownerClientID: DisplayClientID("desktop"), ownerKind: .web,
                cols: 120, rows: 50, epoch: 3)
            client.handleTextFrame(WebControlEnvelope.ownership(lost).encoded())
            client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 140, rows: 25,
                widthPixels: 1680, heightPixels: 600, cellWidthPixels: 12, cellHeightPixels: 24))
            try await expectNever("queued input after control was lost") {
                ws.sent.contains { if case .binary = $0 { return true }; return false }
            }
        } else {
            // Rotation changed the physical pane while the native follower grid stayed fixed.
            client.physicalViewportDidBecomeReady(InMemoryTerminalViewport(columns: 140, rows: 25,
                widthPixels: 1680, heightPixels: 600, cellWidthPixels: 12, cellHeightPixels: 24))
            try await waitUntil("queued input after physical owner resize") {
                ws.sent.contains(.binary(Data("second".utf8)))
            }
            let relevant = ws.sent.filter { frame in
                if case .binary = frame { return true }
                if case .text(let text) = frame,
                   case .ownerResize = try? WebControlEnvelope.parse(Data(text.utf8)) { return true }
                return false
            }
            #expect(relevant == [
                .text(WebControlEnvelope.ownerResize(clientID: clientID, epoch: 2, cols: 140, rows: 25).encoded()),
                .binary(Data("first".utf8)), .binary(Data("second".utf8))
            ])
        }
    }

    @Test
    func ownershipRequiresMatchingIOSKind() async throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        let snapshot = try ownershipSnapshot(
            ownerClientID: clientID,
            ownerKind: .web,
            cols: 80,
            rows: 24,
            epoch: 9
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())

        client.sendSoftwareKeyboardText("blocked")
        primeViewport(client, columns: 100, rows: 30)
        try await waitUntil("the mismatched-kind follower's takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }
        try await expectNever("mismatched-kind follower input or owner resize") {
            !binaryFrames(ws).isEmpty || envelopes(ws).contains {
                if case .ownerResize = $0 { return true }
                return false
            }
        }

        #expect(!client.isOwner)
        #expect(client.isFollower)
        #expect(binaryFrames(ws).isEmpty)
        let ownerResizeCount = envelopes(ws).filter {
            if case .ownerResize = $0 { return true }
            return false
        }.count
        #expect(ownerResizeCount == 0)
    }

    @Test
    func ownershipTextFramesUpdateOwnershipAndAuthoritativeGrid() throws {
        let ws = FakeWS()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws })

        client.handleTextFrame(WebControlEnvelope.grid(cols: 120, rows: 40).encoded())
        #expect(client.authoritativeGrid == SessionClient.GridSize(cols: 120, rows: 40))

        let ownerID = DisplayClientID("ios-owner")
        let snapshot = try ownershipSnapshot(
            ownerClientID: ownerID,
            ownerKind: .ios,
            cols: 90,
            rows: 28,
            epoch: 7
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())

        #expect(client.ownershipSnapshot == snapshot)
        #expect(client.isFollower)
        #expect(client.authoritativeGrid == SessionClient.GridSize(cols: 90, rows: 28))
    }

    @Test
    func previewRoleNeverOwnsOrShowsTakeover() async throws {
        let ws = FakeWS()
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { ws },
            role: .preview
        )
        client.start()
        defer { client.stop() }
        let clientID = try await waitForHelloClientID(ws)
        let snapshot = try ownershipSnapshot(
            ownerClientID: clientID,
            ownerKind: .ios,
            cols: 80,
            rows: 24,
            epoch: 1
        )
        client.handleTextFrame(WebControlEnvelope.ownership(snapshot).encoded())
        client.takeControl()
        try await expectNever("a preview takeover request") {
            envelopes(ws).contains {
                if case .takeControl = $0 { return true }
                return false
            }
        }

        #expect(!client.isOwner)
        #expect(!client.canTakeControl)
        let takeoverCount = envelopes(ws).filter {
            if case .takeControl = $0 { return true }
            return false
        }.count
        #expect(takeoverCount == 0)
    }

    @Test("@spec IOS-7.12: While a paged mobile terminal's parser backlog gate holds live binary output, the application shall continue dispatching history page and control frames from the receive loop without waiting for the parser backlog to clear.")
    func pagedControlAndPageDispatchDoNotWaitForParserBacklog() async throws {
        let ws = DelayedReceiveWS(paged: true)
        let renderer = PagingRenderer()
        let client = SessionClient(sessionName: "s", webSocketFactory: { ws }, pagedRenderer: renderer)
        client.start()
        defer {
            client.outputBacklog.setBacklogged(false)
            client.stop()
            ws.fail(CancellationError())
        }
        try await waitUntil("initial paged receive") { ws.receiveCalls == 1 }
        let checkpoint = PagedTerminalCheckpoint(
            incarnation: 1,
            id: 1,
            cols: 80,
            rows: 24,
            ready: Data([1]),
            hasPrimaryHistory: true,
            hasAlternateHistory: false
        )
        ws.deliver(.paged(.checkpoint(checkpoint)))
        try await waitUntil("checkpoint installed") { renderer.installed == [1] && ws.receiveCalls == 2 }

        renderer.nearTop = true
        await client.historyViewportDidChange()
        let historyRequest = try #require(ws.sent.compactMap { frame -> PagedTerminalHistoryRequest? in
            guard case .text(let text) = frame,
                  let envelope = try? PagedTerminalEnvelope.parse(text),
                  case .history(let request) = envelope.request else { return nil }
            return request
        }.first)

        client.outputBacklog.setBacklogged(true)
        let before = client.session.pendingOutputByteCount
        ws.deliver(.binary(Data("held-live-output".utf8)))
        try await waitUntil("receive loop decoupled from paged parser backlog") { ws.receiveCalls == 3 }
        #expect(client.session.pendingOutputByteCount == before)

        let page = PagedTerminalPage(
            incarnation: historyRequest.incarnation,
            checkpointID: historyRequest.checkpointID,
            requestID: historyRequest.requestID,
            ordinal: historyRequest.ordinal,
            screen: historyRequest.screen,
            data: Data([1]),
            complete: true
        )
        ws.deliver(.paged(.page(page)))
        try await waitUntil("page applied during parser backlog") { renderer.pages == 1 && ws.receiveCalls == 4 }

        ws.deliver(.text(WebControlEnvelope.streamSync(incarnation: 1, mutationEpoch: 2, seq: 99).encoded()))
        try await waitUntil("control frame dispatched during parser backlog") {
            client.lastResumeCursorForTesting?.mutationEpoch == 2 && ws.receiveCalls == 5
        }

        client.outputBacklog.setBacklogged(false)
        try await waitUntil("queued paged output delivered") {
            client.session.pendingOutputByteCount > before
        }
    }

    @Test("@spec IOS-7.17: When a paged mobile terminal receives streamSync or resumeAck while earlier binary output is still queued behind the parser backlog, applying those pre-sync bytes shall not inflate streamSeq past the synchronized cursor, and forceReconnectNow shall reset any active binary output pump.")
    func pagedStreamSyncDoesNotInflateSeqAndForceReconnectResetsPump() async throws {
        final class SocketBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _sockets: [DelayedReceiveWS] = []
            private var _options: [SessionClient.AttachOptions] = []
            func append(_ ws: DelayedReceiveWS, options: SessionClient.AttachOptions) {
                lock.withLock {
                    _sockets.append(ws)
                    _options.append(options)
                }
            }
            var all: [DelayedReceiveWS] { lock.withLock { _sockets } }
            var options: [SessionClient.AttachOptions] { lock.withLock { _options } }
        }
        let socketBox = SocketBox()
        let renderer = PagingRenderer()
        let client = SessionClient(
            sessionName: "s",
            webSocketFactory: { DelayedReceiveWS(paged: true) },
            pagedRenderer: renderer,
            webSocketFactoryWithAttachOptions: { options in
                let ws = DelayedReceiveWS(paged: true)
                socketBox.append(ws, options: options)
                return ws
            }
        )
        client.seedInitialViewport(cols: 80, rows: 24)
        client.start()
        defer {
            client.outputBacklog.setBacklogged(false)
            client.stop()
            for ws in socketBox.all { ws.fail(CancellationError()) }
        }
        try await waitUntil("first socket opened") {
            let sockets = socketBox.all
            return sockets.count == 1 && sockets[0].receiveCalls == 1
        }
        let ws1 = socketBox.all[0]
        let cp1 = PagedTerminalCheckpoint(
            incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: false, hasAlternateHistory: false
        )
        ws1.deliver(.paged(.checkpoint(cp1)))
        try await waitUntil("first checkpoint installed") { renderer.installed == [1] && ws1.receiveCalls == 2 }

        // 1. Hold binary output behind parser backlog, then deliver streamSync(seq: 99).
        client.outputBacklog.setBacklogged(true)
        let before = client.session.pendingOutputByteCount
        ws1.deliver(.binary(Data("held-before-sync".utf8)))
        try await waitUntil("binary output queued behind backlog") { ws1.receiveCalls == 3 }

        ws1.deliver(.text(WebControlEnvelope.streamSync(incarnation: 1, mutationEpoch: 2, seq: 99).encoded()))
        try await waitUntil("streamSync applied") {
            client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 1, mutationEpoch: 2, lastSeq: 99)
                && ws1.receiveCalls == 4
        }

        // Release backlog: the pre-sync chunk must be delivered to the terminal WITHOUT adding to streamSeq.
        client.outputBacklog.setBacklogged(false)
        try await waitUntil("pre-sync output delivered") { client.session.pendingOutputByteCount > before }
        #expect(client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 1, mutationEpoch: 2, lastSeq: 99))

        // Post-sync binary output advances streamSeq normally from 99.
        let postSync = Data("post".utf8)
        ws1.deliver(.binary(postSync))
        try await waitUntil("post-sync output advances streamSeq") {
            client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 1, mutationEpoch: 2, lastSeq: 99 + UInt64(postSync.count))
        }

        // 2. Hold binary output behind parser backlog, then deliver resumeAck(fromSeq: 200):
        // draining the pre-ack chunk must not inflate streamSeq past 200.
        client.outputBacklog.setBacklogged(true)
        let beforeAck = client.session.pendingOutputByteCount
        ws1.deliver(.binary(Data("held-before-ack".utf8)))
        try await waitUntil("pre-ack binary output queued") { ws1.receiveCalls == 6 }
        ws1.deliver(.text(WebControlEnvelope.resumeAck(
            incarnation: 1, mutationEpoch: 3, fromSeq: 200, currentSeq: 200
        ).encoded()))
        try await waitUntil("resumeAck applied") {
            client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 1, mutationEpoch: 3, lastSeq: 200)
                && ws1.receiveCalls == 7
        }
        client.outputBacklog.setBacklogged(false)
        try await waitUntil("pre-ack output delivered") { client.session.pendingOutputByteCount > beforeAck }
        #expect(client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 1, mutationEpoch: 3, lastSeq: 200))

        // 3. Hold a chunk in the pump and trigger forceReconnectNow(): the replacement transport
        // must still pump new binary output cleanly and reset mutationEpoch on a new incarnation.
        client.outputBacklog.setBacklogged(true)
        ws1.deliver(.binary(Data("stale-before-reconnect".utf8)))
        try await waitUntil("pre-reconnect output queued") { ws1.receiveCalls == 8 }

        client.forceReconnectNow()
        ws1.fail(CancellationError())
        client.outputBacklog.setBacklogged(false)
        try await waitUntil("second socket opened") {
            let sockets = socketBox.all
            return sockets.count == 2 && sockets[1].receiveCalls == 1
        }
        let ws2 = socketBox.all[1]
        let cp2 = PagedTerminalCheckpoint(
            incarnation: 2, id: 2, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: false, hasAlternateHistory: false
        )
        ws2.deliver(.paged(.checkpoint(cp2)))
        try await waitUntil("second checkpoint installed") { renderer.installed == [1, 2] && ws2.receiveCalls == 2 }
        let afterReconnect = Data("after-reconnect".utf8)
        ws2.deliver(.binary(afterReconnect))
        try await waitUntil("post-reconnect output delivered") {
            client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 2, mutationEpoch: 0, lastSeq: UInt64(afterReconnect.count))
        }

        // 4. Suspending while unapplied pre-sync output is still queued must drop pendingResumeCursor
        // so resuming requests a fresh checkpoint instead of skipping dropped pre-sync bytes.
        client.outputBacklog.setBacklogged(true)
        ws2.deliver(.binary(Data("unapplied-pre-sync".utf8)))
        try await waitUntil("pre-suspend output queued") { ws2.receiveCalls == 4 }
        ws2.deliver(.text(WebControlEnvelope.streamSync(incarnation: 2, mutationEpoch: 1, seq: 300).encoded()))
        try await waitUntil("pre-suspend streamSync applied") {
            client.lastResumeCursorForTesting == TerminalResumeCursor(incarnation: 2, mutationEpoch: 1, lastSeq: 300)
                && ws2.receiveCalls == 5
        }
        client.suspend()
        ws2.fail(CancellationError())
        client.outputBacklog.setBacklogged(false)
        client.resume()
        try await waitUntil("third socket opened without stale resume cursor") {
            socketBox.all.count == 3
        }
        #expect(socketBox.options[2].resume == nil)
    }
}
#endif
