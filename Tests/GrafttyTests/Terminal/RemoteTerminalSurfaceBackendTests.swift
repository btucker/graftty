import AppKit
import Foundation
import GhosttyKit
import GrafttyKit
import GrafttyProtocol
import GrafttyRemoteClient
import NIOConcurrencyHelpers
import Testing
@testable import Graftty

@Suite("RemoteTerminalSurfaceBackend — Ghostty host-managed adapter", .serialized)
struct RemoteTerminalSurfaceBackendTests {
    enum UploadOutcome: CaseIterable { case accepted, rejected, lostControl, follower, failedWrite }

    @MainActor
    @Test("@spec TERM-10.3: When a Mac uploads a clipboard image to a Linux pane, the application shall send a named PNG through file upload and release queued input only after the matching host confirmation.", arguments: UploadOutcome.allCases)
    func linuxClipboardUpload(outcome: UploadOutcome) async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true)
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.close(); backend.surfaceWasFreed() }
        let recorder = RemoteSurfaceRecorder()
        backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: recorder.requestRefresh)
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        client.deliver(.text(WebControlEnvelope.imagePaste(.fileAvailable).encoded()))
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: outcome == .follower ? DisplayClientID("other") : hello.clientID,
            ownerKind: outcome == .follower ? .ios : .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1)).encoded()))
        let deadline = ContinuousClock.now + .seconds(5)
        while recorder.refreshCount() == 0 {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var errors: [String] = []
        backend.isLinuxHost = true
        #expect(!backend.pasteClipboardImage(from: board) { errors.append($0) })
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 8, bitsPerPixel: 32))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        if outcome == .accepted {
            board.setData(bitmap.tiffRepresentation, forType: .tiff)
        } else {
            board.setData(png, forType: .png)
        }
        backend.isLinuxHost = false
        #expect(!backend.pasteClipboardImage(from: board) { errors.append($0) })
        backend.isLinuxHost = true
        #expect(backend.pasteClipboardImage(from: board) { errors.append($0) })
        if outcome == .follower {
            try await client.waitForControlCounts(takeControl: 1)
            board.clearContents()
            // File drops can write directly while native key dispatch waits.
            try backend.write(Data("description".utf8))
            let deferred = backend.deferUserInputUntilOwned(reclaim: true) { owned in
                if owned { try? backend.write(Data([13])) }
            }
            #expect(deferred)
            client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
                grid: DisplayGrid(cols: 80, rows: 24), epoch: 2, revision: 2)).encoded()))
        } else {
            if outcome == .failedWrite { try backend.write(Data("describe".utf8)) }
            try backend.write(Data([13]))
        }
        while client.sentFrames().count < 3 {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        let messages = try client.sentFrames().map { frame -> WebControlEnvelope in
            guard case .text(let text) = frame else { throw TestReceiveFailure() }
            return try WebControlEnvelope.parse(Data(text.utf8))
        }
        guard case .imagePaste(.begin(let id, let count, let name)) = messages.first else {
            Issue.record("Missing file upload")
            return
        }
        #expect(name == "clipboard.png")
        guard case .imagePaste(.chunk(let chunkID, 0, let data)) = messages[1] else {
            Issue.record("Missing PNG chunk")
            return
        }
        #expect(chunkID == id)
        #expect(count == data.count)
        #expect(data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        if outcome != .accepted { #expect(data == png) }
        #expect(messages[2] == .imagePaste(.commit(id: id)))
        if outcome == .failedWrite { client.failNextSend() }
        client.deliver(.text(WebControlEnvelope.imagePaste(.result(id: UUID(), error: nil)).encoded()))
        if outcome == .lostControl {
            client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
                grid: DisplayGrid(cols: 80, rows: 24), epoch: 2, revision: 2)).encoded()))
        }
        client.deliver(.text(WebControlEnvelope.imagePaste(.result(id: id, error: outcome == .rejected ? "Rejected" : nil)).encoded()))
        while errors.isEmpty && !client.sentFrames().contains(.binary(Data([13]))) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        let success = outcome == .accepted || outcome == .follower
        #expect(errors.isEmpty == success)
        #expect(client.sentFrames().contains(.binary(Data([13]))) == success)
        if outcome == .follower {
            #expect(Array(client.sentFrames().suffix(2)) == [.binary(Data("description".utf8)), .binary(Data([13]))])
        }
    }

    @MainActor
    @Test("@spec REMOTE-12.19: When a Remote Mac receives an ownership snapshot acknowledging its live terminal grid, the application shall suppress matching resize requests from layout and native resize callbacks so the ownership exchange terminates.", arguments: [false, true])
    func acknowledgedGridDoesNotEchoThroughLayout(paged: Bool) async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true, supportsPagedHistory: paged
        )
        let backend = RemoteTerminalSurfaceBackend(client: client, pagedRendererFactory: { _, prepare in
            RemotePagedRenderer(prepare: prepare)
        })
        defer { backend.close(); backend.surfaceWasFreed() }
        let recorder = RemoteSurfaceRecorder()
        backend.bindSurfaceSync(currentGridSize: { (120, 40) }, requestRefresh: recorder.requestRefresh)
        // SurfaceHandle's presentation callback lays out the terminal, which
        // calls markLayoutSettled even when the dimensions have not changed.
        var presentations = 0
        backend.bindAttachmentGrid { [weak backend] _ in
            presentations += 1
            backend?.markLayoutSettled()
        }
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        if paged {
            client.deliver(.text(try PagedTerminalEnvelope(event: .checkpoint(.init(
                incarnation: 1, id: 1, cols: 120, rows: 40, ready: Data([1]),
                hasPrimaryHistory: false, hasAlternateHistory: false))).encoded()))
        }
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 120, rows: 40), epoch: 1, revision: 1
        )).encoded()))
        // Wait until ownership has been consumed, then drain the outbound
        // queue with input. This also proves typing remains writable.
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while recorder.refreshCount() == 0 || (paged && presentations < 3) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        backend.markLayoutSettled()
        RemoteTerminalSurfaceBackend.receiveResizeCallback(backend.userdataForTesting, 120, 40, 0, 0)
        try backend.write(Data("still typing".utf8))
        try await client.waitForSentFrames(count: 1)
        #expect(client.ownerResizes().isEmpty)
        #expect(client.sentFrames() == [.binary(Data("still typing".utf8))])

        RemoteTerminalSurfaceBackend.receiveResizeCallback(backend.userdataForTesting, 132, 43, 0, 0)
        try await client.waitForControlCounts(ownerResize: 1)
        #expect(client.ownerResizes() == [
            RecordedOwnerResize(clientID: hello.clientID, epoch: 1, cols: 132, rows: 43)
        ])
    }

    @MainActor
    @Test("@spec TERM-12.26: While a remote Mac follows a paged terminal, the application shall retain the last in-band source grid through ownership updates and restore-pin release until it becomes the display owner.")
    func pagedFollowerKeepsGridAfterHistoryAndReleasesItForOwner() async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true, supportsPagedHistory: true)
        var grids: [DisplayGrid?] = []
        let backend = RemoteTerminalSurfaceBackend(client: client, pagedRendererFactory: { _, prepare in
            RemotePagedRenderer(prepare: prepare)
        })
        defer { backend.close(); backend.surfaceWasFreed() }
        backend.bindAttachmentGrid { grids.append($0) }
        backend.bindSurfaceSync(currentGridSize: { (120, 40) }, requestRefresh: {})
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        let checkpointGrid = try DisplayGrid(cols: 80, rows: 24)
        client.deliver(.text(try PagedTerminalEnvelope(event: .checkpoint(.init(
            incarnation: 1, id: 1, cols: 80, rows: 24, ready: Data([1]),
            hasPrimaryHistory: false, hasAlternateHistory: false))).encoded()))
        try await waitForGridUpdates(2, grids: { grids })
        #expect(grids.last! == checkpointGrid, "Completion must preserve the checkpoint grid before ownership arrives")

        let followerGrid = try DisplayGrid(cols: 90, rows: 30)
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
            grid: followerGrid, epoch: 1, revision: 1)).encoded()))
        try await waitForGridUpdates(3, grids: { grids })
        #expect(grids.last! == checkpointGrid, "Ownership metadata must not resize the parser ahead of in-band VT")
        client.deliver(.text(try PagedTerminalEnvelope(event: .grid(cols: 90, rows: 30)).encoded()))
        try await waitForGridUpdates(4, grids: { grids })
        #expect(grids.last! == followerGrid, "A live grid update must update follower sizing without a restore pin")

        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: followerGrid, epoch: 2, revision: 2)).encoded()))
        try await waitForGridUpdates(5, grids: { grids })
        #expect(grids.last! == nil)
        try await client.waitForControlCounts(ownerResize: 1)
        #expect(client.ownerResizes().last?.cols == 120)

        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
            grid: checkpointGrid, epoch: 3, revision: 3)).encoded()))
        try await waitForGridUpdates(6, grids: { grids })
        #expect(grids.last! == followerGrid, "A new remote owner does not replace the in-band source grid")
    }

    @MainActor
    @Test("@spec TERM-12.27: While a remote Mac awaits or imports its initial terminal checkpoint, the application shall defer owner grid synchronization until that checkpoint is installed, then release the viewport without fetching older history.", arguments: [false, true])
    func pagedRestoreReleasesOwnerGridBeforeHistoryDemand(binary: Bool) async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true, supportsPagedHistory: true)
        var grids: [DisplayGrid?] = []
        let backend = RemoteTerminalSurfaceBackend(client: client, pagedRendererFactory: { _, prepare in
            RemotePagedRenderer(prepare: prepare)
        })
        defer { backend.close(); backend.surfaceWasFreed() }
        backend.bindAttachmentGrid { grids.append($0) }
        backend.bindSurfaceSync(currentGridSize: { (120, 40) }, requestRefresh: {})
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1)).encoded()))
        try await waitForGridUpdates(1, grids: { grids })
        backend.resyncVisibleGrid()
        RemoteTerminalSurfaceBackend.receiveResizeCallback(backend.userdataForTesting, 120, 40, 0, 0)
        #expect(client.ownerResizes().isEmpty)
        let checkpoint = PagedTerminalEvent.checkpoint(.init(
            incarnation: 1, id: 1, cols: 80, rows: 24, ready: Data([1]),
            hasPrimaryHistory: true, hasAlternateHistory: false))
        client.deliver(binary ? .paged(checkpoint) : .text(try PagedTerminalEnvelope(event: checkpoint).encoded()))
        try await client.waitForControlCounts(ownerResize: 1)
        #expect(grids.last! == nil)
        #expect(client.sentFrames().isEmpty, "The initial screen must not prefetch old history")
        #expect(client.ownerResizes().count == 1)
    }

    @MainActor
    @Test("@spec TERM-12.81: When a remote Mac becomes the display owner of a paged terminal whose source grid differs from the viewport, the application shall send the viewport size after installing the initial checkpoint, even if the ownership snapshot matches the viewport.", arguments: [false, true], [false, true])
    func reconcilesSourceGridWhenOwnershipAlreadyMatchesViewport(ownershipFirst: Bool, widthDiffers: Bool) async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true, supportsPagedHistory: true)
        var grids: [DisplayGrid?] = []
        let backend = RemoteTerminalSurfaceBackend(client: client, pagedRendererFactory: { _, prepare in
            RemotePagedRenderer(prepare: prepare)
        })
        defer { backend.close(); backend.surfaceWasFreed() }
        backend.bindAttachmentGrid { grids.append($0) }
        backend.bindSurfaceSync(currentGridSize: { (120, 40) }, requestRefresh: {})
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        let ownership = WebSocketFrame.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 120, rows: 40), epoch: 1, revision: 1
        )).encoded())
        let source = try DisplayGrid(cols: widthDiffers ? 80 : 120, rows: widthDiffers ? 40 : 24)
        let checkpoint = WebSocketFrame.paged(.checkpoint(.init(
            incarnation: 1, id: 1, cols: source.cols, rows: source.rows, ready: Data([1]),
            hasPrimaryHistory: false, hasAlternateHistory: false
        )))
        client.deliver(ownershipFirst ? ownership : checkpoint)
        try await waitForGridUpdates(ownershipFirst ? 1 : 2, grids: { grids })
        #expect(client.ownerResizes().isEmpty)
        client.deliver(ownershipFirst ? checkpoint : ownership)
        try await waitForGridUpdates(3, grids: { grids })
        #expect(grids.last! == nil)
        try await client.waitForControlCounts(ownerResize: 1)

        client.deliver(ownership)
        try await waitForGridUpdates(4, grids: { grids })
        try backend.write(Data("input".utf8))
        try await client.waitForSentFrames(count: 1)
        #expect(client.ownerResizes() == [
            RecordedOwnerResize(clientID: hello.clientID, epoch: 1, cols: 120, rows: 40)
        ])
    }

    @MainActor
    @Test("@spec PERF-1.47: While a warm local pane is hidden, its renderer shall pause history prefetch and resume from its checkpoint when shown.")
    func hiddenLocalPanePausesHistoryImport() async throws {
        var finishes = 0
        var visible = false
        var requests: [PagedTerminalRequest] = []
        let attachment = MacPagedAttachment(renderer: RemotePagedRenderer(prepare: { _ in }),
            shouldPrefetch: { visible }, finishGrid: { finishes += 1 }) { requests.append($0) }
        defer { attachment.close() }
        try await attachment.handle(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)))
        #expect(attachment.coordinator.status == .available)
        #expect(finishes == 1, "do not block owner resizes on hidden history")
        #expect(requests.isEmpty)
        visible = true
        attachment.schedulePrefetch()
        let deadline = ContinuousClock.now + .seconds(2)
        while requests.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        #expect(requests.count == 1)
    }

    @MainActor
    @Test func hiddenPageTimeoutCanRecoverAfterOwnerGridChange() async throws {
        var visible = true
        var requests: [PagedTerminalRequest] = []
        let attachment = MacPagedAttachment(renderer: RemotePagedRenderer(prepare: { _ in }),
            requestTimeout: .milliseconds(50), shouldPrefetch: { visible }, finishGrid: {}) { requests.append($0) }
        defer { attachment.close() }
        try await attachment.handle(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)))
        let deadline = ContinuousClock.now + .seconds(3)
        while requests.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        visible = false
        attachment.schedulePrefetch()
        while attachment.coordinator.status != .unavailable, ContinuousClock.now < deadline { await Task.yield() }
        #expect(attachment.coordinator.status == .unavailable)
        visible = true
        attachment.schedulePrefetch()
        try await attachment.handle(.grid(cols: 100, rows: 24))
        while !requests.contains(.checkpoint), ContinuousClock.now < deadline { await Task.yield() }
        #expect(requests.contains(.checkpoint))
    }

    @MainActor
    @Test("@spec TERM-12.63: If local eager history fails to send or times out, then the application shall release the restored source grid without waiting for another terminal event.", arguments: [false, true])
    func localHistoryFailureReleasesGrid(sendFails: Bool) async throws {
        var finishes = 0
        var requests = 0
        let attachment = MacPagedAttachment(renderer: RemotePagedRenderer(prepare: { _ in }),
            requestTimeout: .milliseconds(20), finishGrid: { finishes += 1 }) { _ in
                requests += 1
                if sendFails { throw PagedTerminalEnvelope.Error.invalid }
            }
        defer { attachment.close() }
        try await attachment.handle(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)))
        let deadline = ContinuousClock.now + .seconds(1)
        while finishes == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        #expect(requests == 1)
        #expect(attachment.coordinator.status == .unavailable)
        #expect(finishes == 1)
    }

    @MainActor
    @Test("@spec TERM-12.74: If a Mac initial owner resize times out after the user requests history, then the application shall retain that demand and show recovery at the loaded-history boundary.", arguments: [false, true])
    func initialResizeHistoryGateHasBoundedRecovery(alreadyRead: Bool) async throws {
        var requests: [PagedTerminalRequest] = []
        let attachment = MacPagedAttachment(renderer: RemotePagedRenderer(prepare: { _ in }),
            historyLoading: .onDemand, requestTimeout: .milliseconds(20), finishGrid: {}) { requests.append($0) }
        defer { attachment.close() }
        try await attachment.handle(.checkpoint(.init(incarnation: 1, id: 1, cols: 80, rows: 24,
            ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)))
        if alreadyRead { await attachment.viewportDidChange(requestHistory: true) }
        attachment.prepareInitialOwnerResize(cols: 120, rows: 24)
        if alreadyRead {
            try await attachment.handle(.grid(cols: 120, rows: 24))
            #expect(!requests.contains(.checkpoint), "A later resize must not silently replace history being read")
        } else {
            await attachment.viewportDidChange(requestHistory: true)
            #expect(requests.isEmpty, "Scroll demand waits for the ordered grid acknowledgment")
            let deadline = ContinuousClock.now + .seconds(1)
            while attachment.coordinator.status != .requiresRecovery, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(attachment.coordinator.status == .requiresRecovery)
            #expect(attachment.coordinator.showsHistoryRecovery)
            await attachment.coordinator.recover()
            #expect(requests == [.checkpoint])
        }
    }

    @MainActor
    private func waitForGridUpdates(_ count: Int, grids: () -> [DisplayGrid?]) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while grids().count < count {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func configureSetsHostManagedBackendAndReceiveCallbacks() {
        let client = FakeRemoteTerminalWebSocketClient()
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.surfaceWasFreed() }

        var config = ghostty_surface_config_new()
        backend.configure(&config)

        #expect(config.backend == GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED)
        #expect(config.receive_userdata != nil)
        #expect(config.receive_buffer != nil)
        #expect(config.receive_resize != nil)
    }

    @Test func receiveBufferCallbackSendsBinaryFrameToWebSocketClient() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }

        let bytes = Array("abc".utf8)
        bytes.withUnsafeBufferPointer { ptr in
            RemoteTerminalSurfaceBackend.receiveBufferCallback(
                backend.userdataForTesting,
                ptr.baseAddress,
                ptr.count
            )
        }

        try await client.waitForSentFrames(count: 1)
        #expect(client.sentFrames() == [.binary(Data("abc".utf8))])
    }

    @Test func receiveLoopWritesIncomingBinaryBytesAndRequestsRefresh() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let recorder = RemoteSurfaceRecorder()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            writeBuffer: recorder.writeBuffer,
            requestRefresh: recorder.requestRefresh
        )
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }

        try backend.start(surface: fakeSurface())
        client.deliver(.binary(Data("remote".utf8)))

        try await recorder.waitForWrites(count: 1)
        #expect(recorder.writes() == [Data("remote".utf8)])
        #expect(recorder.refreshCount() == 1)
    }

    @Test func receiveResizeCallbackForwardsGridSizeToWebSocketClient() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }

        RemoteTerminalSurfaceBackend.receiveResizeCallback(
            backend.userdataForTesting,
            132,
            43,
            2112,
            1032
        )

        try await client.waitForResizeCount(1)
        #expect(client.resizes() == [RemoteResize(cols: 132, rows: 43)])
    }

    @Test func closeCancelsReceiveLoopAndClosesWebSocketClient() throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.surfaceWasFreed() }

        try backend.start(surface: fakeSurface())
        backend.close()
        backend.close()

        #expect(client.closeCount() == 1)
    }

    @Test("""
    @spec REMOTE-13.17: When a remote terminal transport closes \
    unexpectedly, its host-managed adapter shall report the closure exactly \
    once so the viewer can recreate the proxy without closing the owner's \
    pane.
    """)
    func unexpectedReceiveFailureReportsClosureExactlyOnce() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let reported = LockedBoolean()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            onUnexpectedClose: { reported.setTrue() }
        )
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }

        try backend.start(surface: fakeSurface())
        client.failReceive()

        for _ in 0..<100 where !reported.value {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(reported.value)
    }

    @Test func explicitCloseDoesNotReportUnexpectedClosure() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let reported = LockedBoolean()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            onUnexpectedClose: { reported.setTrue() }
        )
        defer { backend.surfaceWasFreed() }

        try backend.start(surface: fakeSurface())
        backend.close()
        try await Task.sleep(for: .milliseconds(20))

        #expect(!reported.value)
    }

    @Test func closeWaitsForClaimedSurfaceWriteBeforeReturning() async throws {
        let client = FakeRemoteTerminalWebSocketClient()
        let blocker = BlockingRemoteSurfaceWrite()
        let closeFinished = LockedBoolean()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            writeBuffer: blocker.write
        )
        defer { backend.surfaceWasFreed() }

        try backend.start(surface: fakeSurface())
        client.deliver(.binary(Data("racing frame".utf8)))
        try await blocker.waitUntilEntered()

        let closeTask = Task.detached {
            backend.close()
            closeFinished.setTrue()
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(!closeFinished.value)

        blocker.release()
        await closeTask.value
        #expect(closeFinished.value)
    }

    @Test("@spec TERM-12.76: When a remote Mac types before its first ownership snapshot, the application shall queue that input and allow a fresh takeover after a later ownership change.")
    func earlyInputCanRecoverFromLostTakeover() async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true)
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.close(); backend.surfaceWasFreed() }
        let snapshots = RemoteSurfaceRecorder()
        backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: snapshots.requestRefresh)
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)

        try backend.write(Data("early".utf8))
        func deliverFollower(epoch: UInt64) throws {
            client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
                grid: DisplayGrid(cols: 80, rows: 24), epoch: epoch, revision: epoch
            )).encoded()))
        }
        try deliverFollower(epoch: 1)
        try await client.waitForControlCounts(takeControl: 1)
        try deliverFollower(epoch: 2)
        let deadline = ContinuousClock.now + .seconds(2)
        while snapshots.refreshCount() < 2 {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        try backend.write(Data("retry".utf8))
        try await client.waitForControlCounts(takeControl: 2)

        let hello = try #require(client.hellos().first)
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 3, revision: 3
        )).encoded()))
        try await client.waitForSentFrames(count: 1)
        #expect(client.sentFrames() == [.binary(Data("retry".utf8))])
    }

    @Test("@spec TERM-12.77: While a remote Mac follows another display, the application shall discard native terminal replies that lack user input context without requesting ownership.")
    func nativeRepliesDoNotRequestTakeover() async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true)
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.close(); backend.surfaceWasFreed() }
        backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: {})
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)

        let reply = Array("\u{1B}[0n".utf8)
        backend.withProgrammaticInput {
            reply.withUnsafeBufferPointer {
                RemoteTerminalSurfaceBackend.receiveBufferCallback(backend.userdataForTesting, $0.baseAddress, $0.count)
            }
        }
        try backend.write(Data("user".utf8))
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1
        )).encoded()))
        try await client.waitForSentFrames(count: 1)
        #expect(client.sentFrames() == [.binary(Data("user".utf8))])
    }

    @Test("@spec TERM-12.79: While a remote Mac is waiting for display control, the application shall hold native input until the host confirms ownership.")
    @MainActor
    func nativeInputWaitsForConfirmedOwnership() async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true)
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.close(); backend.surfaceWasFreed() }
        let recorder = RemoteSurfaceRecorder()
        backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: recorder.requestRefresh)
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)
        var completed: [Bool] = []
        #expect(backend.deferUserInputUntilOwned(reclaim: true) { completed.append($0) })
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1
        )).encoded()))
        try await client.waitForControlCounts(takeControl: 1)
        #expect(completed.isEmpty)
        #expect(backend.canTakeDisplayControl)
        let followerGrid = try DisplayGrid(cols: 80, rows: 24)
        #expect(backend.followerDisplayGrid == followerGrid)

        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: hello.clientID, ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 2, revision: 2
        )).encoded()))
        let deadline = ContinuousClock.now + .seconds(2)
        while completed.isEmpty {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(completed == [true])
        #expect(!backend.canTakeDisplayControl)
        #expect(backend.followerDisplayGrid == nil)
    }

    @Test("@spec TERM-12.80: When a remote Mac loses display control or closes, the application shall discard all terminal writes that have yet to reach the socket.", arguments: [false, true])
    func staleQueuedWritesAreDiscarded(close: Bool) async throws {
        let client = FakeRemoteTerminalWebSocketClient(supportsWebControlTextFrames: true)
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer { backend.close(); backend.surfaceWasFreed(); client.releaseSend() }
        let recorder = RemoteSurfaceRecorder()
        backend.bindSurfaceSync(currentGridSize: { (80, 24) }, requestRefresh: recorder.requestRefresh)
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let id = try #require(client.hellos().first).clientID
        func publish(owner: DisplayClientID, kind: DisplayClientKind, epoch: UInt64) throws {
            client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
                sessionName: "main", ownerClientID: owner, ownerKind: kind,
                grid: DisplayGrid(cols: 80, rows: 24), epoch: epoch, revision: epoch
            )).encoded()))
        }
        try publish(owner: id, kind: .mac, epoch: 1)
        let deadline = ContinuousClock.now + .seconds(2)
        func waitUntil(_ condition: () -> Bool) async throws {
            while !condition() {
                guard ContinuousClock.now < deadline else { throw TestTimeout() }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        try await waitUntil { recorder.refreshCount() >= 1 }
        client.pauseNextSend()
        try backend.write(Data("in flight".utf8))
        try await waitUntil { client.hasPausedSend }
        try backend.write(Data("stale one".utf8))
        try backend.write(Data("stale two".utf8))
        if close {
            backend.close()
        } else {
            try publish(owner: DisplayClientID("other"), kind: .ios, epoch: 2)
            try await waitUntil { recorder.refreshCount() >= 2 }
        }
        client.releaseSend()
        try await client.waitForSentFrames(count: 1)
        if !close {
            try publish(owner: id, kind: .mac, epoch: 3)
            try await waitUntil { recorder.refreshCount() >= 3 }
            try backend.write(Data("fresh".utf8))
            try await client.waitForSentFrames(count: 2)
        }
        try await Task.sleep(for: .milliseconds(30))
        let accepted: [WebSocketFrame] = [.binary(Data("in flight".utf8))]
        #expect(client.sentFrames() == (close ? accepted : accepted + [.binary(Data("fresh".utf8))]))
    }

    @Test func ownerAwareTransportQueuesInputUntilMacOwnsDisplay() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true
        )
        let backend = RemoteTerminalSurfaceBackend(client: client)
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }
        backend.bindSurfaceSync(
            currentWindowSize: {
                PtyProcess.WindowSize(
                    cols: 120,
                    rows: 40,
                    xpixel: 1_200,
                    ypixel: 800
                )
            },
            requestRefresh: {}
        )
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)

        let follower = try DisplayOwnershipSnapshot(
            sessionName: "main",
            ownerClientID: DisplayClientID("other-client"),
            ownerKind: .ios,
            grid: DisplayGrid(cols: 80, rows: 24),
            epoch: 1,
            revision: 1
        )
        client.deliver(.text(WebControlEnvelope.ownership(follower).encoded()))
        try backend.write(Data("queued".utf8), claimEngagement: true)
        try await client.waitForControlCounts(hello: 1, takeControl: 1)
        #expect(client.sentFrames().isEmpty)

        let owner = try DisplayOwnershipSnapshot(
            sessionName: "main",
            ownerClientID: hello.clientID,
            ownerKind: .mac,
            grid: DisplayGrid(cols: 120, rows: 40),
            epoch: 2,
            revision: 2
        )
        client.deliver(.text(WebControlEnvelope.ownership(owner).encoded()))
        try await client.waitForSentFrames(count: 1)

        #expect(client.sentFrames() == [.binary(Data("queued".utf8))])
        #expect(
            client.ownerResizes().isEmpty,
            "an ownership snapshot already carrying the live grid must not start a resize/broadcast loop"
        )
        let loss = AsyncStream<Void>.makeStream()
        backend.bindOwnershipLoss { loss.continuation.yield(()) }
        let replacementOwner = try DisplayOwnershipSnapshot(sessionName: "main",
            ownerClientID: DisplayClientID("other-client"), ownerKind: .ios,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 3, revision: 3)
        client.deliver(.text(WebControlEnvelope.ownership(replacementOwner).encoded()))
        var losses = loss.stream.makeAsyncIterator()
        _ = await losses.next()
        try backend.write(Data("stale completion literal".utf8), claimEngagement: false)
        #expect(client.sentFrames() == [.binary(Data("queued".utf8))])
        #expect(client.takeControlCount() == 1)
        loss.continuation.finish()
    }

    @Test("""
    @spec REMOTE-12.9: When a Remote Mac owns a terminal surface whose live \
    grid differs from the host snapshot, it shall request one owner resize and \
    stop requesting once the host snapshot acknowledges that grid.
    """)
    func ownerSnapshotResizesOnlyUntilHostAcknowledgesTheLiveGrid() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true
        )
        let recorder = RemoteSurfaceRecorder()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            requestRefresh: recorder.requestRefresh
        )
        defer {
            backend.close()
            backend.surfaceWasFreed()
        }
        backend.bindSurfaceSync(
            currentGridSize: { (cols: 132, rows: 43) },
            requestRefresh: recorder.requestRefresh
        )
        try backend.start(surface: fakeSurface())
        try await client.waitForControlCounts(hello: 1)
        let hello = try #require(client.hellos().first)

        let staleGrid = try DisplayOwnershipSnapshot(
            sessionName: "main",
            ownerClientID: hello.clientID,
            ownerKind: .mac,
            grid: DisplayGrid(cols: 120, rows: 40),
            epoch: 2,
            revision: 2
        )
        client.deliver(.text(WebControlEnvelope.ownership(staleGrid).encoded()))
        try await client.waitForControlCounts(ownerResize: 1)
        #expect(client.ownerResizes() == [
            RecordedOwnerResize(
                clientID: hello.clientID,
                epoch: 2,
                cols: 132,
                rows: 43
            ),
        ])

        let acknowledgedGrid = try DisplayOwnershipSnapshot(
            sessionName: "main",
            ownerClientID: hello.clientID,
            ownerKind: .mac,
            grid: DisplayGrid(cols: 132, rows: 43),
            epoch: 2,
            revision: 3
        )
        client.deliver(.text(WebControlEnvelope.ownership(acknowledgedGrid).encoded()))

        for _ in 0..<100 where recorder.refreshCount() < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.refreshCount() >= 2)
        #expect(
            client.ownerResizes().count == 1,
            "the host acknowledgement must terminate the resize/broadcast exchange"
        )
    }

    @MainActor
    @Test("@spec REMOTE-36.15: When a Mac viewer opens a remote terminal with a bundled hello, RemoteTerminalSurfaceBackend shall skip redundant sendHello, recognize ownership for the bundled client ID, track streamSync and resumeAck stream cursors, and call closeAfterPause when suspending for fast-resume.")
    func bundledHelloStreamSyncResumeAckAndCloseForFastResume() async throws {
        let bundledID = DisplayClientID("mac-bundled-client")
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: true
        )
        let recorder = RemoteSurfaceRecorder()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: bundledID,
            initialVisibility: .visible,
            writeBuffer: { _, data in recorder.writeBuffer(data) },
            requestRefresh: recorder.requestRefresh,
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }
        backend.bindSurfaceSync(currentGridSize: { (100, 30) }, requestRefresh: recorder.requestRefresh)
        try backend.start(surface: fakeSurface())

        // Bundled hello must skip sendHello and recognize ownership for bundledID.
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main",
            ownerClientID: bundledID,
            ownerKind: .mac,
            grid: DisplayGrid(cols: 100, rows: 30),
            epoch: 1,
            revision: 1
        )).encoded()))
        client.deliver(.paged(.checkpoint(.init(
            incarnation: 42, id: 1, cols: 100, rows: 30, ready: Data([1]),
            hasPrimaryHistory: false, hasAlternateHistory: false
        ))))
        client.deliver(.text(WebControlEnvelope.streamSync(incarnation: 42, mutationEpoch: 3, seq: 100).encoded()))
        client.deliver(.binary(Data("hello!".utf8))) // +6 bytes -> seq 106

        try await recorder.waitForWrites(count: 1)
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.currentResumeCursor != TerminalResumeCursor(incarnation: 42, mutationEpoch: 3, lastSeq: 106) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.hellos().isEmpty, "Bundled hello must not emit a duplicate sendHello")
        #expect(client.visibilities().isEmpty, "Matching bundled visibility must not emit redundant visibility")

        // ResumeAck on an already-installed surface updates stream cursor cleanly without requesting a checkpoint.
        client.deliver(.text(WebControlEnvelope.resumeAck(
            incarnation: 42, mutationEpoch: 4, fromSeq: 250, currentSeq: 260
        ).encoded()))
        while backend.currentResumeCursor != TerminalResumeCursor(incarnation: 42, mutationEpoch: 4, lastSeq: 250) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.sentFrames().isEmpty)

        // closeForFastResume() returns the tracked cursor and calls closeAfterPause().
        let cursor = backend.closeForFastResume()
        #expect(cursor == TerminalResumeCursor(incarnation: 42, mutationEpoch: 4, lastSeq: 250))
        #expect(client.closeAfterPauseCount() == 1)
        #expect(client.closeCount() == 0)

        // Subsequent close() is idempotent and must not double-close.
        backend.close()
        #expect(client.closeCount() == 0)
        #expect(client.closeAfterPauseCount() == 1)
    }

    @Test("@spec REMOTE-36.37: When RemoteTerminalSurfaceBackend closes for fast-resume while a terminal output write is executing on the surface, it shall wait for the in-flight write and include those committed bytes in the returned resume cursor so fast-resume does not replay them.")
    func closeForFastResumeIncludesInFlightSurfaceWriteBytes() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: true
        )
        let writeEntered = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let closeStarted = DispatchSemaphore(value: 0)
        let payload = Data("in-flight-line\n".utf8)

        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: DisplayClientID("mac-inflight-close"),
            initialVisibility: .visible,
            writeBuffer: { _, _ in
                writeEntered.signal()
                _ = releaseWrite.wait(timeout: .now() + .seconds(5))
            },
            requestRefresh: {},
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }
        defer { releaseWrite.signal() }
        try backend.start(surface: fakeSurface())

        client.deliver(.paged(.checkpoint(.init(
            incarnation: 55, id: 1, cols: 80, rows: 24, ready: Data([1]),
            hasPrimaryHistory: false, hasAlternateHistory: false
        ))))
        client.deliver(.text(WebControlEnvelope.streamSync(incarnation: 55, mutationEpoch: 1, seq: 100).encoded()))
        let deadline = ContinuousClock.now + .seconds(2)
        while backend.currentResumeCursor != TerminalResumeCursor(incarnation: 55, mutationEpoch: 1, lastSeq: 100) {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Deliver binary output whose writeBuffer blocks mid-call on the surface queue.
        client.deliver(.binary(payload))
        let entered = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: writeEntered.wait(timeout: .now() + .seconds(2)) == .success)
            }
        }
        #expect(entered, "writeBuffer should begin executing on the surface")

        // Invoke closeForFastResume() while writeBuffer is actively running, then release writeBuffer
        // once closeForFastResume() has begun joining the in-flight write.
        let closeTask = Task.detached {
            closeStarted.signal()
            return backend.closeForFastResume()
        }
        let startedClose = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: closeStarted.wait(timeout: .now() + .seconds(2)) == .success)
            }
        }
        #expect(startedClose)
        try await Task.sleep(for: .milliseconds(30))
        releaseWrite.signal()

        let cursor = await closeTask.value
        #expect(cursor == TerminalResumeCursor(
            incarnation: 55,
            mutationEpoch: 1,
            lastSeq: 100 + UInt64(payload.count)
        ))
    }

    @MainActor
    @Test("Receiving resumeAck on a fresh paged surface without an installed checkpoint requests a checkpoint from the reclaimed stream")
    func resumeAckOnFreshPagedSurfaceRequestsCheckpoint() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: true
        )
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: DisplayClientID("fresh-surface"),
            initialVisibility: .visible,
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }
        try backend.start(surface: fakeSurface())

        client.deliver(.text(WebControlEnvelope.resumeAck(
            incarnation: 9, mutationEpoch: 2, fromSeq: 50, currentSeq: 50
        ).encoded()))
        try await client.waitForSentFrames(count: 1)
        let sent = client.sentFrames()
        #expect(sent.count == 1)
        guard case .text(let text)? = sent.first else {
            Issue.record("expected text checkpoint request frame, got \(sent)")
            return
        }
        #expect(try PagedTerminalEnvelope.parse(text).request == .checkpoint)
        #expect(backend.currentResumeCursor == TerminalResumeCursor(incarnation: 9, mutationEpoch: 2, lastSeq: 50))
    }

    @MainActor
    @Test("setRendererVisible called while idle is preserved and applied on start", arguments: [false, true])
    func preStartHiddenVisibilityIsPreservedOnStart(bundledHello: Bool) async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: bundledHello
        )
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: DisplayClientID("pre-start-vis"),
            initialVisibility: .visible,
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }

        // Called while lifecycle == .idle — must NOT be dropped!
        backend.setRendererVisible(false)
        try backend.start(surface: fakeSurface())

        let deadline = ContinuousClock.now + .seconds(2)
        while client.visibilities().isEmpty {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.visibilities() == [.hidden])
        if !bundledHello {
            #expect(client.hellos().first?.visible == false)
        } else {
            #expect(client.hellos().isEmpty)
        }

        // Transitioning back to visible sends .visible once; repeating is deduplicated.
        backend.setRendererVisible(true)
        backend.setRendererVisible(true)
        while client.visibilities().count < 2 {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(25))
        #expect(client.visibilities() == [.hidden, .visible])
    }

    @MainActor
    @Test("@spec REMOTE-36.19: While the main thread is busy, RemoteTerminalSurfaceBackend shall keep delivering remote paged binary output off the main actor straight to the surface without waiting for a main-actor turn, and RelayedPagedEventBuffer shall enqueue and dequeue relay items in O(1) time via a circular buffer.")
    func pagedRemoteBinaryOutputDeliversWhileMainThreadIsBlocked() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: true
        )
        let written = DispatchSemaphore(value: 0)
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: DisplayClientID("off-main-client"),
            writeBuffer: { _, data in
                if data == Data("off-main-echo".utf8) {
                    written.signal()
                }
            },
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }
        try backend.start(surface: fakeSurface())
        // Let receivePagedLoop complete its one-time MainActor attachment setup and enter client.receive().
        let deadline = ContinuousClock.now + .seconds(2)
        while !client.hasReceiveWaiter {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }

        client.deliver(.binary(Data("off-main-echo".utf8)))
        // Block the main thread directly; off-main binary delivery must still signal without main.
        #expect(blockCallingThread(until: written), "remote paged binary output waited for the main thread")
    }

    @MainActor
    @Test("Hidden-at-attach non-v3 surface transitioning to visible before start sends .visible")
    func hiddenAtAttachNonV3SurfaceBecomingVisibleBeforeStartSendsVisible() async throws {
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: false
        )
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: DisplayClientID("non-v3-vis"),
            initialVisibility: .hidden,
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed() }

        backend.setRendererVisible(true)
        try backend.start(surface: fakeSurface())

        let deadline = ContinuousClock.now + .seconds(2)
        while client.visibilities().isEmpty {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.visibilities() == [.visible])
        #expect(client.hellos().first?.visible == true)
        #expect(client.hellos().first?.opensLinks == true)
    }

    @MainActor
    @Test("Ownership loss does not drop queued visibility or resumeAck checkpoint recovery frames")
    func ownershipLossPreservesVisibilityControlFrames() async throws {
        let id = DisplayClientID("owner-mac")
        let client = FakeRemoteTerminalWebSocketClient(
            supportsWebControlTextFrames: true,
            supportsPagedHistory: true,
            didBundleHello: true
        )
        let recorder = RemoteSurfaceRecorder()
        let backend = RemoteTerminalSurfaceBackend(
            client: client,
            displayClientID: id,
            initialVisibility: .visible,
            requestRefresh: recorder.requestRefresh,
            pagedRendererFactory: { _, prepare in RemotePagedRenderer(prepare: prepare) }
        )
        defer { backend.close(); backend.surfaceWasFreed(); client.releaseSend() }
        try backend.start(surface: fakeSurface())

        // Become owner, then pause an outbound PTY write so sendQueue is busy.
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: id, ownerKind: .mac,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 1, revision: 1
        )).encoded()))
        let deadline = ContinuousClock.now + .seconds(2)
        while recorder.refreshCount() < 1 {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        client.pauseNextSend()
        try backend.write(Data("blocked".utf8))
        while !client.hasPausedSend {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }

        // Queue a visibility transition AND lose ownership right away.
        backend.setRendererVisible(false)
        client.deliver(.text(WebControlEnvelope.ownership(try DisplayOwnershipSnapshot(
            sessionName: "main", ownerClientID: DisplayClientID("other"), ownerKind: .ios,
            grid: DisplayGrid(cols: 80, rows: 24), epoch: 2, revision: 2
        )).encoded()))
        while client.visibilities().isEmpty {
            guard ContinuousClock.now < deadline else { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.visibilities() == [.hidden])
    }
}

