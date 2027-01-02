import Foundation
import GrafttyCommandUI
import GrafttyProtocol
import GrafttyRemoteClient
import Testing
@testable import Graftty
@testable import GrafttyKit

@Suite("Remote worktree one-hop relay")
@MainActor
struct RemoteWorktreeRelayRouterTests {
    @Test(arguments: [true, false])
    func sidebarSharesPromotedContextsWhenPaneAttentionHasAStableID(stablePane: Bool) throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let raw = worktree(path: "/repo/feature", repositoryID: "/repo",
            layout: .leaf(sessionName: "pane", title: "Build", attentionText: "Review?", isBusy: false,
                          attentionSource: .userNotify, attentionTimestamp: Date(timeIntervalSince1970: 10)),
            origin: .init(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0))
            .with(sidebar: .init(id: "wt", projectID: "p", paneIDs: stablePane ? ["pane": "slot"] : nil))
        var sources: [String: WorktreePanes] = [:]
        let promoted = router.promotedWorktrees(snapshots: [RemoteMacIdentity(remote): [raw]], remoteMacs: [remote]) {
            sources[$1.path] = $0
        }
        let routes = SidebarPromotedRows(promoted: promoted, sources: sources)
        let alias = try #require(promoted.first)
        #expect(routes.reportRow(for: raw) == alias)
        #expect(routes.placementRow(for: raw) == (stablePane ? alias : raw))
        var stale = raw
        stale.displayName = "Earlier snapshot"
        #expect(routes.placementRow(for: stale) == stale)

        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let navigation = SidebarNavigationState(prefix: "relay", defaults: defaults)
        navigation.dismissRequest(in: navigation.worktreeContext(alias))
        let merged = SidebarMergedRows.make(projects: [], localRows: [], remoteRows: [raw],
                                            localDeviceID: nil, availability: { _ in .reachable })
        var builds = 0
        let list = SidebarListProjection(merged: merged, live: promoted, placementRow: routes.placementRow) {
            builds += 1
            return navigation.worktreeContext($0)
        }
        #expect(list.waiting.isEmpty)
        let expected = merged.sections(for: "p")
        #expect(list.sections(projectID: "p") == WorktreeActivitySections.make(pinned: expected.pinned, temporary: expected.temporary,
            context: navigation.worktreeContext, holding: nil))
        #expect(list.context(for: routes.reportRow(for: raw)) == navigation.worktreeContext(alias))
        #expect(builds == (stablePane ? 1 : 2))
    }

    @Test("@spec REMOTE-13.104: When a Mac loses its upstream host snapshot, the application shall remove the relay-only worktree and invalidate its pane and worktree aliases.")
    func relayDisappearsWithoutUpstreamSnapshot() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let source = worktree(path: "/repo/feature", repositoryID: "/repo",
            layout: .leaf(sessionName: "shell", title: "", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0))
        let rows = router.promotedWorktrees(snapshots: [RemoteMacIdentity(remote): [source]], remoteMacs: [remote])
        let row = try #require(rows.first)
        let alias = try #require(row.layout?.leaves.first?.sessionName)
        #expect(router.resolvePane(alias)?.sessionName == "shell")
        #expect(router.resolveWorktree(row.path)?.path == source.path)

        #expect(router.promotedWorktrees(snapshots: [:], remoteMacs: [remote]).isEmpty)
        #expect(router.resolvePane(alias) == nil)
        #expect(router.resolveWorktree(row.path) == nil)
    }

    @Test("@spec REMOTE-13.67: When a Mac relays a worktree to a paired viewer, the application shall map live and retained agent sessions and their native previews to the same aliases as pane inventory.")
    func relayedAgentsMatchPaneInventory() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let live = AgentSessionInfo(id: "agent", name: "Implementer", provider: "codex", status: "running",
            sessionName: "agent-session", assignmentID: "assignment", retainedSessionName: "agent-session",
            launched: true, chatAvailable: true)
        let finished = AgentSessionInfo(id: "finished", name: "Review", provider: "claude", status: "closed",
            sessionName: nil, completionID: "completion", result: "Done", retainedSessionName: "finished-session")
        let original = worktree(path: "/repo/feature", repositoryID: "/repo",
            layout: .leaf(sessionName: "agent-session", title: "/", attentionText: nil, isBusy: false, attentionSource: nil), origin: nil)
            .with(agents: [live, finished])
        let row = try #require(router.promotedWorktrees(snapshots: [RemoteMacIdentity(remote): [original]], remoteMacs: [remote]).first)
        let session = try #require(row.layout?.leaves.first?.sessionName)
        let agent = try #require(row.agents?.first)
        #expect(agent.sessionName == session)
        #expect(agent.retainedSessionName == session)
        #expect(agent.id == live.id && agent.assignmentID == live.assignmentID)
        #expect(agent.launched == true)
        #expect(agent.chatAvailable == nil)
        #expect(row.agents?.first?.presentationSessionName == session)
        #expect(row.chatAgent(session: session) == nil)
        let retained = try #require(row.agents?.last)
        #expect(retained.sessionName == nil)
        #expect(retained.retainedSessionName?.hasPrefix("relay-pane-") == true)
        #expect(retained.completionID == finished.completionID && retained.result == finished.result)
        #expect(router.resolvePane(session)?.sessionName == "agent-session")
        let route = try #require(router.resolveWorktree(row.path))
        let preview = RemoteOpenOffer(id: UUID(), filename: "layout.html", byteCount: 12,
                                      paneSessionName: "agent-session", previewKind: "file")
        let relayed = router.promotedOffer(preview, in: route)
        #expect(relayed.paneSessionName == session)
        #expect(relayed.id == preview.id)
    }

    @Test("@spec PORTS-5.64: When validating a one-hop agent route, the application shall reject missing, ambiguous, mismatched or stale pane and worktree identities.")
    func agentLinkAliases() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter(directRoutesOnly: true)
        let agent = AgentSessionInfo(id: "agent", name: "Fixture", provider: "codex", status: "running",
                                     sessionName: "session", assignmentID: "assignment")
        let row = worktree(path: "/fixture", repositoryID: "repo",
            layout: .leaf(sessionName: "session", title: "", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: remote.id, deviceLabel: remote.label, relayDepth: 0))
            .with(sidebar: .init(id: "stable", projectID: "repo", paneIDs: ["session": "pane"]), agents: [agent])
        let promoted = try #require(router.promotedWorktrees(snapshots: [RemoteMacIdentity(remote): [row]], remoteMacs: [remote]).first)
        let session = try #require(promoted.agents?.first?.sessionName)
        let route = try #require(AgentLinkRoute(source: promoted, session: session))
        #expect(router.resolvePane(route.pane)?.sessionName == "session")
        #expect(router.resolveWorktree(route.worktree)?.path == row.path)
        #expect(route.target.resolve(in: [row])?.session == "session")
        #expect(AgentLinkRoute(source: promoted, session: nil) == nil)
        #expect(AgentLinkRoute(source: promoted, session: "session") == nil)
        #expect(AgentLinkRoute(source: promoted.with(path: "relay-worktree-other"), session: session) == nil)
        #expect(AgentLinkRoute(source: promoted.with(origin: .init(deviceID: remote.id, deviceLabel: "", relayDepth: 2)), session: session) == nil)
        #expect(route.target.resolve(in: [row, row.with(path: "/other")]) == nil)
        #expect(route.target.resolve(in: [row.with(agents: [agent, agent])]) == nil)
        #expect(route.target.resolve(in: [row.with(origin: .init(deviceID: .generate(), deviceLabel: "", relayDepth: 0))]) == nil)
        for panes in [["session": "different"], ["session": "pane", "other": "pane"]] {
            #expect(route.target.resolve(in: [row.with(sidebar: .init(id: "stable", projectID: "repo", paneIDs: panes))]) == nil)
        }
        router.evictHost(RemoteMacIdentity(remote))
        #expect(router.resolvePane(route.pane) == nil)
        #expect(router.resolveWorktree(route.worktree) == nil)
    }

    @Test("An onward router drops pending routes as soon as the snapshot identifies their target as downstream")
    func pendingRouteBecomesDownstream() throws {
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        let router = RemoteWorktreeRelayRouter(directRoutesOnly: true)
        let created = router.registerCreatedWorktree(identity: identity, path: "route", paneSessionName: "pane")
        let row = worktree(path: "route", repositoryID: "project", layout: nil,
            origin: .init(deviceID: .generate(), deviceLabel: "Downstream", relayDepth: 1))
        router.updateRoutes(for: remote, snapshot: [row])
        #expect(router.resolveWorktree(created.worktreeID) == nil)
        #expect(router.resolvePane(created.paneID) == nil)
        #expect(router.promotedWorktrees(snapshots: [identity: [row]], remoteMacs: [remote]).isEmpty)
        #expect(router.resolveWorktree(created.worktreeID) == nil)
        #expect(router.resolvePane(created.paneID) == nil)
    }

    @Test("Listing onward repositories preserves local downstream project routes")
    func onwardRepositoryListPreservesDownstreamRoute() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let owner = WorktreeOrigin(deviceID: .init(value: "worker"), deviceLabel: "Worker", relayDepth: 1)
        let project = SidebarProject(id: "worker:project", repositoryID: "worker-repo-alias", name: "Project", owner: owner)
        let promoted = try #require(router.promoteProjects([project], from: remote, includeRelayed: true).first)
        let before = try #require(router.resolveRepository(promoted.repositoryID))
        _ = router.promotedRepositories([], from: remote)
        #expect(router.resolveRepository(promoted.repositoryID) == before)
        #expect(before.downstreamOwnerID == owner.deviceID)
    }

    @Test("@spec PERF-1.73: When RemoteWorktreeRelayRouter promotes snapshots across repeated projections or single-host updates, the application shall memoize HMAC-SHA256 relay aliases and reuse cached promoted rows for unchanged hosts, evicting a host's caches when it disconnects.")
    func memoizesAliasesAndCachesPromotedRowsPerHost() throws {
        let hostA = RemoteMac(
            id: RemoteDeviceID(value: "host-a"),
            label: "Host A",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 1, count: 32))
        )
        let hostB = RemoteMac(
            id: RemoteDeviceID(value: "host-b"),
            label: "Host B",
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 2, count: 32))
        )
        let idA = RemoteMacIdentity(hostA)
        let idB = RemoteMacIdentity(hostB)
        let router = RemoteWorktreeRelayRouter()

        let rowA = worktree(
            path: "/repo-a/feature", repositoryID: "/repo-a",
            layout: .leaf(sessionName: "pane-a", title: "Shell", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: hostA.id, deviceLabel: hostA.label, relayDepth: 0)
        )
        let rowB = worktree(
            path: "/repo-b/main", repositoryID: "/repo-b",
            layout: .leaf(sessionName: "pane-b", title: "Tests", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: .init(deviceID: hostB.id, deviceLabel: hostB.label, relayDepth: 0)
        )
        let snapshots: [RemoteMacIdentity: [WorktreePanes]] = [idA: [rowA], idB: [rowB]]

        let first = router.promotedWorktrees(snapshots: snapshots, remoteMacs: [hostA, hostB])
        let initialAliases = router.aliasComputeCount
        #expect(initialAliases > 0)
        #expect(router.promotedHostComputeCount == 2)

        // Repeated projections reuse both cached promoted rows and memoized aliases.
        for _ in 0..<3 {
            let repeated = router.promotedWorktrees(snapshots: snapshots, remoteMacs: [hostA, hostB])
            #expect(repeated == first)
        }
        #expect(router.aliasComputeCount == initialAliases)
        #expect(router.promotedHostComputeCount == 2)

        // Single-host delta updates only hostA, reuses memoized aliases, and does not touch hostB.
        let updatedRowA = worktree(
            path: "/repo-a/feature", repositoryID: "/repo-a",
            layout: .leaf(sessionName: "pane-a", title: "Shell", attentionText: "Needs input", isBusy: false, attentionSource: .userNotify),
            origin: .init(deviceID: hostA.id, deviceLabel: hostA.label, relayDepth: 0)
        )
        router.updateRoutes(for: hostA, snapshot: [updatedRowA])
        #expect(router.promotedHostComputeCount == 3)
        #expect(router.aliasComputeCount == initialAliases)
        let promotedA = try #require(first.first(where: { $0.origin?.deviceID == hostA.id }))
        let promotedB = try #require(first.first(where: { $0.origin?.deviceID == hostB.id }))
        #expect(router.resolveWorktree(promotedA.path)?.identity == idA)
        #expect(router.resolveWorktree(promotedB.path)?.identity == idB)

        // Evicting hostA removes only hostA's routes and alias cache.
        router.evictHost(idA)
        #expect(router.resolveWorktree(promotedA.path) == nil)
        #expect(router.resolveWorktree(promotedB.path)?.identity == idB)

        // Re-promoting hostA after eviction recomputes its aliases and promoted rows.
        router.updateRoutes(for: hostA, snapshot: [updatedRowA])
        #expect(router.aliasComputeCount > initialAliases)
        #expect(router.promotedHostComputeCount == 4)
        #expect(router.resolveWorktree(promotedA.path)?.identity == idA)
    }

    @Test("@spec REMOTE-13.32: When a paged relay reports checkpoint or grid dimensions, the application shall publish the size callback only after earlier output events have been consumed.", arguments: [false, true])
    func pagedSizeCallbacksFollowQueuedOutput(checkpoint: Bool) async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        defer { Task { await stream.close() } }
        let sizes = LockedRelaySizes()
        stream.onPTYSize = { sizes.append(cols: $0, rows: $1) }
        let change: PagedTerminalEvent = checkpoint
            ? .checkpoint(.init(incarnation: 1, id: 2, cols: 91, rows: 17,
                ready: Data("ready".utf8), hasPrimaryHistory: false, hasAlternateHistory: false))
            : .grid(cols: 91, rows: 17)
        client.deliver(.binary(Data("old grid".utf8)))
        client.deliver(.text(try PagedTerminalEnvelope(event: change).encoded()))
        client.deliverEnd(status: 0)
        try await waitUntil { client.didReceiveEnd }
        #expect(sizes.values().isEmpty)
        var iterator = stream.events.makeAsyncIterator()
        #expect(await iterator.next() == .output(Data("old grid".utf8)))
        #expect(sizes.values().isEmpty)
        #expect(await iterator.next() == change)
        #expect(sizes.values() == [RelaySize(cols: 91, rows: 17)])
        #expect(await iterator.next() == .ended(0))
    }

    @Test("@spec REMOTE-13.29: When a relayed terminal receives a burst of small output frames within its byte and event limits, the application shall preserve all output in order and shall keep the attachment open until the source ends.")
    func pagedRelayKeepsSmallOutputBurstsConnected() async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        let sizes = LockedRelaySizes()
        stream.onPTYSize = { sizes.append(cols: $0, rows: $1) }
        var expected = Data()
        for index in 0..<1_000 {
            let byte = UInt8(index % 256)
            expected.append(byte)
            client.deliver(.binary(Data([byte])))
        }
        client.deliver(.text(try PagedTerminalEnvelope(event: .grid(cols: 91, rows: 17)).encoded()))
        client.deliver(.binary(Data("tail".utf8)))
        client.deliverEnd(status: 0)
        try await waitUntil { client.didReceiveEnd }
        #expect(!client.didClose)
        var output = Data()
        var controls: [PagedTerminalEvent] = []
        for await event in stream.events {
            if case .output(let data) = event { output.append(data) }
            else {
                if case .grid = event { #expect(output == expected) }
                controls.append(event)
            }
        }
        expected.append(Data("tail".utf8))
        #expect(output == expected)
        #expect(controls == [.grid(cols: 91, rows: 17), .ended(0)])
        await stream.close()
    }

    @Test("@spec REMOTE-13.28: When a paged relay receives process exit while its bounded output queue is full, the application shall retain and deliver the exit status after the queued terminal events.")
    func pagedRelayRetainsExitWhenQueueIsFull() async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        let grid = WebSocketFrame.text(try PagedTerminalEnvelope(event: .grid(cols: 91, rows: 17)).encoded())
        for _ in 0..<256 { client.deliver(grid) }
        client.deliverEnd(status: 7)
        try await waitUntil { client.didReceiveEnd }
        // Keep the consumer stalled while the relay handles the received EOF.
        try await Task.sleep(for: .milliseconds(30))
        var events: [PagedTerminalEvent] = []
        for await event in stream.events { events.append(event) }
        #expect(events.count == 257)
        #expect(events.last == .ended(7))
        await stream.close()
    }

    @Test("@spec REMOTE-13.27: While a relay's mobile receiver is stalled, the application shall stop taking output from the upstream terminal once the relay's bounded queue is full, without closing the attachment or dropping terminal events, and shall resume in order when the receiver drains the queue.", arguments: ["events", "bytes"])
    func pagedRelayPausesUpstreamWhileReceiverStalls(limit: String) async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        // A control frame keeps each event distinct, so "events" reaches its
        // count limit. A unique first byte makes every output event checkable.
        let count = 600
        let frames: [WebSocketFrame] = try (0..<count).map { index in
            limit == "bytes"
                ? .binary(Data(repeating: UInt8(truncatingIfNeeded: index), count: 64 * 1024))
                : .text(try PagedTerminalEnvelope(event: .grid(cols: UInt16(80 + index % 7), rows: 17)).encoded())
        }
        frames.forEach(client.deliver)
        // Measure only after the relay has made no progress for a settle period.
        var paused = client.pendingFrameCount
        var settled = false
        for _ in 0..<100 where !settled {
            try await Task.sleep(for: .milliseconds(100))
            let pending = client.pendingFrameCount
            settled = pending == paused
            paused = pending
        }
        #expect(settled, "The relay must stop taking output while its queue is full")
        #expect(paused > 0)
        #expect(!client.didClose)
        var received = 0
        var bytes = Data()
        var events = stream.events.makeAsyncIterator()
        while received < (limit == "bytes" ? count * 64 * 1024 : count) {
            switch await events.next() {
            case .output(let data)?:
                received += data.count
                bytes.append(data)
            case .grid?: received += 1
            default: Issue.record("Unexpected relay event"); return
            }
        }
        if limit == "bytes" {
            #expect(bytes == frames.reduce(into: Data()) { result, frame in
                if case .binary(let data) = frame { result.append(data) }
            })
        }
        #expect(!client.didClose)
        await stream.close()
    }

    @Test func closingRelayReleasesWaitingEventConsumer() async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        let next = Task {
            var events = stream.events.makeAsyncIterator()
            return await events.next()
        }
        await Task.yield()
        await stream.close()
        #expect(await next.value == nil)
    }

    @Test func cancellingRelayEventConsumerDoesNotHang() async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        let next = Task {
            var events = stream.events.makeAsyncIterator()
            return await events.next()
        }
        await Task.yield()
        next.cancel()
        #expect(await next.value == nil)
        await stream.close()
    }

    @Test func outputBatchingPreservesEveryPagingBarrier() async {
        let buffer = RelayedPagedEventBuffer()
        let request = PagedTerminalHistoryRequest(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0)
        let barriers: [PagedTerminalEvent] = [
            .checkpoint(.init(incarnation: 1, id: 2, cols: 80, rows: 24, ready: Data([1]), hasPrimaryHistory: true, hasAlternateHistory: false)),
            .page(.init(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0, data: Data([2]), complete: true)),
            .grid(cols: 90, rows: 30),
            .unavailable(.init(request: request, reason: .expired)),
        ]
        var expected: [PagedTerminalEvent] = []
        for barrier in barriers {
            #expect(buffer.enqueue(.output(Data("a".utf8))) == .accepted)
            #expect(buffer.enqueue(.output(Data("b".utf8))) == .accepted)
            #expect(buffer.enqueue(barrier) == .accepted)
            expected.append(.output(Data("ab".utf8)))
            expected.append(barrier)
        }
        buffer.finish(exitStatus: 7)
        expected.append(.ended(7))
        var actual: [PagedTerminalEvent] = []
        while let event = await buffer.next() { actual.append(event) }
        #expect(actual == expected)
    }

    @Test(arguments: ["checkpoint", "history"])
    func snapshotPayloadsConsumeAndReleaseTheirByteBudget(kind: String) async {
        let buffer = RelayedPagedEventBuffer()
        let size = kind == "checkpoint" ? PagedTerminalLimits.readyBytes : PagedTerminalLimits.pageBytes
        let bytes = Data(repeating: 42, count: size)
        let event: PagedTerminalEvent = kind == "checkpoint"
            ? .checkpoint(.init(incarnation: 1, id: 2, cols: 80, rows: 24, ready: bytes, hasPrimaryHistory: true, hasAlternateHistory: false))
            : .page(.init(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0, data: bytes, complete: true))
        for _ in 0..<(RelayedPagedEventBuffer.byteLimit / size) {
            #expect(buffer.enqueue(event) == .accepted)
        }
        #expect(buffer.enqueue(.output(Data([1]))) == .overflow)
        #expect(await buffer.next() == event)
        #expect(buffer.enqueue(.output(Data([1]))) == .accepted)
        buffer.cancel()
        #expect(await buffer.next() == nil)
    }

    @Test("@spec REMOTE-13.26: When a relayed session has never had a display owner, the application shall preserve its reported source grid rather than publish the ownerless hello's echoed client dimensions.")
    func ownerlessRelayHelloDoesNotOverrideSourceGrid() async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        let sizes = LockedRelaySizes()
        stream.onPTYSize = { sizes.append(cols: $0, rows: $1) }
        let snapshot = try DisplayOwnershipSnapshot(sessionName: "session", ownerClientID: nil,
            ownerKind: nil, grid: DisplayGrid(cols: 80, rows: 24), epoch: 0, revision: 0)
        let echoedHello = WebControlEnvelope.ownership(snapshot).encoded()
        client.deliver(.text(echoedHello))
        client.deliver(.text(WebControlEnvelope.grid(cols: 120, rows: 67).encoded()))
        client.deliver(.text(echoedHello))
        client.deliver(.binary(Data("replay".utf8)))
        var output = stream.inboundBytes.makeAsyncIterator()
        #expect(await output.next() == Data("replay".utf8))
        #expect(sizes.values() == [RelaySize(cols: 120, rows: 67)])
        await stream.close()
    }

    @Test("@spec REMOTE-13.25: While a mobile client follows a pane through one intermediary Mac, the application shall relay current-screen checkpoints with their source grid, live bytes, and history pages in order, and forward history and checkpoint requests to the source Mac.")
    func pagedRelayPreservesSourceGridAndEventOrder() async throws {
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        let stream = try RelayedPagedTerminalStream(client: client)
        let checkpoint = PagedTerminalCheckpoint(incarnation: 1, id: 2, cols: 120, rows: 67,
            ready: Data("ready".utf8), hasPrimaryHistory: true, hasAlternateHistory: false)
        let page = PagedTerminalPage(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0,
            screen: 0, data: Data("history".utf8), complete: true)
        let expected: [PagedTerminalEvent] = [.checkpoint(checkpoint), .output(Data("live".utf8)),
            .grid(cols: 121, rows: 68), .page(page)]
        let collected = Task {
            var values: [PagedTerminalEvent] = []
            for await event in stream.events {
                values.append(event)
                if values.count == expected.count { break }
            }
            return values
        }
        for event in expected {
            if case .output(let data) = event { client.deliver(.binary(data)) }
            else { client.deliver(.text(try PagedTerminalEnvelope(event: event).encoded())) }
        }
        #expect(await collected.value == expected)
        let request = PagedTerminalHistoryRequest(incarnation: 1, checkpointID: 2, requestID: 3, ordinal: 0, screen: 0)
        try await stream.requestHistory(request)
        try await stream.requestCheckpoint()
        let requests = try client.sentFrames().map { frame -> PagedTerminalRequest? in
            guard case .text(let text) = frame else { return nil }
            return try PagedTerminalEnvelope.parse(text).request
        }
        #expect(requests == [.history(request), .checkpoint])
        await stream.close()
    }

    @Test("@spec REMOTE-14.5: When a directly connected Mac omits sidebar metadata, the application shall namespace fallback project identities by the owning Mac and preserve them across one-hop routing.")
    func legacySidebarIdentitySurvivesRelay() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let legacy = worktree(path: "/repos/one/.worktrees/feature", repositoryID: "/repos/one",
                              layout: nil, origin: nil)
        let promoted = try #require(router.promotedWorktrees(
            snapshots: [RemoteMacIdentity(remote): [legacy]], remoteMacs: [remote]).first)
        #expect(promoted.sidebar?.projectID == "\(remote.id.value):/repos/one")
        #expect(promoted.sidebar?.id == "\(remote.id.value):/repos/one:/repos/one/.worktrees/feature")
        #expect(SidebarProjection.projectID(promoted) == "\(remote.id.value):/repos/one")
        let normalized = RemoteWorktreeRelayRouter.normalizingSidebarIdentity(legacy, ownerID: remote.id, ownerLabel: remote.label)
        let project = try #require(router.promoteProjects(SidebarProjection.projects([normalized]), from: remote).first)
        #expect(project.id == SidebarProjection.projectID(promoted))
        #expect(project.repositoryID == promoted.repositoryID)
        let other = RemoteWorktreeRelayRouter.normalizingSidebarIdentity(legacy, ownerID: .init(value: "other-mac"), ownerLabel: "Other")
        #expect(SidebarProjection.projectID(other) != project.id)
    }

    @Test("""
    @spec REMOTE-13.1: While a Mac shares worktrees from a directly connected \
    Remote Mac, the application shall preserve the remote split layout, replace \
    resource identifiers with opaque one-hop aliases, and exclude any row that \
    was already relayed by the downstream Mac.
    """)
    func promotesOnlyDirectRowsAndPreservesLayout() throws {
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        let router = RemoteWorktreeRelayRouter()
        let worktreeAttentionTimestamp = Date(timeIntervalSince1970: 1_000)
        let paneAttentionTimestamp = Date(timeIntervalSince1970: 2_000)
        let directLayout = PaneLayoutNode.split(
            direction: .horizontal,
            ratio: 0.37,
            left: .leaf(
                sessionName: "left-pane",
                title: "editor",
                attentionText: nil,
                isBusy: false,
                attentionSource: nil
            ),
            right: .split(
                direction: .vertical,
                ratio: 0.61,
                left: .leaf(
                    sessionName: "top-pane",
                    title: "tests",
                    attentionText: nil,
                    isBusy: true,
                    attentionSource: nil
                ),
                right: .leaf(
                    sessionName: "bottom-pane",
                    title: "agent",
                    attentionText: "Claude needs input",
                    isBusy: false,
                    attentionSource: .agentStop,
                    attentionTimestamp: paneAttentionTimestamp
                )
            )
        )
        let direct = worktree(
            path: "/repos/one/.worktrees/feature",
            repositoryID: "/repos/one",
            layout: directLayout,
            attentionText: "Claude needs input",
            attentionSource: .agentStop,
            attentionTimestamp: worktreeAttentionTimestamp,
            origin: WorktreeOrigin(
                deviceID: remote.id,
                deviceLabel: remote.label,
                relayDepth: 0
            )
        )
        let alreadyRelayed = worktree(
            path: "relay-worktree-from-elsewhere",
            repositoryID: "relay-repository-from-elsewhere",
            layout: directLayout,
            origin: WorktreeOrigin(
                deviceID: RemoteDeviceID(value: "third-mac"),
                deviceLabel: "Third Mac",
                relayDepth: 1
            )
        )

        let promoted = router.promotedWorktrees(
            snapshots: [identity: [direct, alreadyRelayed]],
            remoteMacs: [remote]
        )

        let row = try #require(promoted.first)
        #expect(promoted.count == 1)
        #expect(row.path.hasPrefix("relay-worktree-"))
        #expect(row.repositoryID?.hasPrefix("relay-repository-") == true)
        #expect(row.route?.worktreeID == row.path)
        #expect(row.route?.repositoryID == row.repositoryID)
        #expect(row.origin?.relayDepth == 1)
        #expect(row.attentionSource == .agentStop)
        #expect(row.attentionTimestamp == worktreeAttentionTimestamp)
        #expect(row.layout?.leaves.map(\.title) == ["editor", "tests", "agent"])
        #expect(row.layout?.leaves.last?.attentionTimestamp == paneAttentionTimestamp)

        guard case let .split(direction, ratio, _, right)? = row.layout else {
            Issue.record("expected the outer split to be preserved")
            return
        }
        #expect(direction == .horizontal)
        #expect(ratio == 0.37)
        guard case let .split(nestedDirection, nestedRatio, _, _) = right else {
            Issue.record("expected the nested split to be preserved")
            return
        }
        #expect(nestedDirection == .vertical)
        #expect(nestedRatio == 0.61)

        let paneAliases = try #require(row.layout?.leaves)
        #expect(paneAliases.allSatisfy {
            $0.sessionName.hasPrefix("relay-pane-")
        })
        #expect(
            router.resolvePane(paneAliases[0].sessionName)
                == RelayedPaneTarget(
                    identity: identity,
                    worktreePath: direct.path,
                    sessionName: "left-pane"
                )
        )
        #expect(
            router.resolveWorktree(row.path)
                == RelayedWorktreeTarget(
                    identity: identity,
                    path: direct.path
                )
        )
    }

    @Test("""
    @spec REMOTE-13.2: When GrafttyMobile connects to a Mac that has a live \
    direct Remote Mac connection, the application shall expose that Remote \
    Mac's repositories and worktrees as depth-one rows whose repository \
    aliases match across listing and creation routes.
    """)
    func repositoryAndWorktreeAliasesMatch() throws {
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        let router = RemoteWorktreeRelayRouter()
        let row = worktree(
            path: "/repos/one/.worktrees/feature",
            repositoryID: "/repos/one",
            layout: nil,
            origin: nil
        )
        let promotedWorktree = try #require(
            router.promotedWorktrees(
                snapshots: [identity: [row]],
                remoteMacs: [remote]
            ).first
        )
        var repository = RemoteRepositoryInfo(
            id: "/repos/one",
            displayName: "one",
            origin: nil,
            defaultBranchStatus: nil,
            branches: [
                .init(
                    name: "feature",
                    source: .local,
                    lastCommitDate: Date(timeIntervalSince1970: 1),
                    mountedWorktreeID:
                        "/repos/one/.worktrees/feature",
                    pullRequest: nil
                ),
            ]
        )
        repository.reservedWorktreeNames = ["feature", "parser-cache"]
        let promotedRepository = try #require(
            router.promotedRepositories(
                [repository],
                from: remote
            ).first
        )

        #expect(promotedRepository.reservedWorktreeNames == repository.reservedWorktreeNames)
        #expect(promotedWorktree.repositoryID == promotedRepository.id)
        #expect(promotedWorktree.route?.repositoryID == promotedRepository.id)
        #expect(
            router.resolveRepository(promotedRepository.id)
                == RelayedRepositoryTarget(
                    identity: identity,
                    repositoryID: repository.id
                )
        )
        let mountedID = try #require(
            promotedRepository.branches.first?.mountedWorktreeID
        )
        #expect(mountedID.hasPrefix("relay-worktree-"))
        #expect(!mountedID.contains("/repos/"))
        #expect(
            router.resolveWorktree(mountedID)
                == RelayedWorktreeTarget(
                    identity: identity,
                    path: "/repos/one/.worktrees/feature"
                )
        )
    }

    @Test
    func newlyCreatedAliasesSurviveOneStaleSnapshot() throws {
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        let router = RemoteWorktreeRelayRouter()
        let created = router.registerCreatedWorktree(
            identity: identity,
            path: "/repos/one/.worktrees/new-feature",
            paneSessionName: "new-feature-pane"
        )

        _ = router.promotedWorktrees(
            snapshots: [identity: []],
            remoteMacs: [remote]
        )

        #expect(
            router.resolveWorktree(created.worktreeID)?.path
                == "/repos/one/.worktrees/new-feature"
        )
        #expect(
            router.resolvePane(created.paneID)?.sessionName
                == "new-feature-pane"
        )
    }

    @Test
    func repositoryRefreshRemovesObsoleteMountedWorktreeRoute() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        let mountedPath = "/repos/one/.worktrees/feature"
        let repository = RemoteRepositoryInfo(
            id: "/repos/one",
            displayName: "one",
            origin: nil,
            defaultBranchStatus: nil,
            branches: [
                .init(
                    name: "feature",
                    source: .local,
                    lastCommitDate: Date(timeIntervalSince1970: 1),
                    mountedWorktreeID: mountedPath,
                    pullRequest: nil
                ),
            ]
        )
        let promoted = try #require(
            router.promotedRepositories([repository], from: remote).first
        )
        let mountedAlias = try #require(
            promoted.branches.first?.mountedWorktreeID
        )
        #expect(router.resolveWorktree(mountedAlias)?.path == mountedPath)

        _ = router.promotedRepositories(
            [
                RemoteRepositoryInfo(
                    id: repository.id,
                    displayName: repository.displayName,
                    origin: nil,
                    defaultBranchStatus: nil,
                    branches: []
                ),
            ],
            from: remote
        )

        #expect(router.resolveWorktree(mountedAlias) == nil)
    }

    @Test("@spec REMOTE-13.99: When a relaying Mac promotes a downstream repository for Add Worktree, the application shall preserve its default agent provider and installed agent list without exposing direct-only runner setup capabilities.")
    func promotedRepositoryPreservesAgentMetadataWithoutDirectRunnerFlags() throws {
        let remote = try makeRemoteMac()
        let router = RemoteWorktreeRelayRouter()
        var repository = RemoteRepositoryInfo(
            id: "/repos/one",
            displayName: "one",
            origin: nil,
            defaultBranchStatus: nil,
            branches: []
        )
        repository.defaultAgentProvider = .codex
        repository.installedAgents = ["codex", "claude", "antigravity"]
        repository.supportsRunnerEnvironment = true
        repository.supportsRunnerClaudeProfile = true

        let promoted = try #require(
            router.promotedRepositories([repository], from: remote).first
        )
        #expect(promoted.defaultAgentProvider == .codex)
        #expect(promoted.installedAgents == ["codex", "claude", "antigravity"])
        #expect(promoted.supportsRunnerEnvironment == nil)
        #expect(promoted.supportsRunnerClaudeProfile == false)
    }

    @Test("""
    @spec REMOTE-13.19: When the device controlling a relayed terminal \
    reports its size, the application shall request automatic control from \
    the pane's own host and apply that size once granted, without overriding \
    another device's explicit takeover there; input shall claim ownership when needed, \
    ownership loss shall permit a later reclaim, and the downstream owner's \
    authoritative grid shall be reported back through the outer session.
    """)
    func relayedTerminalMirrorsOwnershipAndAuthoritativeGrid() async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        let sizes = LockedRelaySizes()
        stream.onPTYSize = { sizes.append(cols: $0, rows: $1) }

        try await waitUntil { client.helloClientID() != nil }
        #expect(client.helloRoles == [.preview])
        let owningMac = DisplayClientID("owning-mac")
        client.deliver(.text(try ownershipFrame(
            owner: owningMac,
            cols: 200,
            rows: 50,
            epoch: 1
        )))
        try await waitUntil { sizes.values().count == 1 }

        // The size asks for automatic control, never an explicit takeover.
        // Until that is granted the outer session keeps the owner's grid.
        await stream.resize(cols: 80, rows: 24)
        try await waitUntil { sizes.values().count == 2 }
        #expect(sizes.values() == [
            RelaySize(cols: 200, rows: 50),
            RelaySize(cols: 200, rows: 50),
        ])
        #expect(client.takeControls().isEmpty)
        #expect(client.ownerResizes().isEmpty)
        #expect(client.helloRoles == [.preview, .interactive])
        // A host that keeps control is asked once, not on every resize.
        await stream.resize(cols: 80, rows: 24)
        #expect(client.helloRoles == [.preview, .interactive])
        try await waitUntil { sizes.values().count == 3 }

        try await stream.send(Data("first".utf8))
        try await waitUntil { client.takeControls().count == 1 }
        let relayID = try #require(client.takeControls().first?.clientID)
        client.deliver(.text(try ownershipFrame(
            owner: relayID,
            cols: 80,
            rows: 24,
            epoch: 2
        )))
        try await waitUntil { sizes.values().count == 4 }

        await stream.resize(cols: 100, rows: 30)
        try await waitUntil { client.ownerResizes().last?.cols == 100 }
        #expect(client.ownerResizes().allSatisfy { $0.epoch == 2 })

        client.deliver(.text(try ownershipFrame(
            owner: owningMac,
            cols: 200,
            rows: 50,
            epoch: 3
        )))
        try await waitUntil { sizes.values().count == 5 }
        try await stream.send(Data("second".utf8))
        try await waitUntil { client.takeControls().count == 2 }

        await stream.close()
    }

    @Test("A relayed terminal opened at another size reaches the opening device's size without any input", arguments: [false, true])
    func openingARelayedTerminalAppliesItsSizeWithoutInput(sizedBeforeOwnershipIsKnown: Bool) async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        let homeMac = try ownershipFrame(owner: DisplayClientID("home-mac"), cols: 133, rows: 78, epoch: 1)
        let sizes = LockedRelaySizes()
        stream.onPTYSize = { sizes.append(cols: $0, rows: $1) }
        try await waitUntil { client.helloClientID() != nil }
        if !sizedBeforeOwnershipIsKnown {
            client.deliver(.text(homeMac))
            try await waitUntil { sizes.values().count == 1 }
        }
        await stream.resize(cols: 131, rows: 48)
        if sizedBeforeOwnershipIsKnown { client.deliver(.text(homeMac)) }
        #expect(client.helloRoles == [.preview, .interactive])

        // Granting control keeps the old grid until the new owner sizes it.
        let relay = try #require(client.helloClientID())
        client.deliver(.text(try ownershipFrame(owner: relay, cols: 133, rows: 78, epoch: 2)))
        try await waitUntil { client.ownerResizes().count == 1 }
        let resize = try #require(client.ownerResizes().first)
        #expect(resize.cols == 131 && resize.rows == 48 && resize.epoch == 2)
        #expect(client.takeControls().isEmpty)

        // The confirmation must not start another resize.
        client.deliver(.text(try ownershipFrame(owner: relay, cols: 131, rows: 48, epoch: 2)))
        try await waitUntil { sizes.values().last == RelaySize(cols: 131, rows: 48) }
        #expect(client.ownerResizes().count == 1)
        await stream.close()
    }

    @Test("A relayed terminal that never had an owner is still resized when control is granted at the requested size")
    func neverOwnedRelayedTerminalIsResizedOnGrant() async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        client.deliver(.text(WebControlEnvelope.grid(cols: 133, rows: 78).encoded()))
        await stream.resize(cols: 131, rows: 48)
        // The home host records the hello's size as the display grid, but its
        // terminal is still 133x78 until an owner resize arrives.
        let relay = try #require(client.helloClientID())
        client.deliver(.text(try ownershipFrame(owner: relay, cols: 131, rows: 48, epoch: 1)))
        try await waitUntil { client.ownerResizes().count == 1 }
        #expect(client.ownerResizes().first?.cols == 131 && client.ownerResizes().first?.rows == 48)
        await stream.close()
    }

    @Test("A relay that misses a loss of control still applies its size when the next snapshot grants control again")
    func relayAppliesItsSizeAfterAMissedLossOfControl() async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        await stream.resize(cols: 131, rows: 48)
        let relay = try #require(client.helloClientID())
        client.deliver(.text(try ownershipFrame(owner: relay, cols: 133, rows: 78, epoch: 2)))
        try await waitUntil { client.ownerResizes().count == 1 }

        // The home Mac led epoch 3, and its snapshot arrives late or never.
        client.deliver(.text(try ownershipFrame(owner: relay, cols: 133, rows: 78, epoch: 4)))
        try await waitUntil { client.ownerResizes().count == 2 }
        let resize = try #require(client.ownerResizes().last)
        #expect(resize.cols == 131 && resize.rows == 48 && resize.epoch == 4)
        await stream.close()
    }

    @Test("A device that returns to a parked relayed terminal regains control from the home Mac")
    func returningToAParkedRelayRegainsControl() async throws {
        let store = SessionDisplayOwnershipStore()
        let client = RelayWebSocketClient()
        client.connect(to: store)
        let phoneGrid = try DisplayGrid(cols: 131, rows: 48)
        let macGrid = try DisplayGrid(cols: 133, rows: 78)
        let mac = DisplayClientID("home-mac")
        let showMac = { (visible: Bool) in
            _ = store.attachClient(sessionName: "session", clientID: mac, kind: .mac,
                                   role: .interactive, visible: visible, grid: macGrid)
        }
        showMac(true)
        let stream = RelayedTerminalByteStream(client: client)
        await stream.resize(cols: 131, rows: 48)
        try await waitUntil { store.snapshot(sessionName: "session").grid == phoneGrid }

        // The phone leaves, and the pane is shown again on its own Mac.
        await stream.forwardPause()
        showMac(false)
        showMac(true)
        let led = store.snapshot(sessionName: "session")
        #expect(led.ownerClientID == mac)
        #expect(store.ownerResize(sessionName: "session", clientID: mac, epoch: led.epoch, grid: macGrid).accepted)

        // What TerminalSessionHandler sends when it reclaims a parked relay.
        await stream.forwardVisibility(.hidden)
        await stream.forwardResume(incarnation: 1, mutationEpoch: 0, lastSeq: 0)
        await stream.forwardVisibility(.visible)
        await stream.resize(cols: 131, rows: 48)
        try await waitUntil { store.snapshot(sessionName: "session").grid == phoneGrid }
        #expect(store.snapshot(sessionName: "session").ownerClientID != mac)
        await stream.close()
    }

    @Test("Immediate relay input waits for the passive hello before taking control")
    func relayFirstInputOrdersHello() async throws {
        let client = RelayWebSocketClient()
        let stream = RelayedTerminalByteStream(client: client)
        try await stream.send(Data("first".utf8))
        #expect(client.helloRoles == [.preview, .interactive])
        #expect(client.takeControls().count == 1)
        #expect(client.declaredLinks == 0)
        await stream.close()
    }

    @Test("RelayedTerminalByteStream skips redundant hello and uses supplied displayClientID when hello was bundled")
    func relayedStreamUsesBundledDisplayClientIDAndSkipsHello() async throws {
        let client = RelayWebSocketClient()
        client.didBundleHello = true
        client.supportsPagedHistory = true
        let bundledID = DisplayClientID("bundled-relay-mac")
        let stream = try RelayedPagedTerminalStream(
            client: client,
            displayClientID: bundledID,
            initialGrid: try DisplayGrid(cols: 120, rows: 40),
            initialVisibility: .hidden
        )
        defer { Task { await stream.close() } }

        // Deliver ownership matching the bundled displayClientID — relay must recognize itself as owner.
        client.deliver(.text(try ownershipFrame(owner: bundledID, cols: 120, rows: 40, epoch: 1)))
        try await Task.sleep(for: .milliseconds(25))
        #expect(client.helloClientID() == nil, "Bundled hello must not send a second hello frame")

        await stream.resize(cols: 132, rows: 44)
        try await waitUntil { client.ownerResizes().count == 1 }
        #expect(client.ownerResizes().first?.epoch == 1)
        #expect(client.takeControls().isEmpty)
    }

    @Test("RelayedPagedEventBuffer circular buffer preserves FIFO order and output batching across wrap-around")
    func circularRelayBufferPreservesOrderAcrossWrapAround() async {
        let buffer = RelayedPagedEventBuffer()
        // Exercise multiple wrap-arounds across the 256-slot limit.
        for round in 0..<20 {
            let base = round * 30
            for i in 0..<30 {
                let grid = PagedTerminalEvent.grid(cols: UInt16(80 + (base + i) % 100), rows: UInt16(24 + i % 10))
                #expect(buffer.enqueue(grid) == .accepted)
            }
            for i in 0..<30 {
                let expected = PagedTerminalEvent.grid(cols: UInt16(80 + (base + i) % 100), rows: UInt16(24 + i % 10))
                #expect(await buffer.next() == expected)
            }
        }
        // Verify tail output batching works when tail wraps around index 0.
        for i in 0..<20 {
            #expect(buffer.enqueue(.grid(cols: UInt16(80 + i), rows: 24)) == .accepted)
        }
        for i in 0..<15 {
            #expect(await buffer.next() == .grid(cols: UInt16(80 + i), rows: 24))
        }
        // Fill past initial capacity boundary with output frames that coalesce at tail.
        for _ in 0..<5 {
            #expect(buffer.enqueue(.output(Data("x".utf8))) == .accepted)
        }
        for i in 15..<20 {
            #expect(await buffer.next() == .grid(cols: UInt16(80 + i), rows: 24))
        }
        #expect(await buffer.next() == .output(Data("xxxxx".utf8)))
        buffer.finish()
        #expect(await buffer.next() == nil)
    }

    @Test("@spec REMOTE-13.100: When a Mac relays a terminal from another host, it shall attach there as itself without declaring that it opens links, bundling its hello, visibility and resume cursor into the attach.")
    func openRelayedPagedTerminalBundlesAttachOptions() async throws {
        let remote = try makeRemoteMac()
        let identity = RemoteMacIdentity(remote)
        let host = RecordingRelayHostLink()
        let registry = RemoteMacConnectionRegistry(factory: { mac, id in
            RemoteMacConnectionRegistry.Entry(
                id: UUID(), identity: id, remoteMac: mac, createdAt: Date(),
                connection: host, paneEnvironment: .empty
            )
        })
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RemoteMacStore(storeURL: dir.appendingPathComponent("remote-macs.json"))
        try store.add(remote)
        let model = RemoteMacsModel(store: store, connectionRegistry: registry)
        let ownership = SessionDisplayOwnershipStore()
        model.relayOwnershipStore = ownership
        await model.loadSavedRemotes()
        let row = worktree(
            path: "/repo/wt",
            repositoryID: "/repo",
            layout: .leaf(sessionName: "downstream-pane", title: "sh", attentionText: nil, isBusy: false, attentionSource: nil),
            origin: nil
        )
        registry.onPaneSnapshot(identity, [row])
        let promoted = model.promotedWorktreesForRelay()
        let alias = try #require(promoted.first?.layout?.leaves.first?.sessionName)

        let grid = try DisplayGrid(cols: 120, rows: 40)
        ownership.register(sessionName: "sibling", worktreePath: try #require(promoted.first?.path))
        _ = ownership.attachClient(sessionName: "sibling", clientID: .init("phone"), kind: .ios,
                                   role: .interactive, visible: true, grid: grid, identity: "phone")
        _ = ownership.claimOwner(sessionName: "sibling", clientID: .init("phone"), kind: .ios, grid: grid)
        let resume = TerminalResumeCursor(incarnation: 5, mutationEpoch: 2, lastSeq: 300)
        let stream = try await model.openRelayedPagedTerminal(
            alias: alias,
            initialGrid: grid,
            visibility: .hidden,
            resume: resume
        )
        let recorded = try #require(await host.lastOpen)
        #expect(ownership.requiresLocalTakeover(sessionName: alias))
        #expect(recorded.sessionName == "downstream-pane")
        #expect(recorded.preferPaged == true)
        #expect(recorded.initialGrid == grid)
        #expect(recorded.hello?.kind == .mac)
        #expect(recorded.hello?.role == .preview)
        #expect(recorded.hello?.opensLinks == nil)
        #expect(recorded.hello?.visible == false)
        #expect(recorded.hello?.cols == 120 && recorded.hello?.rows == 40)
        #expect(recorded.visibility == .hidden)
        #expect(recorded.resume == resume)
        #expect(recorded.passThroughBinaryPaging == true)
        await stream.close()
    }

    private func makeRemoteMac() throws -> RemoteMac {
        RemoteMac(
            id: RemoteDeviceID(value: "studio-mac"),
            label: "Studio Mac",
            fingerprint: try RemoteIdentityFingerprint(
                rawBytes: Data(repeating: 0x41, count: 32)
            )
        )
    }

    private func worktree(
        path: String,
        repositoryID: String,
        layout: PaneLayoutNode?,
        attentionText: String? = nil,
        attentionSource: AttentionSource? = nil,
        attentionTimestamp: Date? = nil,
        origin: WorktreeOrigin?
    ) -> WorktreePanes {
        WorktreePanes(
            path: path,
            displayName: "feature",
            repoDisplayName: "one",
            repositoryID: repositoryID,
            displayBranch: "feature",
            state: .running,
            isMainCheckout: false,
            prBadge: nil,
            stats: nil,
            attentionText: attentionText,
            attentionSource: attentionSource,
            attentionTimestamp: attentionTimestamp,
            layout: layout,
            origin: origin
        )
    }
}

