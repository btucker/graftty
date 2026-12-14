import Foundation
import GrafttyHostAgent
import GrafttyProtocol
import Testing
@testable import GrafttyRunner

@Suite("HeadlessPanesStateFeed")
struct HeadlessPanesStateFeedTests {
    @MainActor
    @Test("@spec REMOTE-36.5: While a headless runner samples hostResources periodically without worktree changes, HeadlessPanesStateFeed shall emit compact resource frames to v2z viewers and throttle full snapshots to legacy viewers rather than rebroadcasting the entire worktree list every tick.", .timeLimit(.minutes(1)))
    func emitsResourceFramesOnV2ZAndThrottlesLegacy() async throws {
        @MainActor final class State {
            var resourceTick: Double = 1_750_000_000
            var branch = "main"
        }
        let state = State()
        let rows: @Sendable (String) -> [WorktreePanes] = { b in
            (0..<10).map { i in
                WorktreePanes(
                    path: "/repo/wt-\(i)", displayName: "wt-\(i)", repoDisplayName: "repo",
                    displayBranch: b, state: .running, isMainCheckout: i == 0,
                    prBadge: nil, stats: nil, attentionText: nil, layout: nil
                )
            }
        }
        let (tickStream, tickContinuation) = AsyncStream<Void>.makeStream()
        let feed = HeadlessPanesStateFeed(
            pollInterval: .seconds(60),
            legacyResourceRefreshInterval: .seconds(60),
            ticks: { tickStream }
        ) {
            let sample = HostResourceSnapshot(
                sampledAt: state.resourceTick, cpuCount: 8, cpuUtilization: 0.25,
                diskPath: "/repo", activeWorktrees: 10
            )
            return .snapshot(rows(state.branch), sidebar: SidebarSnapshot(projects: [], hostResources: sample))
        }

        let (v2zStream, v2zContinuation) = AsyncStream<PanesStateMessage>.makeStream()
        let (legacyStream, legacyContinuation) = AsyncStream<PanesStateMessage>.makeStream()
        var v2zIterator = v2zStream.makeAsyncIterator()
        var legacyIterator = legacyStream.makeAsyncIterator()

        let v2zCancel = await feed.subscribe(supportsResourceFrames: true) { pub in
            v2zContinuation.yield(pub.message)
        }
        let legacyCancel = await feed.subscribe(supportsResourceFrames: false) { pub in
            legacyContinuation.yield(pub.message)
        }
        defer {
            tickContinuation.finish()
            v2zCancel.cancel()
            legacyCancel.cancel()
            v2zContinuation.finish()
            legacyContinuation.finish()
        }

        // Initial snapshots delivered immediately on subscribe.
        guard case .snapshot = await v2zIterator.next(),
              case .snapshot = await legacyIterator.next() else {
            Issue.record("Expected initial snapshots for both viewers")
            return
        }

        // Advance resource timestamp twice without changing worktrees.
        state.resourceTick += 5
        tickContinuation.yield()
        let res1 = await v2zIterator.next()
        guard case .resources(let sample1) = res1 else {
            Issue.record("Expected first compact .resources frame on v2z, got \(String(describing: res1))")
            return
        }
        #expect(sample1.sampledAt == 1_750_000_005)

        state.resourceTick += 5
        tickContinuation.yield()
        let res2 = await v2zIterator.next()
        guard case .resources(let sample2) = res2 else {
            Issue.record("Expected second compact .resources frame on v2z, got \(String(describing: res2))")
            return
        }
        #expect(sample2.sampledAt == 1_750_000_010)

        // Structural change (branch rename) broadcasts a full snapshot to BOTH viewers.
        // Because legacy received NO resource-only snapshots during the 60s throttle window,
        // its very next message MUST be this structural snapshot!
        state.branch = "feat/optimized"
        // The new viewer needs a fresh sample. Its initial snapshot must
        // not consume the branch update owed to the two existing viewers.
        let joining = await feed.subscribe(supportsResourceFrames: true) { _ in }
        defer { joining.cancel() }
        tickContinuation.yield()
        let finalV2Z = await v2zIterator.next()
        let finalLegacy = await legacyIterator.next()
        if case .snapshot(let updatedV2Z, _, _) = finalV2Z {
            #expect(updatedV2Z.first?.displayBranch == "feat/optimized")
        } else {
            Issue.record("Expected final v2z frame to be a structural snapshot")
        }
        if case .snapshot(let updatedLegacy, _, _) = finalLegacy {
            #expect(updatedLegacy.first?.displayBranch == "feat/optimized")
        } else {
            Issue.record("Expected legacy viewer's second frame to be the structural snapshot (resource ticks throttled)")
        }
    }