private func blockCallingThread(until semaphore: DispatchSemaphore) -> Bool {
    semaphore.wait(timeout: .now() + .seconds(2)) == .success
}

private final class BlockingRemoteSurfaceWrite: @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    var write: @Sendable (Data) -> Void {
        { [weak self] _ in
            guard let self else { return }
            condition.lock()
            entered = true
            condition.broadcast()
            while !released {
                condition.wait()
            }
            condition.unlock()
        }
    }

    func waitUntilEntered() async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    let isEntered = self.condition.withLock { self.entered }
                    if isEntered { return }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw TestTimeout()
            }
            try await group.next()
            group.cancelAll()
        }
    }

    func release() {
        condition.withLock {
            released = true
            condition.broadcast()
        }
    }
}

private final class LockedBoolean: @unchecked Sendable {
    private let lock = NIOLock()
    private var storage = false

    var value: Bool {
        lock.withLock { storage }
    }

    func setTrue() {
        lock.withLock {
            storage = true
        }
    }
}

private final class RemoteSurfaceRecorder: @unchecked Sendable {
    private let lock = NIOLock()
    private var recordedWrites: [Data] = []
    private var recordedRefreshCount = 0
    private var writeWaiters: [(Int, CheckedContinuation<Void, Error>)] = []

    var writeBuffer: @Sendable (Data) -> Void {
        { [weak self] data in
            self?.recordWrite(data)
        }
    }

