import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct WorktreeColdPersistenceTests {
    @Test("""
    @spec PERF-1.95: When saving AppState with cold worktree payloads (ManagedAgent records, WorktreeBrief checkpoints, WorktreeDrawing SVG, or populated WorkspaceLayout), the application shall externalize unchanged cold payloads into sidecar files, seamlessly migrate inline state.json records, preserve inline wire/paired encoding, skip re-encoding unchanged cold sidecars across subsequent saves, and fence saves if a sidecar is unreadable.
    """)
    func migratesColdFieldsAndSkipsReencodingUnchangedSidecars() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let manifestURL = directory.appendingPathComponent("state.json")

        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        var agent = ManagedAgent(name: "Worker", provider: .codex, parent: nil, status: .running, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.recordMilestone(.init(headline: "Built cache", detail: String(repeating: "m", count: 400)), receiptID: UUID(), at: Date(timeIntervalSince1970: 100))
        _ = try agent.finish(assignment: agent.assignmentID, result: String(repeating: "r", count: 1_200))
        row.agents = [agent]

        row.recordAgentRecap(
            AttentionRecap(
                title: "Track D",
                context: "Reduce background serialization CPU",
                completed: "Finished first pass",
                next: "Verify tests",
                checkpoint: "Sidecar pass"
            ),
            at: Date(timeIntervalSince1970: 200)
        )
        let svg = "<svg viewBox='0 0 96 64'><rect width='96' height='64' fill='primary'/><path d='\(String(repeating: "M1 1", count: 400))'/></svg>"
        row.drawing = WorktreeDrawing(svg: svg, hue: 120, description: "a sideways hourglass")
        let slot = PaneSlotID()
        row.workspaceLayout = WorkspaceLayout(root: .group(UUID()), groups: [.init(sessions: [slot], selected: slot)])

        // Write legacy inline state.json first to exercise seamless migration.
        let legacy = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        let inlineBytes = try JSONEncoder().encode(legacy)
        #expect(inlineBytes.count > 4_000)
        try inlineBytes.write(to: manifestURL)

        var state = AppState.loadOrFreshBackingUpCorruption(from: directory)
        #expect(state == legacy)

        let syncCache = WorktreeHistorySyncCache()
        try state.save(to: directory, historySync: syncCache)

        let manifestText = try String(contentsOf: manifestURL, encoding: .utf8)
        #expect(!manifestText.contains(String(repeating: "r", count: 100)))
        #expect(!manifestText.contains(String(repeating: "M1 1", count: 50)))
        #expect(!manifestText.contains("Finished first pass"))
        #expect(try Data(contentsOf: manifestURL).count < inlineBytes.count / 2)
        #expect(syncCache.coldEncodedSidecarCount == 4)

        let coldDir = directory.appendingPathComponent("worktree-cold")
        let sidecars = try FileManager.default.contentsOfDirectory(at: coldDir, includingPropertiesForKeys: nil)
        #expect(sidecars.count == 4)
        let originalInodes = try Dictionary(uniqueKeysWithValues: sidecars.map { url in
            (url.lastPathComponent, try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
        })

        // Unrelated mutation must skip scanning, fsyncing, and re-encoding cold sidecars.
        state.sidebarWidth += 12
        try state.save(to: directory, historySync: syncCache)
        #expect(syncCache.coldDirectoryScanCount == 1)
        #expect(syncCache.coldDirectoryFsyncCount == 0)
        #expect(syncCache.coldEncodedSidecarCount == 4)
        let afterInodes = try Dictionary(uniqueKeysWithValues: sidecars.map { url in
            (url.lastPathComponent, try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
        })
        #expect(originalInodes == afterInodes)

        // Full reload restores every cold field identically.
        let restored = try AppState.load(from: directory)
        #expect(restored == state)
        let restoredRow = try #require(restored.worktree(forPath: row.path))
        #expect(restoredRow.agents == row.agents)
        #expect(restoredRow.brief == row.brief)
        #expect(restoredRow.drawing == row.drawing)
        #expect(restoredRow.workspaceLayout == row.workspaceLayout)

        // loadForLookup reads the manifest alone without loading sidecars and fences saves.
        let lookup = try AppState.loadForLookup(from: directory)
        #expect(lookup.worktree(forPath: row.path)?.id == row.id)
        #expect(throws: (any Error).self) { try lookup.save(to: directory) }

        // Wire/paired projection keeps full inline brief/agents.
        let metadata = SidebarHostNavigation.metadata(for: restoredRow, projectID: "repo", folders: [])
        let wire = try JSONDecoder().decode(SidebarWorktreeMetadata.self, from: JSONEncoder().encode(metadata))
        #expect(wire.brief?.completed == "Finished first pass")

        // Mutating only one cold field (agents) encodes only that one new sidecar and prunes the superseded one.
        var secondAgent = ManagedAgent(name: "Reviewer", provider: .claude, parent: nil)
        secondAgent.recordRole("Reviews PRs", at: Date(timeIntervalSince1970: 250))
        state.repos[0].worktrees[0].agents.append(secondAgent)
        try state.save(to: directory, historySync: syncCache)
        #expect(syncCache.coldEncodedSidecarCount == 5)
        #expect(try FileManager.default.contentsOfDirectory(atPath: coldDir.path).count == 4)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test func unreadableColdSidecarFencesSavesAndPreservesHealthyRows() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.drawing = WorktreeDrawing(svg: "<svg viewBox='0 0 96 64'/>", hue: 90, description: "test")
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try state.save(to: directory)

        let manifestURL = directory.appendingPathComponent("state.json")
        let originalManifest = try Data(contentsOf: manifestURL)
        let coldDir = directory.appendingPathComponent("worktree-cold")
        let sidecar = try #require(FileManager.default.contentsOfDirectory(at: coldDir, includingPropertiesForKeys: nil).first)
        let originalSidecar = try Data(contentsOf: sidecar)

        try FileManager.default.removeItem(at: sidecar)
        #expect(throws: (any Error).self) { try AppState.load(from: directory) }
        let fallback = AppState.loadOrFreshBackingUpCorruption(from: directory)
        #expect(fallback.worktree(forPath: row.path)?.branch == row.branch)
        #expect(throws: (any Error).self) { try fallback.save(to: directory) }
        #expect(try Data(contentsOf: manifestURL) == originalManifest)

        try originalSidecar.write(to: sidecar)
        #expect(try AppState.load(from: directory) == state)
    }

    @Test func corruptManifestBackupArchivesColdSidecars() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var row = WorktreeEntry(path: "/repo/task", branch: "task")
        row.drawing = WorktreeDrawing(svg: "<svg viewBox='0 0 96 64'/>", hue: 45, description: "backup test")
        let state = AppState(repos: [.init(path: "/repo", displayName: "Repo", worktrees: [row])])
        try state.save(to: directory)

        let manifestURL = directory.appendingPathComponent("state.json")
        var broken = try Data(contentsOf: manifestURL)
        broken.removeLast()
        try broken.write(to: manifestURL)

        let fresh = AppState.loadOrFreshBackingUpCorruption(from: directory, now: { Date(timeIntervalSince1970: 10) })
        try fresh.save(to: directory)
        let archive = directory.appendingPathComponent("worktree-cold.corrupt.10000")
        let file = try #require(FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil).first)
        #expect(try JSONDecoder().decode(WorktreeDrawing.self, from: Data(contentsOf: file)) == row.drawing)
    }
}
