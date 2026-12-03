import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct PairedProjectSetupTests {
    @Test("@spec REMOTE-13.72: When a user confirms project setup on a paired host, the host shall prepare the checkout, install only the selected missing agents, and return its registered repository for ordinary worktree creation.")
    @MainActor func setupCanBeRetried() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let origin = "https://example.org/team/app.git"
        _ = try await GitRunner.run(args: ["init"], at: destination.path)
        _ = try await GitRunner.run(args: ["remote", "add", "origin", origin], at: destination.path)
        _ = try await GitRunner.run(args: ["config", "url.https://mirror.example/.insteadOf", "https://example.org/"], at: destination.path)
        let setup = PairedProjectSetup(root: root, executor: FakeCLIExecutor())
        let stale = RepoEntry(path: root.appendingPathComponent("removed").path, displayName: "Removed", worktrees: [])
        var installed: [TeamHookRuntime] = []
        for _ in 0..<2 {
            let path = try await setup.prepare(.init(origin: origin, agents: [.claude]), repositories: [stale],
                                               install: { installed.append($0) })
            #expect(CanonicalPath.canonicalize(path) == CanonicalPath.canonicalize(destination.path))
        }
        #expect(installed == [.claude, .claude])
    }

    @Test("@spec REMOTE-13.74: When a paired host prepares a checkout, it shall reuse the same origin across Git mirror rewrites and retries, and choose a separate checkout if another project or directory occupies the destination.", arguments: [false, true])
    @MainActor func mirrorAndOccupiedDestination(unregisteredCheckout: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let preferred = root.appendingPathComponent("app")
        try fm.createDirectory(at: preferred, withIntermediateDirectories: true)
        if unregisteredCheckout {
            _ = try await GitRunner.run(args: ["init"], at: preferred.path)
            _ = try await GitRunner.run(args: ["remote", "add", "origin", "https://other.example/app.git"], at: preferred.path)
        }
        let keep = preferred.appendingPathComponent("keep")
        try Data("existing files".utf8).write(to: keep)
        let source = root.appendingPathComponent("source.git")
        _ = try await GitRunner.run(args: ["init", "--bare", source.path], at: root.path)
        let setup = PairedProjectSetup(root: root, executor: FixtureClone(source: source))
        let request = RemoteProjectSetup(origin: "https://example.org/team/app.git", agents: [.claude])
        await #expect(throws: LinuxHostSetupError.invalidPlan("agent unavailable")) {
            _ = try await setup.prepare(request, repositories: [], install: { _ in
                throw LinuxHostSetupError.invalidPlan("agent unavailable")
            })
        }
        let names = try fm.contentsOfDirectory(atPath: root.path)
        let checkout = root.appendingPathComponent(try #require(names.first { $0.hasPrefix("app-") }))
        #expect(try String(contentsOf: keep, encoding: .utf8) == "existing files")
        _ = try await GitRunner.run(args: ["config", "url.https://mirror.example/.insteadOf", "https://example.org/"], at: checkout.path)
        #expect(try await GitRepositoryOrigin.detect(repoPath: checkout.path)?.host == "mirror.example")
        _ = try await GitRunner.run(args: ["remote", "set-url", "--add", "origin", "https://backup.example/app.git"], at: checkout.path)
        let advertised = try await GitRepositoryOrigin.advertised(repoPath: checkout.path)
        #expect(advertised?.identityKey == GitRepositoryOrigin.parse(request.origin)?.identityKey)
        // The first setup failed before registration, and its old destination is now free.
        try fm.moveItem(at: preferred, to: root.appendingPathComponent("original"))
        let setupWithoutClone = PairedProjectSetup(root: root, executor: FakeCLIExecutor())
        let retry = try await setupWithoutClone.prepare(request, repositories: [], install: { _ in })
        #expect(retry == checkout.path)

        // A registered checkout can live anywhere on the host.
        let moved = root.appendingPathComponent("custom-name")
        try fm.moveItem(at: checkout, to: moved)
        let registered = RepoEntry(path: moved.path, displayName: "App", worktrees: [])
        let reused = try await setupWithoutClone.prepare(request, repositories: [registered], install: { _ in })
        #expect(reused == moved.path)
        let mirror = RemoteProjectSetup(origin: "https://mirror.example/team/app.git", agents: [])
        let effective = try await setupWithoutClone.prepare(mirror, repositories: [registered])
        #expect(effective == moved.path)

        _ = try await GitRunner.run(args: ["remote", "set-url", "--delete", "origin", "https://backup.example/app.git"], at: moved.path)
        _ = try await GitRunner.run(args: ["remote", "set-url", "origin", "work:team/app.git"], at: moved.path)
        _ = try await GitRunner.run(args: ["config", "url.https://example.org/.insteadOf", "work:"], at: moved.path)
        #expect(try await GitRepositoryOrigin.advertised(repoPath: moved.path) == advertised)
    }

    @Test(arguments: ["file:///tmp/app", "/tmp/app", "ext::command", "https://user:password@example.org/app",
                       "https://example.org/app?token=secret", "ssh://-invalid/app", "https://example.org/.."])
    func rejectsUnsafeSources(_ value: String) {
        #expect(throws: (any Error).self) { try PairedProjectSetup.source(value) }
    }
}

/// Serve the exact committed fixture locally while preserving the advertised HTTPS origin.
struct FixtureClone: CLIExecutor {
    let source: URL
    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory)
    }
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        let git = try #require(args.firstIndex(of: "git"))
        let origin = try #require(args.dropLast().last)
        #expect(args.contains("GIT_ALLOW_PROTOCOL=https:ssh"))
        return try await CLIRunner().run(command: "git", args: ["-c", "url.\(source.absoluteString).insteadOf=\(origin)"]
                                          + Array(args.suffix(from: git + 1)), at: directory)
    }
}