    var requestRefresh: @Sendable () -> Void {
        { [weak self] in
            self?.recordRefresh()
        }
    }

    func waitForWrites(count: Int) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    let isReady = self.lock.withLock { () -> Bool in
                        if self.recordedWrites.count >= count {
                            return true
                        }
                        self.writeWaiters.append((count, continuation))
                        return false
                    }
                    if isReady {
                        continuation.resume()
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw TestTimeout()
            }
            try await group.next()
            group.cancelAll()
        }
    }

    func writes() -> [Data] {
        lock.withLock { recordedWrites }
    }

    func refreshCount() -> Int {
        lock.withLock { recordedRefreshCount }
    }

    private func recordWrite(_ data: Data) {
        let ready: [CheckedContinuation<Void, Error>]
        ready = lock.withLock {
            recordedWrites.append(data)
            let matching = writeWaiters.partitioned { recordedWrites.count >= $0.0 }
            writeWaiters = matching.remaining
            return matching.matches.map(\.1)
        }
        for waiter in ready {
            waiter.resume()
        }
    }

    private func recordRefresh() {
        lock.withLock {
            recordedRefreshCount += 1
        }
    }
}

private struct RemoteResize: Equatable {
    let cols: Int
    let rows: Int
}

private struct RecordedHello: Equatable {
    let clientID: DisplayClientID
    let kind: DisplayClientKind
    let role: DisplayClientRole
    let visible: Bool
    let cols: Int
    let rows: Int
    var opensLinks = false
}