private struct RelaySize: Equatable {
    let cols: UInt16
    let rows: UInt16
}

private final class LockedRelaySizes: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [RelaySize] = []

    func append(cols: UInt16, rows: UInt16) {
        lock.withLock {
            storage.append(RelaySize(cols: cols, rows: rows))
        }
    }

    func values() -> [RelaySize] {
        lock.withLock { storage }
    }
}

private struct RelayTakeControl {
    let clientID: DisplayClientID
}

private struct RelayOwnerResize {
    let epoch: UInt64
    let cols: Int
    let rows: Int
}

private final class RelayWebSocketClient:
    WebSocketClient,
    @unchecked Sendable {
    let supportsWebControlTextFrames = true
    var supportsPagedHistory = false
    var didBundleHello = false
    private let lock = NSLock()
    private var frames: [Result<WebSocketFrame, Error>] = []
    private var receiveWaiters:
        [CheckedContinuation<WebSocketFrame, Error>] = []
    private var helloID: DisplayClientID?
    private var roles: [DisplayClientRole] = []
    private var linkDeclarations = 0
    var declaredLinks: Int { lock.withLock { linkDeclarations } }
    var helloRoles: [DisplayClientRole] { lock.withLock { roles } }
    private var recordedTakeControls: [RelayTakeControl] = []
    private var recordedOwnerResizes: [RelayOwnerResize] = []
    private var sent: [WebSocketFrame] = []
    private var receivedEnd = false
    var didReceiveEnd: Bool { lock.withLock { receivedEnd } }
    private var closed = false
    var didClose: Bool { lock.withLock { closed } }
    private var home: TerminalAttachCoordinator?

    /// Answers this client's control messages with the real ownership rules.
    func connect(to store: SessionDisplayOwnershipStore) {
        home = TerminalAttachCoordinator(
            sessionName: "session", clientID: DisplayClientID("ssh-relay"), defaultKind: .mac,
            ownerIdentity: "ssh-device:relay", ownershipStore: store,
            broadcaster: DisplayOwnershipBroadcaster(store: store),
            sendText: { [weak self] in self?.deliver(.text($0)) }, resize: { _ in }, write: { _ in }
        )
    }

    func sendVisibility(_ visibility: TerminalVisibility) async { home?.handleControl(.visibility(visibility)) }
    func sendPause() async { home?.handleControl(.pause) }
    var pendingFrameCount: Int { lock.withLock { frames.count } }

    func send(_ frame: WebSocketFrame) async throws { lock.withLock { sent.append(frame) } }
    func sentFrames() -> [WebSocketFrame] { lock.withLock { sent } }

    func receive() async throws -> WebSocketFrame {
        try await withCheckedThrowingContinuation { continuation in
            let frame = lock.withLock { () -> Result<WebSocketFrame, Error>? in
                guard frames.isEmpty else { return frames.removeFirst() }
                receiveWaiters.append(continuation)
                return nil
            }
            if let frame {
                if case .failure = frame { lock.withLock { receivedEnd = true } }
                continuation.resume(with: frame)
            }
        }
    }

    func close() {
        let waiters = lock.withLock {
            closed = true
            let waiters = receiveWaiters
            receiveWaiters.removeAll()
            return waiters
        }
        waiters.forEach { $0.resume(throwing: CancellationError()) }
    }

    func sendHello(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        role: DisplayClientRole,
        visible: Bool,
        cols: Int,
        rows: Int
    ) async {
        lock.withLock { helloID = clientID; roles.append(role) }
        home?.handleControl(.hello(clientID: clientID, kind: kind, role: role, visible: visible,
                                   cols: UInt16(cols), rows: UInt16(rows)))
    }

    func sendHello(
        clientID: DisplayClientID, kind: DisplayClientKind, role: DisplayClientRole,
        visible: Bool, cols: Int, rows: Int, opensLinks: Bool
    ) async {
        if opensLinks { lock.withLock { linkDeclarations += 1 } }
        await sendHello(clientID: clientID, kind: kind, role: role, visible: visible, cols: cols, rows: rows)
    }

    func takeControl(
        clientID: DisplayClientID,
        kind: DisplayClientKind,
        cols: Int,
        rows: Int
    ) async {
        lock.withLock {
            recordedTakeControls.append(
                RelayTakeControl(clientID: clientID)
            )
        }
    }

    func ownerResize(
        clientID: DisplayClientID,
        epoch: UInt64,
        cols: Int,
        rows: Int
    ) async {
        lock.withLock {
            recordedOwnerResizes.append(RelayOwnerResize(epoch: epoch, cols: cols, rows: rows))
        }
        home?.handleControl(.ownerResize(clientID: clientID, epoch: epoch, cols: UInt16(cols), rows: UInt16(rows)))
    }

    func deliver(_ frame: WebSocketFrame) { deliverResult(.success(frame)) }
    func deliverEnd(status: Int) { deliverResult(.failure(TerminalSessionClient.ClientError.sessionEnded(exitStatus: status))) }

    private func deliverResult(_ frame: Result<WebSocketFrame, Error>) {
        let waiter = lock.withLock {
            guard !receiveWaiters.isEmpty else {
                frames.append(frame)
                return Optional<
                    CheckedContinuation<WebSocketFrame, Error>
                >.none
            }
            return receiveWaiters.removeFirst()
        }
        if let waiter {
            if case .failure = frame { lock.withLock { receivedEnd = true } }
            waiter.resume(with: frame)
        }
    }

    func helloClientID() -> DisplayClientID? {
        lock.withLock { helloID }
    }

    func takeControls() -> [RelayTakeControl] {
        lock.withLock { recordedTakeControls }
    }

    func ownerResizes() -> [RelayOwnerResize] {
        lock.withLock { recordedOwnerResizes }
    }
}

