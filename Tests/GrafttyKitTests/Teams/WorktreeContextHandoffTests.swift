import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct WorktreeContextHandoffTests {
    @Test("@spec CONTEXT-82: If one context snapshot cannot be published, then the application shall continue publishing other worktrees and keep activity observation independent of that failure.")
    func oneSnapshotFailureDoesNotBlockTheOthers() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        try handoff.publishContext(nil, worktree: "/blocked", emoji: nil)
        let file = handoff.contextURL(worktree: "/blocked")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [.init(path: "/blocked", branch: "bad"), .init(path: "/healthy", branch: "good")])])
        state.publishContextSnapshots(handoff: handoff)
        #expect(try handoff.context(worktree: "/healthy").worktree == "/healthy")
        let observer = AttentionFileHandoffObserver(handoff: handoff)
        try observer.start {}
        observer.stop()
    }
    @Test("@spec PERF-1.61: When launch publishes retained contexts in the background, the application shall preserve a newer snapshot published by the current host.")
    func bootstrapPreservesLiveUpdates() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let handoff = AttentionFileHandoff(rootDirectory: root)
        handoff.enqueueContext(nil, worktree: "/wt", emoji: "🌱", iconDescription: nil)
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [.init(path: "/wt", branch: "main")])])
        state.publishContextSnapshots(handoff: handoff, initializing: true)
        #expect(try handoff.context(worktree: "/wt").emoji == "🌱")
        handoff.enqueueContext(nil, worktree: "/wt", emoji: "🍀", iconDescription: nil)
        try handoff.publishContext(nil, worktree: "/wt", emoji: "🌳")
        await handoff.finishContextWrites()
        #expect(try handoff.context(worktree: "/wt").emoji == "🌳")
    }

    @Test("@spec CONTEXT-71: When an agent reads retained context through the private handoff, the application shall return the owning live host's snapshot and reject snapshots from exited or replaced hosts.")
    func snapshotRequiresTheSameHostProcess() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AttentionFileHandoff(rootDirectory: directory)
        let brief = WorktreeBrief(recap: .init(title: "Fix", completed: "Started.", next: "Test."), at: Date())
        try handoff.publishContext(brief, worktree: "/wt", emoji: "🔧")
        let snapshot = try handoff.context(worktree: "/wt")
        #expect(snapshot.brief == brief)
        #expect(snapshot.emoji == "🔧")
        #expect(throws: (any Error).self) {
            try handoff.context(worktree: "/wt", isCurrentHost: { _, _ in false })
        }
        #expect(throws: (any Error).self) { try handoff.context(worktree: "/another") }
    }

    @Test("@spec CONTEXT-134: If a matching snapshot exists but its host identity cannot be verified, then the application shall reject it and distinguish that failure from missing context.")
    func distinguishesUnverifiedHostFromMissingSnapshot() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AttentionFileHandoff(rootDirectory: directory)
        #expect(throws: AttentionFileHandoffError.contextUnavailable) {
            try handoff.context(worktree: "/wt")
        }
        let snapshot = WorktreeContextSnapshot(version: 1, worktree: "/wt", brief: nil, emoji: nil,
                                               iconDescription: nil, hostPID: 42, hostStart: 123)
        let file = handoff.contextURL(worktree: "/wt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(snapshot).write(to: file)
        #expect(throws: AttentionFileHandoffError.unverifiedContextHost) {
            try handoff.context(worktree: "/wt", isCurrentHost: { _, _ in false })
        }

        let current = WorktreeContextSnapshot(version: 1, worktree: "/wt", brief: nil, emoji: nil,
                                              iconDescription: nil, hostPID: 42, hostStart: 456)
        try JSONEncoder().encode(current).write(to: directory.appendingPathComponent(file.lastPathComponent))
        let result = try handoff.context(worktree: "/wt", isCurrentHost: { $0 == 42 && $1 == 456 })
        #expect(result == current)
    }

    @Test func deletedContextSnapshotIsRecreatedEvenWhenUnchanged() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let handoff = AttentionFileHandoff(rootDirectory: directory)
        let brief = WorktreeBrief(recap: .init(title: "Fix", completed: "Started.", next: "Test."), at: Date())
        try handoff.publishContext(brief, worktree: "/wt", emoji: "🔧")
        try FileManager.default.removeItem(at: handoff.contextURL(worktree: "/wt"))
        #expect(throws: (any Error).self) { try handoff.context(worktree: "/wt") }

        try handoff.publishContext(brief, worktree: "/wt", emoji: "🔧")
        #expect(try handoff.context(worktree: "/wt").brief == brief)
    }
}