    @MainActor
    @Test("@spec REMOTE-37.5: While a headless runner serves panes-state-v3 viewers, HeadlessPanesStateFeed shall emit hot-projected snapshots, single-worktree delta frames on localized changes, 0-worktree deltas on matching revision resume, and resyncRequired followed by a full snapshot on unknown revisions.", .timeLimit(.minutes(1)))
    func v3DeltasResumeAndResync() async throws {
        @MainActor final class State {
            var title0 = "shell"
            var resourceTick: Double = 1_750_000_000
        }
        let state = State()
        let makeRows: @Sendable (String) -> [WorktreePanes] = { title0 in
            (0..<4).map { i in
                var history = WorktreeHistory(origin: .init(date: Date(timeIntervalSince1970: 1_750_000_000), source: .user))
                history.record(.init(id: "r-\(i)", text: "Cold response \(i)", at: Date(timeIntervalSince1970: 1_750_000_010), runtime: "codex", isFinal: true))
                let meta = SidebarWorktreeMetadata(id: "linux:repo:/repo/wt-\(i)", projectID: "linux:repo", history: history)
                return WorktreePanes(
                    path: "/repo/wt-\(i)", displayName: "wt-\(i)", repoDisplayName: "repo",
                    displayBranch: "branch-\(i)", state: .running, isMainCheckout: i == 0,
                    prBadge: nil, stats: nil, attentionText: nil,
                    layout: .leaf(sessionName: "s-\(i)", title: i == 0 ? title0 : "idle", attentionText: nil, isBusy: false, attentionSource: nil),
                    sidebar: meta
                )
            }
        }
        let (tickStream, tickContinuation) = AsyncStream<Void>.makeStream()
        let feed = HeadlessPanesStateFeed(
            localDeviceID: RemoteDeviceID(value: "linux-1"),
            pollInterval: .seconds(60),
            ticks: { tickStream }
        ) {
            let sample = HostResourceSnapshot(sampledAt: state.resourceTick, cpuCount: 4, cpuUtilization: 0.2, diskPath: "/repo", activeWorktrees: 4)
            return .snapshot(makeRows(state.title0), sidebar: SidebarSnapshot(projects: [], hostResources: sample))
        }

        let (v3Stream, v3Cont) = AsyncStream<PanesStateMessage>.makeStream()
        var v3Iter = v3Stream.makeAsyncIterator()
        let handle = await feed.subscribeV3(.init(lastRevision: nil, directDeviceIDs: [])) { pub in
            v3Cont.yield(pub.message)
        }
        defer {
            tickContinuation.finish()
            handle.cancel()
            v3Cont.finish()
        }

        // 1. Initial snapshot is hot-projected (history stripped, detailRevision set).
        let first = await v3Iter.next()
        guard case .snapshot(let initialRows, _, let initialRev?) = first else {
            Issue.record("Expected initial v3 snapshot with revision, got \(String(describing: first))")
            return
        }
        #expect(initialRows.count == 4)
        #expect(initialRows.allSatisfy { $0.sidebar?.history == nil && $0.sidebar?.detailRevision != nil })

        // 2. Resource-only tick emits compact .resources frame.
        state.resourceTick += 5
        tickContinuation.yield()
        let resMsg = await v3Iter.next()
        guard case .resources(let sample) = resMsg else {
            Issue.record("Expected .resources frame, got \(String(describing: resMsg))")
            return
        }
        #expect(sample.sampledAt == 1_750_000_005)

        // 3. Single-pane title tick emits a 1-worktree .delta frame.
        state.title0 = "swift build"
        tickContinuation.yield()
        let deltaMsg = await v3Iter.next()
        guard case let .delta(baseRev, newRev, upserted, removed, sidebar, _) = deltaMsg else {
            Issue.record("Expected .delta frame, got \(String(describing: deltaMsg))")
            return
        }
        #expect(baseRev == initialRev)
        #expect(newRev != initialRev)
        #expect(upserted.map(\.path) == ["/repo/wt-0"])
        #expect(removed.isEmpty)
        #expect(sidebar == nil)

        // 4. Reconnect with matching lastRevision gets 0-worktree .delta.
        let (resumeStream, resumeCont) = AsyncStream<PanesStateMessage>.makeStream()
        var resumeIter = resumeStream.makeAsyncIterator()
        let resumeHandle = await feed.subscribeV3(.init(lastRevision: newRev, directDeviceIDs: [])) { pub in
            resumeCont.yield(pub.message)
        }
        defer { resumeHandle.cancel(); resumeCont.finish() }
        let resumeMsg = await resumeIter.next()
        guard case let .delta(rBase, rNew, rUpserted, rRemoved, _, _) = resumeMsg else {
            Issue.record("Expected 0-worktree resume .delta, got \(String(describing: resumeMsg))")
            return
        }
        #expect(rBase == newRev && rNew == newRev)
        #expect(rUpserted.isEmpty && rRemoved.isEmpty)

        // 5. Reconnect with unknown lastRevision gets .resyncRequired + .snapshot.
        let (resyncStream, resyncCont) = AsyncStream<PanesStateMessage>.makeStream()
        var resyncIter = resyncStream.makeAsyncIterator()
        let resyncHandle = await feed.subscribeV3(.init(lastRevision: "v3-stale-unknown", directDeviceIDs: [])) { pub in
            resyncCont.yield(pub.message)
        }
        defer { resyncHandle.cancel(); resyncCont.finish() }
        #expect(await resyncIter.next() == .resyncRequired)
        guard case .snapshot(let resyncRows, _, let resyncRev) = await resyncIter.next() else {
            Issue.record("Expected full snapshot after resyncRequired")
            return
        }
        #expect(resyncRows.count == 4)
        #expect(resyncRev == newRev)
    }