private struct RecordedTakeControl: Equatable {
    let clientID: DisplayClientID
    let kind: DisplayClientKind
    let cols: Int
    let rows: Int
}

private struct RecordedOwnerResize: Equatable {
    let clientID: DisplayClientID
    let epoch: UInt64
    let cols: Int
    let rows: Int
}

private final class FakeRemoteTerminalWebSocketClient: WebSocketClient, @unchecked Sendable {
    private let lock = NIOLock()
    let supportsWebControlTextFrames: Bool
    let supportsPagedHistory: Bool
    let didBundleHello: Bool
    private var recordedSentFrames: [WebSocketFrame] = []
    private var pauseSend = false
    private var shouldFailSend = false
    func failNextSend() { lock.withLock { shouldFailSend = true } }
    private var parkedSend: CheckedContinuation<Void, Never>?
    var hasPausedSend: Bool { lock.withLock { parkedSend != nil } }

    func pauseNextSend() { lock.withLock { pauseSend = true } }

    func releaseSend() {
        let parked = lock.withLock {
            let parked = parkedSend
            parkedSend = nil
            return parked
        }
        parked?.resume()
    }
    private var recordedResizes: [RemoteResize] = []
    private var recordedHellos: [RecordedHello] = []
    private var recordedTakeControls: [RecordedTakeControl] = []
    private var recordedOwnerResizes: [RecordedOwnerResize] = []
    private var recordedVisibilities: [TerminalVisibility] = []
    private var recordedCloseCount = 0
    private var recordedCloseAfterPauseCount = 0
    private var receivedFrames: [WebSocketFrame] = []
    private var receiveFailurePending = false
    private var receiveWaiters: [CheckedContinuation<WebSocketFrame, Error>] = []
    private var sentWaiters: [(Int, CheckedContinuation<Void, Error>)] = []
    private var resizeWaiters: [(Int, CheckedContinuation<Void, Error>)] = []

