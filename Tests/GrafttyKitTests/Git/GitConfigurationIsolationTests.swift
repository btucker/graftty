import Foundation
import Testing
@testable import GrafttyKit

/// A Dev Container can write the Git configuration that its worktree shares with the host.
@Suite("Host Git commands with untrusted repository configuration")
struct GitConfigurationIsolationTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-isolation-" + UUID().uuidString)
        var upstream: String { root.appendingPathComponent("upstream.git").path }
        var repository: String { root.appendingPathComponent("repository").path }
        private var marker: String { root.appendingPathComponent("ran").path }
        /// A shell command that records that it ran.
        var command: String { "touch " + marker }
        var commandRan: Bool { FileManager.default.fileExists(atPath: marker) }

        init() async throws {
            let source = root.appendingPathComponent("source").path
            try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
            try await git(["init", "-q", "--bare", "-b", "main", upstream], at: root.path)
            try await git(["init", "-q", "-b", "main"], at: source)
            try await commit("first", at: source)
            try await git(["push", "-q", upstream, "main"], at: source)
            try await git(["clone", "-q", upstream, repository], at: root.path)
            try await commit("second", at: source)
            try await git(["push", "-q", upstream, "main"], at: source)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func configure(_ settings: [(String, String)]) async throws {
            for (key, value) in settings { try await git(["config", "--add", key, value], at: repository) }
        }

        func executable(_ name: String) throws -> String {
            let url = root.appendingPathComponent(name)
            try Data("#!/bin/sh\n\(command)\nexit 1\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return url.path
        }

        func commit(_ name: String, at path: String) async throws {
            try Data(name.utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent(name))
            try await git(["add", "."], at: path)
            try await git(["commit", "-q", "-m", name], at: path)
        }

        /// Runs Git as a person or a container would, without Graftty's restrictions.
        @discardableResult
        func git(_ arguments: [String], at path: String) async throws -> String {
            try await CLIRunner().run(command: "/usr/bin/env", args: ["GIT_CONFIG_GLOBAL=/dev/null", "git",
                "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false",
            ] + arguments, at: path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    enum Route: String, CaseIterable { case unknownHelper, allowedHelper, relayHelper, uploadPack, proxy, rewrite }

    @Test("@spec GIT-2.17: When the application contacts a remote for a repository whose Git configuration names a remote helper, upload-pack command, connection proxy or URL rewrite that runs a command, the application shall not run that command.",
          .timeLimit(.minutes(1)), arguments: Route.allCases)
    func fetchRunsNoRepositoryCommand(_ route: Route) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        func helper(_ name: String) -> [(String, String)] {
            [("alias.remote-" + name, "!\(fixture.command); false"), ("protocol.\(name).allow", "always")]
        }
        switch route {
        case .unknownHelper: try await fixture.configure([("remote.origin.vcs", "other")] + helper("other"))
        case .allowedHelper: try await fixture.configure([("remote.origin.vcs", "ssh")] + helper("ssh"))
        case .relayHelper: try await fixture.configure([("remote.origin.vcs", "graftty")] + helper("graftty"))
        case .uploadPack: try await fixture.configure([("remote.origin.uploadpack", fixture.command + "; git-upload-pack")])
        case .proxy:
            try await fixture.git(["remote", "set-url", "origin", "git://127.0.0.1:9/app"], at: fixture.repository)
            try await fixture.configure([("core.gitProxy", fixture.executable("proxy"))])
        case .rewrite: try await fixture.configure([("url.other::x.insteadOf", fixture.upstream)] + helper("other"))
        }
        _ = try? await WorktreeStatsStore.defaultFetch(fixture.repository)
        #expect(!fixture.commandRan)
        // Only this route leaves a remote that can still be fetched.
        if route == .uploadPack {
            #expect(try await fixture.git(["rev-parse", "origin/main"], at: fixture.repository)
                == fixture.git(["rev-parse", "main"], at: fixture.upstream))
        }
        _ = try? await GitDefaultBranchPull.pull(repoPath: fixture.repository, branchName: "main")
        #expect(!fixture.commandRan)
    }

    @Test("@spec GIT-2.18: When a local Git command finds an object missing, the application shall not run an upload-pack command that the repository's configuration names for the remote that should supply it.", .timeLimit(.minutes(1)))
    func lazyFetchRunsNoRepositoryCommand() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let object = try await fixture.git(["rev-parse", "HEAD:first"], at: fixture.repository)
        try await fixture.configure([
            ("core.repositoryFormatVersion", "1"), ("extensions.partialClone", "other"), ("remote.other.promisor", "true"),
            ("remote.other.url", fixture.upstream), ("remote.other.uploadpack", fixture.command + "; git-upload-pack"),
        ])
        try await fixture.git(["config", "--replace-all", "core.repositoryFormatVersion", "1"], at: fixture.repository)
        try FileManager.default.removeItem(atPath: fixture.repository + "/.git/objects/\(object.prefix(2))/\(object.dropFirst(2))")
        _ = try await GitRunner.capture(args: ["cat-file", "-p", object], at: fixture.repository)
        #expect(!fixture.commandRan)
    }

    @Test("@spec GIT-2.19: When the application runs Git, it shall use the credential helpers, password prompts and signing programs from the user's own Git configuration and ignore those from the repository's.", .timeLimit(.minutes(1)))
    func usesOnlyPersonalPrograms() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let personal = fixture.root.appendingPathComponent("personal")
        try Data("""
        [credential]
            helper = mine
        [credential "https://example.invalid"]
            helper =
            helper = !mine for one host
        [gpg]
            program = my-gpg
        """.utf8).write(to: personal)
        try await fixture.configure([
            ("credential.helper", "theirs"), ("credential.https://example.invalid.helper", "theirs"),
            ("core.askPass", "theirs"), ("gpg.program", "theirs"), ("gpg.ssh.program", "theirs"), ("gpg.openpgp.program", "theirs"),
        ])
        var runner = CLIRunner()
        runner.environment["GIT_CONFIG_GLOBAL"] = personal.path
        func values(_ key: String) async throws -> [String] {
            try await GitRunner.run(args: ["config", "--null", "--get-all", key], at: fixture.repository, using: runner)
                .split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        }
        // Git forgets every helper before an empty one, whichever host the earlier ones were for.
        let helpers = try await values("credential.helper")
        #expect(helpers.last == "mine")
        #expect(!helpers.suffix(from: try #require(helpers.lastIndex(of: ""))).contains("theirs"))
        #expect(try await values("credential.https://example.invalid.helper").suffix(2) == ["", "!mine for one host"])
        #expect(try await values("core.askPass").last == "")
        #expect(try await values("gpg.program").last == "my-gpg")
        #expect(try await values("gpg.ssh.program").last == "ssh-keygen")
    }

    @Test(.timeLimit(.minutes(1)))
    func mergePullSignsWithoutTheRepositorysProgram() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.commit("local", at: fixture.repository)
        try await fixture.configure([("user.name", "Fixture"), ("user.email", "test@example.invalid"),
            ("commit.gpgSign", "true"), ("gpg.program", fixture.executable("gpg")), ("gpg.openpgp.program", fixture.executable("gpg"))])
        _ = try await GitRunner.captureAll(args: ["pull", "--no-edit", "--no-rebase", "--", "origin", "refs/heads/main"],
                                           at: fixture.repository, allowSSH: true)
        #expect(!fixture.commandRan)
    }

    @Test(.timeLimit(.minutes(1)))
    func readingPersonalSettingsCountsTowardTheCallersTimeout() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-isolation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = root.appendingPathComponent("git")
        let started = root.appendingPathComponent("started").path
        try Data("""
        #!/bin/sh
        case "$*" in *--show-scope*) exec sleep 20 ;; esac
        touch '\(started)'
        """.utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        let runner = CLIRunner(resolver: ExecutablePathResolver(path: root.path))
        await #expect(throws: CLIError.self) {
            try await GitRunner.run(args: ["status"], at: root.path, timeout: .milliseconds(500), using: runner)
        }
        #expect(!FileManager.default.fileExists(atPath: started))
    }
}
