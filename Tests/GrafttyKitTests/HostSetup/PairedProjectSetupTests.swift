import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct PairedProjectSetupTests {
    @Test("@spec REMOTE-13.70: When a user confirms project setup on a paired host, the host shall prepare the checkout, install only the selected missing agents, and return its registered repository for ordinary worktree creation.")
    @MainActor func setupCanBeRetried() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let origin = "https://example.org/team/app.git"
        _ = try await GitRunner.run(args: ["init"], at: destination.path)
        _ = try await GitRunner.run(args: ["remote", "add", "origin", origin], at: destination.path)
        let setup = PairedProjectSetup(root: root)
        let stale = RepoEntry(path: root.appendingPathComponent("removed").path, displayName: "Removed", worktrees: [])
        var installed: [TeamHookRuntime] = []
        for _ in 0..<2 {
            let path = try await setup.prepare(.init(origin: origin, agents: [.claude]), repositories: [stale],
                                               install: { installed.append($0) })
            #expect(CanonicalPath.canonicalize(path) == CanonicalPath.canonicalize(destination.path))
        }
        #expect(installed == [.claude, .claude])
        await #expect(throws: (any Error).self) {
            _ = try await setup.prepare(.init(origin: "https://elsewhere.example/app.git", agents: [.codex]),
                                        repositories: [], install: { installed.append($0) })
        }
        #expect(installed == [.claude, .claude])
    }

    @Test(arguments: ["file:///tmp/app", "/tmp/app", "ext::command", "https://user:password@example.org/app",
                       "https://example.org/app?token=secret", "ssh://-invalid/app", "https://example.org/.."])
    func rejectsUnsafeSources(_ value: String) {
        #expect(throws: (any Error).self) { try PairedProjectSetup.source(value) }
    }
}