    var hasReceiveWaiter: Bool { lock.withLock { !receiveWaiters.isEmpty } }

    init(
        supportsWebControlTextFrames: Bool = false,
        supportsPagedHistory: Bool = false,
        didBundleHello: Bool = false
    ) {
        self.supportsWebControlTextFrames = supportsWebControlTextFrames
        self.supportsPagedHistory = supportsPagedHistory
        self.didBundleHello = didBundleHello
    }

    func send(_ frame: WebSocketFrame) async throws {
        try lock.withLock {
            if shouldFailSend {
                shouldFailSend = false
                throw TestReceiveFailure()
            }
        }
        await withCheckedContinuation { continuation in
            let park = lock.withLock {
                guard pauseSend else { return false }
                pauseSend = false
                parkedSend = continuation
                return true
            }
            if !park { continuation.resume() }
        }
        let ready: [CheckedContinuation<Void, Error>]
        ready = lock.withLock {
            recordedSentFrames.append(frame)
            let matching = sentWaiters.partitioned { recordedSentFrames.count >= $0.0 }
            sentWaiters = matching.remaining
            return matching.matches.map(\.1)
        }
        for waiter in ready {
            waiter.resume()
        }
    }

    func receive() async throws -> WebSocketFrame {
        try await withCheckedThrowingContinuation { continuation in
            var shouldFail = false
            let frame: WebSocketFrame? = lock.withLock {
                if receiveFailurePending {
                    receiveFailurePending = false
                    shouldFail = true
                    return nil
                }
                if !receivedFrames.isEmpty {
                    return receivedFrames.removeFirst()
                }
                receiveWaiters.append(continuation)
                return nil
            }
            if shouldFail {
                continuation.resume(throwing: TestReceiveFailure())
                return
            }
            if let frame {
                continuation.resume(returning: frame)
                return
            }
        }
    }

