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
        tickContinuation.yield()
        let finalV2Z = await v2zIterator.next()
        let finalLegacy = await legacyIterator.next()
        if case .snapshot(let updatedV2Z, _) = finalV2Z {
            #expect(updatedV2Z.first?.displayBranch == "feat/optimized")
        } else {
            Issue.record("Expected final v2z frame to be a structural snapshot")
        }
        if case .snapshot(let updatedLegacy, _) = finalLegacy {
            #expect(updatedLegacy.first?.displayBranch == "feat/optimized")
        } else {
            Issue.record("Expected legacy viewer's second frame to be the structural snapshot (resource ticks throttled)")
        }
    }
}