    @MainActor
    @Test("@spec REMOTE-36.26: When the headless runtime changes pane state, the feed shall coalesce a burst into one refresh for legacy and v3 viewers without waiting for a polling tick.", .timeLimit(.minutes(1)))
    func mutationRefreshesBothFeeds() async throws {
        @MainActor final class State {
            var name = "before"
            var reads = 0
            var afterRead: (() -> Void)?
        }
        let state = State()
        let feed = HeadlessPanesStateFeed(ticks: { AsyncStream { $0.finish() } }) {
            state.reads += 1
            defer { state.afterRead?() }
            return .snapshot([WorktreePanes(path: "/wt", displayName: state.name, repoDisplayName: "repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil,
                stats: nil, attentionText: nil, layout: nil)])
        }
        let (legacy, l) = AsyncStream<PanesStateMessage>.makeStream()
        let (v3, v) = AsyncStream<PanesStateMessage>.makeStream()
        let first = await feed.subscribe(supportsResourceFrames: false) { l.yield($0.message) }
        let second = await feed.subscribeV3(.init()) { v.yield($0.message) }
        defer { first.cancel(); second.cancel() }
        var left = legacy.makeAsyncIterator()
        var right = v3.makeAsyncIterator()
        _ = await left.next()
        _ = await right.next()
        let before = state.reads
        for index in 1...20 {
            state.name = "after-\(index)"
            feed.requestRefresh()
        }
        guard case .snapshot(let rows, _, _) = await left.next(),
              case .delta(_, _, let changes, _, _, _) = await right.next() else {
            Issue.record("No mutation update before the next poll")
            return
        }
        #expect(changes.first?.displayName == "after-20")
        #expect(rows == changes)
        #expect(state.reads == before + 1)

        // Another mutation occurs after the current snapshot has been
        // captured, before the producer is ready for a new pass.
        state.afterRead = { [weak feed, weak state] in
            guard let state else { return }
            state.afterRead = nil
            state.name = "during-publication"
            feed?.requestRefresh()
        }
        state.name = "before-publication"
        feed.requestRefresh()
        while let message = await left.next() {
            if case .snapshot(let rows, _, _) = message, rows.first?.displayName == "during-publication" {
                #expect(state.reads == before + 3)
                return
            }
        }
        Issue.record("A mutation during publication was lost")
    }

    @MainActor
    @Test("@spec REMOTE-36.30: When pane state changes during the first v3 subscription, the headless runner shall publish the change after the initial snapshot without waiting for a polling tick.", .timeLimit(.minutes(1)))
    func mutationDuringFirstV3Snapshot() async {
        @MainActor final class State {
            weak var feed: HeadlessPanesStateFeed?
            var first = true
        }
        let state = State()
        let feed = HeadlessPanesStateFeed(ticks: { AsyncStream { $0.finish() } }) {
            let name = state.first ? "before" : "after"
            if state.first {
                state.first = false
                state.feed?.requestRefresh()
            }
            return .snapshot([WorktreePanes(path: "/wt", displayName: name, repoDisplayName: "repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil,
                stats: nil, attentionText: nil, layout: nil)])
        }
        state.feed = feed
        let (messages, sender) = AsyncStream<PanesStateMessage>.makeStream()
        let handle = await feed.subscribeV3(.init()) { sender.yield($0.message) }
        defer { handle.cancel() }
        var iterator = messages.makeAsyncIterator()
        guard case .snapshot(let initial, _, _) = await iterator.next(),
              case .delta(_, _, let changes, _, _, _) = await iterator.next() else {
            Issue.record("Missing initial snapshot or follow-up delta")
            return
        }
        #expect(initial.first?.displayName == "before")
        #expect(changes.first?.displayName == "after")
    }
}