    func close() {
        let waiters: [CheckedContinuation<WebSocketFrame, Error>]
        waiters = lock.withLock {
            recordedCloseCount += 1
            let waiters = receiveWaiters
            receiveWaiters = []
            return waiters
        }
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }
    }

    func closeAfterPause() {
        let waiters: [CheckedContinuation<WebSocketFrame, Error>]
        waiters = lock.withLock {
            recordedCloseAfterPauseCount += 1
            let waiters = receiveWaiters
            receiveWaiters = []
            return waiters
        }
        for waiter in waiters {
            waiter.resume(throwing: CancellationError())
        }
    }

    func sendVisibility(_ visibility: TerminalVisibility) async {
        lock.withLock {
            recordedVisibilities.append(visibility)
        }
    }

    func resize(cols: Int, rows: Int) async {
        let ready: [CheckedContinuation<Void, Error>]
        ready = lock.withLock {
            recordedResizes.append(RemoteResize(cols: cols, rows: rows))
            let matching = resizeWaiters.partitioned { recordedResizes.count >= $0.0 }
            resizeWaiters = matching.remaining
            return matching.matches.map(\.1)
        }
        for waiter in ready {
            waiter.resume()
        }
    }

    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int
    ) async {
        await sendHello(clientID: clientID, kind: kind, role: role, visible: visible, cols: cols, rows: rows, opensLinks: false)
    }

    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int,
        opensLinks: Bool
    ) async {
        lock.withLock {
            recordedHellos.append(RecordedHello(
                clientID: clientID,
                kind: kind,
                role: role,
                visible: visible,
                cols: cols,
                rows: rows,
                opensLinks: opensLinks
            ))
        }
    }

    func takeControl(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        cols: Int,
        rows: Int
    ) async {
        lock.withLock {
            recordedTakeControls.append(RecordedTakeControl(
                clientID: clientID,
                kind: kind,
                cols: cols,
                rows: rows
            ))
        }
    }

    func ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: Int,
        rows: Int
    ) async {
        lock.withLock {
            recordedOwnerResizes.append(RecordedOwnerResize(
                clientID: clientID,
                epoch: epoch,
                cols: cols,
                rows: rows
            ))
        }
    }

    func deliver(_ frame: WebSocketFrame) {
        let waiter: CheckedContinuation<WebSocketFrame, Error>?
        waiter = lock.withLock {
            if receiveWaiters.isEmpty {
                receivedFrames.append(frame)
                return nil
            } else {
                return receiveWaiters.removeFirst()
            }
        }
        waiter?.resume(returning: frame)
    }

    func failReceive() {
        let waiters: [CheckedContinuation<WebSocketFrame, Error>]
        waiters = lock.withLock {
            if receiveWaiters.isEmpty {
                receiveFailurePending = true
            }
            let waiters = receiveWaiters
            receiveWaiters = []
            return waiters
        }
        for waiter in waiters {
            waiter.resume(throwing: TestReceiveFailure())
        }
    }

    func waitForSentFrames(count: Int) async throws {
        try await waitFor(count: count, keyPath: \.recordedSentFrames, waiters: \.sentWaiters)
    }

    func waitForResizeCount(_ count: Int) async throws {
        try await waitFor(count: count, keyPath: \.recordedResizes, waiters: \.resizeWaiters)
    }

    func hellos() -> [RecordedHello] {
        lock.withLock { recordedHellos }
    }

    func ownerResizes() -> [RecordedOwnerResize] {
        lock.withLock { recordedOwnerResizes }
    }

    func takeControlCount() -> Int {
        lock.withLock { recordedTakeControls.count }
    }

    func waitForControlCounts(
        hello: Int = 0,
        takeControl: Int = 0,
        ownerResize: Int = 0
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                while true {
                    let ready = self.lock.withLock {
                        self.recordedHellos.count >= hello
                            && self.recordedTakeControls.count >= takeControl
                            && self.recordedOwnerResizes.count >= ownerResize
                    }
                    if ready { return }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw TestTimeout()
            }
            try await group.next()
            group.cancelAll()
        }
    }

    func sentFrames() -> [WebSocketFrame] {
        lock.withLock { recordedSentFrames }
    }

    func resizes() -> [RemoteResize] {
        lock.withLock { recordedResizes }
    }

    func closeCount() -> Int {
        lock.withLock { recordedCloseCount }
    }

    func closeAfterPauseCount() -> Int {
        lock.withLock { recordedCloseAfterPauseCount }
    }

    func visibilities() -> [TerminalVisibility] {
        lock.withLock { recordedVisibilities }
    }

    private func waitFor<Value>(
        count: Int,
        keyPath: ReferenceWritableKeyPath<FakeRemoteTerminalWebSocketClient, [Value]>,
        waiters: ReferenceWritableKeyPath<FakeRemoteTerminalWebSocketClient, [(Int, CheckedContinuation<Void, Error>)]>
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    let isReady = self.lock.withLock { () -> Bool in
                        if self[keyPath: keyPath].count >= count {
                            return true
                        } else {
                            self[keyPath: waiters].append((count, continuation))
                            return false
                        }
                    }
                    if isReady {
                        continuation.resume()
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 2_000_000_000)
                throw TestTimeout()
            }
            try await group.next()
            group.cancelAll()
        }
    }
}