private func ownershipFrame(
    owner: DisplayClientID,
    cols: UInt16,
    rows: UInt16,
    epoch: UInt64
) throws -> String {
    WebControlEnvelope.ownership(
        try DisplayOwnershipSnapshot(
            sessionName: "session",
            ownerClientID: owner,
            ownerKind: .mac,
            grid: DisplayGrid(cols: cols, rows: rows),
            epoch: epoch,
            revision: epoch
        )
    ).encoded()
}

private func waitUntil(
    _ condition: @escaping @Sendable () -> Bool
) async throws {
    for _ in 0..<200 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw RelayWaitTimeout()
}

private struct RelayWaitTimeout: Error {}

private actor RecordingRelayHostLink: RemoteHostLinkFake {
    struct RecordedOpen: Sendable {
        let sessionName: String
        let preferPaged: Bool
        let initialGrid: DisplayGrid?
        let hello: TerminalAttachHello?
        let visibility: TerminalVisibility?
        let resume: TerminalResumeCursor?
        let passThroughBinaryPaging: Bool
    }
    var state: RemoteHostConnectionState { .connected }
    func setOnStateChange(_ handler: (@Sendable (RemoteHostConnectionState) -> Void)?) {}
    func makePanesStateDriver(originAware _: Bool) -> any PanesStateSubscriptionDriver {
        fatalError("unused")
    }
    func makePaneControlDriver() async throws -> any PaneControlChannelDriver {
        throw RemoteHostLinkChannelUnavailable()
    }
    private(set) var lastOpen: RecordedOpen?
    func openTerminalClient(sessionName: String, preferPaged: Bool) -> any WebSocketClient & Sendable {
        openTerminalClient(
            sessionName: sessionName, preferPaged: preferPaged, initialGrid: nil,
            hello: nil, visibility: nil, resume: nil, passThroughBinaryPaging: false
        )
    }
    func openTerminalClient(
        sessionName: String,
        preferPaged: Bool,
        initialGrid: DisplayGrid?,
        hello: TerminalAttachHello?,
        visibility: TerminalVisibility?,
        resume: TerminalResumeCursor?,
        passThroughBinaryPaging: Bool
    ) -> any WebSocketClient & Sendable {
        lastOpen = RecordedOpen(
            sessionName: sessionName,
            preferPaged: preferPaged,
            initialGrid: initialGrid,
            hello: hello,
            visibility: visibility,
            resume: resume,
            passThroughBinaryPaging: passThroughBinaryPaging
        )
        let client = RelayWebSocketClient()
        client.supportsPagedHistory = true
        client.didBundleHello = (hello != nil)
        return client
    }
    func close() {}
}
