import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

@Suite("WorktreeAskPendingTracker")
struct WorktreeAskPendingTrackerTests {
    private static func askRecap(_ question: String) -> AttentionRecap {
        AttentionRecap(title: "Work", completed: "Progress", next: "Wait", need: question)
    }

    private static func noticeRecap(_ notice: String) -> AttentionRecap {
        var recap = AttentionRecap(title: "Work", completed: "Done", next: "Review")
        recap.notice = notice
        return recap
    }

    @Test("""
    @spec TEAM-1.16: When a worktree has an unanswered agent ask that started after the tracker began observing, the application shall emit worktree_ask_pending at most once per occurrence after the debounce window elapses, and shall suppress emission for pre-launch asks or asks answered, dismissed, or resumed before the window expires.
    """)
    func debouncesOncePerOccurrenceAndSuppressesPreLaunchAndResolvedAsks() {
        var now = Date(timeIntervalSince1970: 1_000)
        let tracker = WorktreeAskPendingTracker(debounce: 300, now: { now })

        // Pre-launch stale ask (stoppedAt < launchedAt) is never emitted.
        let preLaunchStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSince1970: 500),
            recap: Self.askRecap("Old question from before launch?")
        )
        var preLaunchWorktree = WorktreeEntry(path: "/repo/.worktrees/old", branch: "old", state: .running)
        preLaunchWorktree.unseenAgentStop = preLaunchStop

        // Notice-only stop (no question) never fires worktree_ask_pending.
        var noticeWorktree = WorktreeEntry(path: "/repo/.worktrees/notice", branch: "notice", state: .running)
        noticeWorktree.unseenAgentStop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSince1970: 1_000),
            recap: Self.noticeRecap("Build finished")
        )

        // Fresh post-launch ask on alice.
        let aliceStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSince1970: 1_010),
            recap: Self.askRecap("Ship to prod?"),
            providerSessionKey: "claude:s1"
        )
        var aliceWorktree = WorktreeEntry(path: "/repo/.worktrees/alice", branch: "alice", state: .running)
        aliceWorktree.unseenAgentStop = aliceStop

        // Fresh post-launch ask on bob that will be answered/dismissed before debounce.
        var bobWorktree = WorktreeEntry(path: "/repo/.worktrees/bob", branch: "bob", state: .running)
        bobWorktree.unseenAgentStop = SidebarAgentStop(
            agentName: "Codex",
            stoppedAt: Date(timeIntervalSince1970: 1_010),
            recap: Self.askRecap("Use SQLite?"),
            providerSessionKey: "codex:s2"
        )

        // Fresh post-launch ask on carol whose agent resumes before debounce.
        var carolWorktree = WorktreeEntry(path: "/repo/.worktrees/carol", branch: "carol", state: .running)
        carolWorktree.unseenAgentStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSince1970: 1_010),
            recap: Self.askRecap("Confirm schema?"),
            providerSessionKey: "claude:s3"
        )

        func makeRepos() -> [RepoEntry] {
            [RepoEntry(path: "/repo", displayName: "repo", worktrees: [
                WorktreeEntry(path: "/repo", branch: "main", state: .running),
                preLaunchWorktree,
                noticeWorktree,
                aliceWorktree,
                bobWorktree,
                carolWorktree,
            ])]
        }

        // Before 5 minutes elapse, nothing fires.
        now = Date(timeIntervalSince1970: 1_309)
        #expect(tracker.poll(repos: makeRepos()).isEmpty)

        // Before debounce completes: bob is answered/dismissed; carol resumes.
        bobWorktree.unseenAgentStop = nil
        carolWorktree.agentProgressTimes["claude:s3"] = Date(timeIntervalSince1970: 1_200).timeIntervalSinceReferenceDate

        // At 1_010 + 300 = 1_310, only alice fires.
        now = Date(timeIntervalSince1970: 1_310)
        let firstFire = tracker.poll(repos: makeRepos())
        #expect(firstFire.count == 1)
        #expect(firstFire.first?.worktreePath == "/repo/.worktrees/alice")
        #expect(firstFire.first?.question == "Ship to prod?")
        #expect(firstFire.first?.agentName == "Claude")
        #expect(firstFire.first?.occurrence == aliceStop.occurrence)
        #expect(firstFire.first?.elapsedSeconds == 300)

        // Subsequent polls do not re-emit the same occurrence.
        now = Date(timeIntervalSince1970: 1_600)
        #expect(tracker.poll(repos: makeRepos()).isEmpty)

        // A brand-new occurrence on alice fires again after its own debounce.
        let secondAliceStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: Date(timeIntervalSince1970: 1_610),
            recap: Self.askRecap("Tag v2?"),
            providerSessionKey: "claude:s1"
        )
        aliceWorktree.unseenAgentStop = secondAliceStop
        now = Date(timeIntervalSince1970: 1_909)
        #expect(tracker.poll(repos: makeRepos()).isEmpty)
        now = Date(timeIntervalSince1970: 1_910)
        let secondFire = tracker.poll(repos: makeRepos())
        #expect(secondFire.count == 1)
        #expect(secondFire.first?.question == "Tag v2?")
        #expect(secondFire.first?.occurrence == secondAliceStop.occurrence)
    }

    @Test("Seeding pre-existing asks at launch suppresses them even if timestamps match launch time.")
    func seedSuppressesExistingAsks() {
        var now = Date(timeIntervalSince1970: 2_000)
        let tracker = WorktreeAskPendingTracker(debounce: 60, now: { now })
        var wt = WorktreeEntry(path: "/repo/.worktrees/seeded", branch: "seeded", state: .running)
        wt.unseenAgentStop = SidebarAgentStop(
            agentName: "Claude",
            stoppedAt: now,
            recap: Self.askRecap("Already waiting at launch")
        )
        let repos = [RepoEntry(path: "/repo", displayName: "repo", worktrees: [wt])]

        tracker.seed(repos: repos)
        now = Date(timeIntervalSince1970: 2_500)
        #expect(tracker.poll(repos: repos).isEmpty)
    }
}