private struct TestReceiveFailure: Error {}

private struct TestTimeout: Error {}

private extension Array {
    func partitioned(_ isMatch: (Element) -> Bool) -> (matches: [Element], remaining: [Element]) {
        var matches: [Element] = []
        var remaining: [Element] = []
        for element in self {
            if isMatch(element) {
                matches.append(element)
            } else {
                remaining.append(element)
            }
        }
        return (matches, remaining)
    }
}

@MainActor
private final class RemotePagedRenderer: PagedTerminalRenderer {
    private let prepare: (DisplayGrid?) -> Void
    init(prepare: @escaping (DisplayGrid?) -> Void) { self.prepare = prepare }
    func install(_ checkpoint: PagedTerminalCheckpoint, generation: UInt64) async throws {
        try await resize(cols: checkpoint.cols, rows: checkpoint.rows)
    }
    func resize(cols: UInt16, rows: UInt16) async throws {
        prepare(try DisplayGrid(cols: cols, rows: rows))
    }
    func setSourceGrid(cols: UInt16, rows: UInt16) async throws {}
    func appendHistory(_ data: Data, screen: UInt16, generation: UInt64) async -> PagedTerminalPageResult { .applied }
    func isNearHistoryTop(screen: UInt16, generation: UInt64) -> Bool { true }
    func isAtHistoryTop(screen: UInt16, generation: UInt64) -> Bool { true }
}
