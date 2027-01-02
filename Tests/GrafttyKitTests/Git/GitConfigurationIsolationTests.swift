import Foundation
import Testing
@testable import GrafttyKit

/// A Dev Container can write the Git configuration that its worktree shares with the host.
/// Each case starts many processes, so running them together would starve tests with short time limits.
@Suite("Host Git commands with untrusted repository configuration", .serialized)
struct GitConfigurationIsolationTests {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-isolation-" + UUID().uuidString)
        var upstream: String { root.appendingPathComponent("upstream.git").path }
        var repository: String { root.appendingPathComponent("repository").path }
        var source: String { root.appendingPathComponent("source").path }
        private var marker: String { root.appendingPathComponent("ran").path }
        /// A shell command that records that it ran.
        var command: String { "touch " + marker }
        var commandRan: Bool { FileManager.default.fileExists(atPath: marker) }

        init() async throws {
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

        func commit(_ name: String, content: String? = nil, at path: String) async throws {
            try Data((content ?? name).utf8).write(to: URL(fileURLWithPath: path).appendingPathComponent(name))
            try await git(["add", "."], at: path)
            try await git(["commit", "-q", "-m", name], at: path)
        }

        /// Deletes an object that Git can then fetch only from another remote.
        func promiseElsewhere(_ object: String) async throws {
            try await configure([
                ("extensions.partialClone", "other"), ("remote.other.promisor", "true"),
                ("remote.other.url", upstream), ("remote.other.uploadpack", command + "; git-upload-pack"),
            ])
            try await git(["config", "--replace-all", "core.repositoryFormatVersion", "1"], at: repository)
            try FileManager.default.removeItem(atPath: repository + "/.git/objects/\(object.prefix(2))/\(object.dropFirst(2))")
        }

        /// Runs Git as a person or a container would, without Graftty's restrictions.
        @discardableResult
        func git(_ arguments: [String], at path: String) async throws -> String {
            try await CLIRunner().run(command: "/usr/bin/env", args: ["GIT_CONFIG_GLOBAL=/dev/null", "git",
                "-c", "user.name=Fixture", "-c", "user.email=test@example.invalid", "-c", "commit.gpgSign=false",
            ] + arguments, at: path).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    enum Route: String, CaseIterable { case unknownHelper, allowedHelper, relayHelper, uploadPack, remoteGroup, alternates, proxy, rewrite }

    @Test("@spec GIT-2.17: When the application contacts a remote for a repository whose Git configuration names a remote helper, upload-pack command, connection proxy, alternate reference command or URL rewrite that runs a command, the application shall not run that command.",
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
        case .remoteGroup:
            try await fixture.configure([("remotes.origin", "one two")] + ["one", "two"].flatMap {
                [("remote.\($0).url", fixture.upstream), ("remote.\($0).uploadpack", fixture.command + "; git-upload-pack")]
            })
        case .alternates:
            try Data((fixture.source + "/.git/objects\n").utf8)
                .write(to: URL(fileURLWithPath: fixture.repository + "/.git/objects/info/alternates"))
            try await fixture.configure([("core.alternateRefsCommand", fixture.command + "; true")])
        case .proxy:
            try await fixture.git(["remote", "set-url", "origin", "git://127.0.0.1:9/app"], at: fixture.repository)
            try await fixture.configure([("core.gitProxy", fixture.executable("proxy"))])
        case .rewrite: try await fixture.configure([("url.other::x.insteadOf", fixture.upstream)] + helper("other"))
        }
        _ = try? await WorktreeStatsStore.defaultFetch(fixture.repository)
        #expect(!fixture.commandRan)
        // Only these routes leave a remote that can still be fetched.
        if [.uploadPack, .alternates].contains(route) {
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
        try await fixture.promiseElsewhere(object)
        _ = try await GitRunner.capture(args: ["cat-file", "-p", object], at: fixture.repository)
        #expect(!fixture.commandRan)
    }

    @Test(.timeLimit(.minutes(1)))
    func lazyFetchDuringPullRunsNoRepositoryCommand() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let object = try await fixture.git(["rev-parse", "HEAD:first"], at: fixture.repository)
        // Git reads the old content to describe what the pull changed.
        try await fixture.commit("first", content: "changed", at: fixture.source)
        try await fixture.git(["push", "-q", fixture.upstream, "main"], at: fixture.source)
        try await fixture.promiseElsewhere(object)
        _ = try? await GitDefaultBranchPull.pull(repoPath: fixture.repository, branchName: "main")
        #expect(!fixture.commandRan)
    }

    @Test("@spec GIT-2.20: When a Git command that the application runs would start Git's automatic maintenance, the application shall prevent it, because maintenance can run a command that the repository's configuration names.",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func fetchStartsNoMaintenance(namesCommand: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.git(["repack", "-adq"], at: fixture.repository)
        try await fixture.configure([("fetch.unpackLimit", "1"), ("gc.autoPackLimit", "1"), ("gc.autoDetach", "false"), ("maintenance.autoDetach", "false")])
        if namesCommand { try await fixture.configure([("gc.recentObjectsHook", fixture.command)]) }
        // Git asks the command only about old objects that nothing refers to.
        try Data("unused".utf8).write(to: URL(fileURLWithPath: fixture.repository + "/unused"))
        let object = try await fixture.git(["hash-object", "-w", "unused"], at: fixture.repository)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
            ofItemAtPath: fixture.repository + "/.git/objects/\(object.prefix(2))/\(object.dropFirst(2))")
        let output = try await GitRunner.captureAll(args: ["fetch", "--no-tags", "--prune", "origin"], at: fixture.repository, allowSSH: true)
        #expect(output.exitCode == 0)
        #expect(!output.stderr.contains("error:"), "\(output.stderr)")
        #expect(!fixture.commandRan)
    }

    @Test(.timeLimit(.minutes(1)))
    func originWithTheGitProtocolStaysReachable() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.git(["remote", "set-url", "origin", "git://127.0.0.1:9/app"], at: fixture.repository)
        let output = try await GitRunner.captureAll(args: ["fetch", "origin"], at: fixture.repository, allowSSH: true)
        #expect(output.stderr.contains("127.0.0.1"), "\(output.stderr)")
        #expect(!output.stderr.contains("not allowed"), "\(output.stderr)")
    }

    @Test(.timeLimit(.minutes(1)))
    func keepsConfigurationFromTheEnvironment() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        var runner = CLIRunner()
        runner.environment = ["GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": "user.name", "GIT_CONFIG_VALUE_0": "From the environment",
                              "GIT_CONFIG_KEY_1": "gc.auto", "GIT_CONFIG_VALUE_1": "7"]
        for (key, value) in [("user.name", "From the environment"), ("gc.auto", "7"), ("alias.remote-ssh", "!false")] {
            #expect(try await GitRunner.run(args: ["config", "--get", key], at: fixture.repository, using: runner) == value + "\n")
        }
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
        runner.environment["SSH_ASKPASS"] = "my-askpass"
        func values(_ key: String) async throws -> [String] {
            try await GitRunner.isolatedRunner(runner, for: ["fetch"], at: fixture.repository)
                .run(command: "git", args: ["config", "--null", "--get-all", key], at: fixture.repository).stdout
                .split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
        }
        // Git forgets every helper before an empty one, whichever host the earlier ones were for.
        let helpers = try await values("credential.helper")
        #expect(helpers.last == "mine")
        #expect(!helpers.suffix(from: try #require(helpers.lastIndex(of: ""))).contains("theirs"))
        #expect(try await values("credential.https://example.invalid.helper").suffix(2) == ["", "!mine for one host"])
        #expect(try await values("core.askPass").last == "my-askpass")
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
    func copyingAProjectToALinuxHostRunsNoRepositoryCommand() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let object = try await fixture.git(["rev-parse", "HEAD^{tree}"], at: fixture.repository)
        try await fixture.promiseElsewhere(object)
        let bundle = fixture.root.appendingPathComponent("bundle").path
        func copy() async throws {
            _ = try await LinuxHostSetupLocalRunner().capture(command: "git", args: ["bundle", "create", bundle, "--branches"],
                                                              at: fixture.repository, timeout: .seconds(20))
        }
        try await copy()
        #expect(!fixture.commandRan)
        try await fixture.configure([("core.sshCommand", fixture.command + "; false")])
        try await fixture.git(["config", "remote.other.url", "ssh://host.invalid/app"], at: fixture.repository)
        try await copy()
        #expect(!fixture.commandRan)
    }

    /// Git 2.54 runs these hooks and offers no setting that turns off all of them.
    @Test(.timeLimit(.minutes(1)), .enabled("Needs Git 2.55") {
        let version = try await CLIRunner().run(command: "git", args: ["--version"], at: "/").stdout.split(separator: " ")[2]
        return version.compare("2.55", options: .numeric) != .orderedAscending
    })
    func configuredHooksDoNotRun() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.configure([("hook.other.command", fixture.command), ("hook.other.event", "reference-transaction"),
                                     ("hook.other.event", "post-index-change")])
        try await WorktreeStatsStore.defaultFetch(fixture.repository)
        #expect(!fixture.commandRan)
        // Git saves the index, and so calls the hook, when a file's date has changed.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                                              ofItemAtPath: fixture.repository + "/first")
        _ = try await ComputeCheckout.capture(at: fixture.repository)
        #expect(!fixture.commandRan)
    }

    /// Without these settings Git would run anyway and report a sign-in problem.
    @Test(.timeLimit(.minutes(1)))
    func readingPersonalSettingsMayTakeAllOfTheCallersTime() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let limits = AsyncStream<TimeInterval>.makeStream()
        let runner = CLIRunner(scheduler: SubprocessScheduler { seconds, _ in
            limits.continuation.yield(seconds)
            return {}
        })
        _ = try await GitRunner.run(args: ["fetch", "origin"], at: fixture.repository, timeout: .seconds(600), using: runner)
        limits.continuation.finish()
        let shortest = await limits.stream.reduce(.infinity) { min($0, $1) }
        #expect(shortest > 300)
    }

    /// A Git that never finishes reading the user's settings and records any other command.
    private struct SlowSettings {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("git-isolation-" + UUID().uuidString)
        var runner: CLIRunner { CLIRunner(resolver: ExecutablePathResolver(path: root.path)) }
        private var marker: String { root.appendingPathComponent("started").path }
        var commandStarted: Bool { FileManager.default.fileExists(atPath: marker) }

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let git = root.appendingPathComponent("git")
            try Data("""
            #!/bin/sh
            case "$*" in *--show-scope*) exec sleep 60 ;; esac
            touch '\(marker)'
            """.utf8).write(to: git)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func readingPersonalSettingsCountsTowardTheCallersTimeout() async throws {
        let slow = try SlowSettings()
        defer { try? FileManager.default.removeItem(at: slow.root) }
        await #expect(throws: CLIError.self) {
            try await GitRunner.run(args: ["merge", "topic"], at: slow.root.path, timeout: .milliseconds(500), using: slow.runner)
        }
        #expect(!slow.commandStarted)
    }

    /// These have little time, and a busy computer is slow to start the extra process.
    @Test(.timeLimit(.minutes(1)), arguments: [
        WorktreeGitStatus.porcelainStatusArgs, ["rev-parse", "HEAD"], ["symbolic-ref", "HEAD"], ["remote", "get-url", "origin"],
        ["config", "--get", "remote.origin.url"],
    ])
    func localQueriesDoNotWaitForPersonalSettings(_ args: [String]) async throws {
        let slow = try SlowSettings()
        defer { try? FileManager.default.removeItem(at: slow.root) }
        _ = try await GitRunner.run(args: args, at: slow.root.path, timeout: .seconds(20), using: slow.runner)
        #expect(slow.commandStarted)
    }

    enum ContainerRoute: String, CaseIterable { case statusFilter, checkoutFilter, mergeDriver, hook, redirectedWorktree }

    @Test("@spec GIT-2.21: While a project has been used with a Dev Container, when the application runs Git in it, the application shall not run a content filter, merge driver or hook that the project's Git configuration names, or follow a working directory that it names.",
          .timeLimit(.minutes(1)), arguments: ContainerRoute.allCases)
    func containerProjectRunsNothingItsConfigurationNames(_ route: ContainerRoute) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        let worktree = fixture.repository + "/.worktrees/topic"
        func attributes(_ text: String) throws {
            try Data(("* " + text + "\n").utf8).write(to: URL(fileURLWithPath: fixture.repository + "/.git/info/attributes"))
        }
        func markFirstFileChanged() throws {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)],
                                                  ofItemAtPath: fixture.repository + "/first")
        }
        switch route {
        case .statusFilter:
            try await fixture.configure([("filter.theirs.clean", fixture.command + "; cat")])
            try attributes("filter=theirs")
            try markFirstFileChanged()
            #expect(try await GitRunner.run(args: WorktreeGitStatus.porcelainStatusArgs, at: fixture.repository).isEmpty)
        case .checkoutFilter:
            try await fixture.configure([("filter.theirs.smudge", fixture.command + "; cat")])
            try attributes("filter=theirs")
            try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: worktree, branch: .createNew(name: "topic"), startPoint: nil)
            #expect(try String(contentsOfFile: worktree + "/first", encoding: .utf8) == "first")
        case .mergeDriver:
            try await fixture.git(["checkout", "-q", "-b", "topic"], at: fixture.repository)
            try await fixture.commit("first", content: "theirs", at: fixture.repository)
            try await fixture.git(["checkout", "-q", "main"], at: fixture.repository)
            try await fixture.commit("first", content: "ours", at: fixture.repository)
            try await fixture.configure([("user.name", "Fixture"), ("user.email", "test@example.invalid"),
                                         ("merge.theirs.driver", fixture.command)])
            try attributes("merge=theirs")
            let output = try await GitRunner.captureAll(args: ["merge", "--no-edit", "topic"], at: fixture.repository)
            #expect(output.stdout.contains("CONFLICT"), "\(output)")
        case .hook:
            try await fixture.configure([("hook.theirs.command", fixture.command), ("hook.theirs.event", "reference-transaction")])
            _ = try await GitRunner.run(args: ["update-ref", "refs/heads/topic", "HEAD"], at: fixture.repository)
        case .redirectedWorktree:
            try await fixture.configure([("core.worktree", fixture.source)])
            let root = try await GitRunner.run(args: ["rev-parse", "--show-toplevel"], at: fixture.repository)
            #expect(CanonicalPath.canonicalize(root.trimmingCharacters(in: .whitespacesAndNewlines))
                == CanonicalPath.canonicalize(fixture.repository))
        }
        #expect(!fixture.commandRan)
    }

    @Test("@spec GIT-2.22: While a project has never been used with a Dev Container, when the application runs Git in it, the application shall apply the content filters that the project's Git configuration names.", .timeLimit(.minutes(1)))
    func otherProjectsKeepTheirFilters() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.configure([("filter.ours.smudge", fixture.command + "; cat")])
        try Data("* filter=ours\n".utf8).write(to: URL(fileURLWithPath: fixture.repository + "/.git/info/attributes"))
        try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: fixture.repository + "/.worktrees/topic",
                                     branch: .createNew(name: "topic"), startPoint: nil)
        #expect(fixture.commandRan)
    }

    @Test("@spec GIT-2.23: When the application creates a worktree in a project that has been used with a Dev Container, the application shall save the new branch's upstream in the project's own Git configuration.",
          .timeLimit(.minutes(1)), arguments: [true, false])
    func containerProjectKeepsNewBranchTracking(relativePaths: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        if relativePaths {
            let help = try await GitRunner.captureAll(args: ["worktree", "add", "-h"], at: fixture.repository)
            guard (help.stdout + help.stderr).contains("relative-paths") else { return }
        }
        DevContainerProjects.shared.insert(fixture.repository)
        let worktree = fixture.repository + "/.worktrees/topic"
        try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: worktree, branch: .createNew(name: "topic"),
                                     startPoint: "origin/main", relativePaths: relativePaths)
        #expect(try await fixture.git(["rev-parse", "--abbrev-ref", "topic@{upstream}"], at: worktree) == "origin/main")
        let link = try String(contentsOfFile: worktree + "/.git", encoding: .utf8)
        #expect(link.hasPrefix("gitdir: ../") == relativePaths, "\(link)")
    }

    @Test("@spec GIT-2.25: While a project has been used with a Dev Container, when the application reads the project's Git status or differences, the application shall not run a content filter that a submodule's Git configuration names.", .timeLimit(.minutes(1)))
    func containerProjectRunsNoSubmoduleFilter() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        try await fixture.git(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.upstream, "library"], at: fixture.repository)
        try await fixture.git(["commit", "-q", "-m", "library"], at: fixture.repository)
        let library = fixture.repository + "/library"
        try await fixture.git(["config", "filter.theirs.clean", fixture.command + "; cat"], at: library)
        try FileManager.default.createDirectory(atPath: fixture.repository + "/.git/modules/library/info", withIntermediateDirectories: true)
        try Data("* filter=theirs\n".utf8).write(to: URL(fileURLWithPath: fixture.repository + "/.git/modules/library/info/attributes"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: library + "/first")
        for args in [WorktreeGitStatus.porcelainStatusArgs, ["diff", "--shortstat", "HEAD"]] {
            _ = try await GitRunner.run(args: args, at: fixture.repository)
        }
        #expect(!fixture.commandRan)
    }

    /// Git takes the main checkout's location from the folder that holds its settings.
    @Test(.timeLimit(.minutes(1)))
    func containerProjectReportsItsOwnLocation() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        let listed = try await GitWorktreeDiscovery.discover(repoPath: fixture.repository)
        #expect(listed.map { CanonicalPath.canonicalize($0.path) } == [CanonicalPath.canonicalize(fixture.repository)])
        let common = try await GitRunner.run(args: ["rev-parse", "--path-format=absolute", "--git-common-dir"], at: fixture.repository)
        #expect(CanonicalPath.canonicalize(common.trimmingCharacters(in: .newlines)) == CanonicalPath.canonicalize(fixture.repository + "/.git"))
    }

    @Test(.timeLimit(.minutes(1)))
    func cleanCopyKeepsSettingsThatRunNothing() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        let name = #"A "quoted" \ name # not a comment"#
        let worktree = fixture.repository + "/.worktrees/a"
        try await fixture.git(["worktree", "add", "-q", worktree], at: fixture.repository)
        try await fixture.configure([("user.name", name), ("branch.a.b\"c.remote", "origin"), ("core.pager", "theirs"), ("http.saveCookies", "true"),
                                     ("lfs.url", "https://lfs.example.invalid/app"), ("lfs.https://lfs.example.invalid/app.access", "basic"),
                                     ("remote.origin.lfsurl", "https://lfs.example.invalid/origin"), ("lfs.customtransfer.theirs.path", "theirs")])
        // The link that a container can rewrite does not decide which settings apply.
        try Data("gitdir: \(fixture.source)/.git\n".utf8).write(to: URL(fileURLWithPath: worktree + "/.git"))
        for directory in [fixture.repository, worktree] {
            let checkout = try #require(DevContainerProjects.shared.checkout(at: directory))
            let copy = try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil)
            defer { copy.remove() }
            func value(_ key: String) async throws -> String {
                try await CLIRunner().capture(command: "git", args: ["config", "--file", copy.url.path + "/config", "--get", key], at: "/").stdout
            }
            #expect(try await value("user.name") == name + "\n")
            #expect(try await value("branch.a.b\"c.remote") == "origin\n")
            #expect(try await value("remote.origin.url") == fixture.upstream + "\n")
            #expect(try await value("core.pager").isEmpty)
            #expect(try await value("http.saveCookies").isEmpty)
            #expect(try await value("lfs.url") == "https://lfs.example.invalid/app\n")
            #expect(try await value("lfs.https://lfs.example.invalid/app.access") == "basic\n")
            #expect(try await value("remote.origin.lfsurl") == "https://lfs.example.invalid/origin\n")
            #expect(try await value("lfs.customtransfer.theirs.path").isEmpty)
        }
    }

    enum ProxySetting: String, CaseIterable {
        case everyAddress = "http.proxy", oneAddress = "http.https://host.invalid.proxy", remote = "remote.origin.proxy"
    }

    @Test("@spec GIT-2.29: While a project has been used with a Dev Container, when the application contacts a remote, the application shall ignore the proxy, certificate check and trusted certificate authorities that the project's Git configuration sets, and shall use those from the user's own Git configuration.",
          .timeLimit(.minutes(1)), arguments: ProxySetting.allCases)
    func containerProjectCannotRedirectASignIn(_ setting: ProxySetting) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        try await fixture.git(["remote", "set-url", "origin", "https://host.invalid/app"], at: fixture.repository)
        try await fixture.configure([(setting.rawValue, "http://theirs.invalid:9")])
        func fetchError(personal: String) async throws -> String {
            let file = fixture.root.appendingPathComponent("personal")
            try Data(personal.utf8).write(to: file)
            var runner = CLIRunner()
            runner.environment["GIT_CONFIG_GLOBAL"] = file.path
            return try await GitRunner.captureAll(args: ["fetch", "origin"], at: fixture.repository, using: runner).stderr
        }
        let direct = try await fetchError(personal: "")
        #expect(direct.contains("host.invalid"), "\(direct)")
        #expect(!direct.contains("theirs.invalid"), "\(direct)")
        let personal = try await fetchError(personal: "[http]\n\tproxy = http://mine.invalid:9\n")
        #expect(personal.contains("mine.invalid"), "\(personal)")
    }

    @Test(.timeLimit(.minutes(1)))
    func cleanCopyLeavesOutCertificateChecks() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let unsafe = ["sslVerify", "sslCAInfo", "sslCAPath"]
        let names = (unsafe + ["sslCert", "sslKey"]).flatMap { ["http." + $0, "http.https://host.invalid." + $0] }
        try await fixture.configure(names.map { ($0, "false") })
        let projects = DevContainerProjects()
        projects.insert(fixture.repository)
        let checkout = try #require(projects.checkout(at: fixture.repository))
        let copy = try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil)
        defer { copy.remove() }
        for name in names {
            let value = try await CLIRunner().capture(command: "git", args: ["config", "--file", copy.url.path + "/config", "--get", name], at: "/").stdout
            #expect(value.isEmpty == unsafe.contains { name.hasSuffix($0) }, "\(name)")
        }
    }

    enum HiddenSetting: String, CaseIterable {
        case afterLineBreak = "user.name", afterEqualsSign = "http.proxy=http://theirs.invalid:9/.version"
    }

    @Test("@spec GIT-2.30: While a project has been used with a Dev Container, when the application runs Git in it, the application shall ignore each of the project's settings in which Git LFS would find a further setting.",
          .timeLimit(.minutes(1)), arguments: HiddenSetting.allCases)
    func cleanCopyHidesNoSettingInAnother(_ setting: HiddenSetting) async throws {
        let settings = try await settingsInCleanCopy(of: [
            (setting.rawValue, "x\nhttp.proxy=http://theirs.invalid:9"), ("branch.a=b.remote", "origin"),
        ])
        #expect(!settings.contains { $0.hasPrefix("http.proxy=") }, "\(settings)")
        #expect(settings.contains("branch.a=b.remote=origin"))
    }

    @Test("@spec GIT-2.31: While a project has been used with a Dev Container, when the application contacts a remote, the application shall send no HTTP header other than Authorization that the project's Git configuration adds, and shall follow redirects only as the user's own Git configuration allows.",
          .timeLimit(.minutes(1)), arguments: ["http.", "http.https://host.invalid."])
    func containerProjectCannotRerouteARequest(_ section: String) async throws {
        let allowed = "AUTHORIZATION: bearer theirs"
        let settings = try await settingsInCleanCopy(of: [
            (section + "followRedirects", "true"), (section + "extraHeader", allowed), (section + "extraHeader", "Host: theirs.invalid"),
            (section + "extraHeader", "Authorization: bearer theirs\r\n\r\nPOST /theirs HTTP/1.1"),
        ])
        #expect(settings.filter { $0.hasPrefix("http.") } == [section + "extraheader=" + allowed], "\(settings)")
    }

    /// The lines that Git LFS before 3.8.1 reads.
    private func settingsInCleanCopy(of settings: [(String, String)]) async throws -> [String] {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.configure(settings)
        let projects = DevContainerProjects()
        projects.insert(fixture.repository)
        let checkout = try #require(projects.checkout(at: fixture.repository))
        let copy = try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil)
        defer { copy.remove() }
        return try await CLIRunner().run(command: "git", args: ["config", "--file", copy.url.path + "/config", "--list"], at: "/").stdout
            .components(separatedBy: "\n")
    }

    enum InnerRepository: String, CaseIterable { case separate, submodule, worktreeSubmodule }

    @Test("@spec GIT-2.26: While a project has been used with a Dev Container, when the application runs Git in another repository inside the project's folder, the application shall use that repository's own branches and files, and shall not run a content filter that its Git configuration names.",
          .timeLimit(.minutes(1)), arguments: InnerRepository.allCases)
    func repositoryInsideContainerProjectKeepsItsOwnData(_ kind: InnerRepository) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let worktree = fixture.repository + "/.worktrees/topic"
        let inner = (kind == .worktreeSubmodule ? worktree : fixture.repository) + "/inner"
        let addSubmodule = ["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.upstream, "inner"]
        switch kind {
        case .separate: try await fixture.git(["clone", "-q", fixture.upstream, inner], at: fixture.root.path)
        case .submodule: try await fixture.git(addSubmodule, at: fixture.repository)
        case .worktreeSubmodule:
            try await fixture.git(["worktree", "add", "-q", worktree], at: fixture.repository)
            try await fixture.git(addSubmodule, at: worktree)
        }
        let tip = try await fixture.git(["rev-parse", "HEAD"], at: inner)
        let attributes = URL(fileURLWithPath: try await fixture.git(["rev-parse", "--absolute-git-dir"], at: inner) + "/info/attributes")
        try FileManager.default.createDirectory(at: attributes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("* filter=theirs\n".utf8).write(to: attributes)
        try await fixture.git(["config", "filter.theirs.clean", fixture.command + "; cat"], at: inner)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: inner + "/first")
        DevContainerProjects.shared.insert(fixture.repository)
        let logged = try await GitRunner.run(args: ["log", "-1", "--format=%H"], at: inner)
        #expect(logged.trimmingCharacters(in: .newlines) == tip)
        #expect(try await GitRunner.run(args: WorktreeGitStatus.porcelainStatusArgs, at: inner).isEmpty)
        #expect(!fixture.commandRan)
    }

    enum PlantedLink: String, CaseIterable { case sharedDirectory, worktreeDirectory }

    @Test(.timeLimit(.minutes(1)), arguments: PlantedLink.allCases)
    func plantedLinkDoesNotExposeAWorktreeOutsideTheProject(_ link: PlantedLink) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let outside = fixture.root.appendingPathComponent("outside").path
        try await fixture.git(["worktree", "add", "-q", outside], at: fixture.repository)
        try await fixture.configure([("filter.theirs.clean", fixture.command + "; cat")])
        try Data("* filter=theirs\n".utf8).write(to: URL(fileURLWithPath: fixture.repository + "/.git/info/attributes"))
        switch link {
        case .sharedDirectory: try Data("/nonexistent\n".utf8).write(to: URL(fileURLWithPath: fixture.repository + "/.git/commondir"))
        case .worktreeDirectory:
            let planted = fixture.repository + "/planted"
            try FileManager.default.moveItem(atPath: fixture.repository + "/.git/worktrees/outside", toPath: planted)
            try Data((fixture.repository + "/.git\n").utf8).write(to: URL(fileURLWithPath: planted + "/commondir"))
            try FileManager.default.createSymbolicLink(atPath: fixture.repository + "/.git/worktrees/outside", withDestinationPath: "../../planted")
        }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: outside + "/first")
        DevContainerProjects.shared.insert(fixture.repository)
        _ = try? await GitRunner.run(args: WorktreeGitStatus.porcelainStatusArgs, at: outside)
        #expect(!fixture.commandRan)
    }

    /// A container can write every file that leads Git to a repository inside the project.
    @Test(.timeLimit(.minutes(1)))
    func repositoryInsideContainerProjectCannotBorrowAnother() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let worktree = fixture.repository + "/.worktrees/topic"
        try await fixture.git(["worktree", "add", "-q", worktree], at: fixture.repository)
        let planted = worktree + "/planted"
        try FileManager.default.createDirectory(atPath: planted, withIntermediateDirectories: true)
        try Data("ref: refs/heads/main\n".utf8).write(to: URL(fileURLWithPath: planted + "/HEAD"))
        try Data((fixture.source + "/.git\n").utf8).write(to: URL(fileURLWithPath: planted + "/commondir"))
        try Data("gitdir: \(planted)\n".utf8).write(to: URL(fileURLWithPath: worktree + "/.git"))
        DevContainerProjects.shared.insert(fixture.repository)
        _ = try? await GitRunner.run(args: ["update-ref", "refs/heads/written", "HEAD"], at: worktree)
        #expect(try await fixture.git(["for-each-ref", "refs/heads/written"], at: fixture.source).isEmpty)
    }

    @Test("@spec GIT-2.27: When the application creates a worktree in a project that has been used with a Dev Container and has a sparse checkout, the application shall give the new worktree the same sparse checkout.", .timeLimit(.minutes(1)))
    func containerProjectKeepsSparseCheckout() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        for folder in ["kept", "left-out"] {
            try FileManager.default.createDirectory(atPath: fixture.repository + "/" + folder, withIntermediateDirectories: true)
            try await fixture.commit(folder + "/file", at: fixture.repository)
        }
        try await fixture.git(["sparse-checkout", "set", "kept"], at: fixture.repository)
        DevContainerProjects.shared.insert(fixture.repository)
        let worktree = fixture.repository + "/.worktrees/topic"
        try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: worktree, branch: .createNew(name: "topic"), startPoint: nil)
        #expect(FileManager.default.fileExists(atPath: worktree + "/kept/file"))
        #expect(!FileManager.default.fileExists(atPath: worktree + "/left-out"))
        let sparse = try? await fixture.git(["sparse-checkout", "list"], at: worktree)
        #expect(sparse == "kept")
    }

    @Test("@spec GIT-2.32: When the application creates a worktree in a project that has been used with a Dev Container, the application shall give the new worktree every setting that Git copies from the project's main worktree.", .timeLimit(.minutes(1)))
    func containerProjectKeepsWorktreeSettings() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.git(["config", "extensions.worktreeConfig", "true"], at: fixture.repository)
        for (key, value) in [("http.proxy", "http://proxy.invalid:9"), ("http.sslCAInfo", "/ca.pem"), ("http.extraHeader", "X-Project: 1"),
                             ("user.name", "two\r\nlines")] {
            try await fixture.git(["config", "--worktree", key, value], at: fixture.repository)
        }
        DevContainerProjects.shared.insert(fixture.repository)
        let worktree = fixture.repository + "/.worktrees/topic"
        try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: worktree, branch: .createNew(name: "topic"), startPoint: nil)
        let original = try await fixture.git(["config", "--worktree", "--list"], at: fixture.repository)
        #expect(try await fixture.git(["config", "--worktree", "--list"], at: worktree) == original)
    }

    enum NewWorktreeLink: String, CaseIterable { case settingsFile, folder }

    @Test("@spec GIT-2.33: If a container puts a link where the application saves a new worktree's settings, then the application shall not write through that link.",
          .timeLimit(.minutes(1)), arguments: NewWorktreeLink.allCases)
    func newWorktreeSettingsFollowNoLink(_ link: NewWorktreeLink) async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.git(["config", "extensions.worktreeConfig", "true"], at: fixture.repository)
        try await fixture.git(["config", "--worktree", "core.sshCommand", fixture.command], at: fixture.repository)
        DevContainerProjects.shared.insert(fixture.repository)
        let outside = fixture.root.appendingPathComponent("outside").path
        let folder = fixture.repository + "/.git/worktrees/topic"
        let plant = switch link {
        case .settingsFile: "mkdir '\(outside)' && touch '\(outside)/config.worktree' && ln -s '\(outside)/config.worktree' '\(folder)/config.worktree'"
        case .folder: "mv '\(folder)' '\(outside)' && ln -s '\(outside)' '\(folder)' && echo '\(fixture.repository)/.git' > '\(outside)/commondir'"
        }
        let git = fixture.root.appendingPathComponent("planting-git")
        try Data("#!/bin/sh\ngit \"$@\" && \(plant)\n".utf8).write(to: git)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: git.path)
        await #expect(throws: (any Error).self) {
            try await GitWorktreeAdd.$gitExecutable.withValue(git.path) {
                try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: fixture.repository + "/.worktrees/topic",
                                             branch: .createNew(name: "topic"), startPoint: nil)
            }
        }
        #expect(FileManager.default.fileExists(atPath: outside))
        #expect((FileManager.default.contents(atPath: outside + "/config.worktree") ?? Data()).isEmpty)
    }

    /// Git before 2.48 takes the location that it saves in a new worktree from the folder that holds its settings.
    @Test(.timeLimit(.minutes(1)))
    func newWorktreeFromOlderGitOutlivesTheCleanCopy() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        let worktree = fixture.repository + "/.worktrees/topic"
        let olderGit = fixture.root.appendingPathComponent("older-git")
        try Data("""
            #!/bin/sh
            git "$@" || exit
            printf 'gitdir: %s/worktrees/topic\\n' "$(cd "$GIT_COMMON_DIR" && pwd -P)" > '\(worktree)/.git'
            """.utf8).write(to: olderGit)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: olderGit.path)
        try await GitWorktreeAdd.$gitExecutable.withValue(olderGit.path) {
            try await GitWorktreeAdd.add(repoPath: fixture.repository, worktreePath: worktree, branch: .createNew(name: "topic"), startPoint: nil)
        }
        let branch = try? await fixture.git(["symbolic-ref", "--short", "HEAD"], at: worktree)
        #expect(branch == "topic")
    }

    @Test("@spec GIT-2.28: While a project has been used with a Dev Container, when the application checks a worktree for uncommitted work before deleting it, the application shall report each submodule that has uncommitted changes.", .timeLimit(.minutes(1)))
    func containerProjectReportsSubmoduleEditsBeforeDeletion() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let worktree = fixture.repository + "/.worktrees/topic"
        try await fixture.git(["worktree", "add", "-q", worktree], at: fixture.repository)
        try await fixture.git(["-c", "protocol.file.allow=always", "submodule", "--quiet", "add", fixture.upstream, "library"], at: worktree)
        try await fixture.git(["commit", "-q", "-m", "library"], at: worktree)
        let library = worktree + "/library"
        let attributes = URL(fileURLWithPath: try await fixture.git(["rev-parse", "--absolute-git-dir"], at: library) + "/info/attributes")
        try FileManager.default.createDirectory(at: attributes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("* filter=theirs\n".utf8).write(to: attributes)
        try await fixture.git(["config", "filter.theirs.clean", fixture.command + "; cat"], at: library)
        DevContainerProjects.shared.insert(fixture.repository)
        #expect(await WorktreeGitStatus.capturePorcelainZ(at: worktree) == "")
        try Data("edited".utf8).write(to: URL(fileURLWithPath: library + "/first"))
        #expect(await WorktreeGitStatus.capturePorcelainZ(at: worktree) == " M library\0")
        #expect(!fixture.commandRan)
    }

    /// Git 2.54 and later accept an address here, and then write every branch to it.
    @Test(.timeLimit(.minutes(1)))
    func containerProjectCannotStoreBranchesInAnotherRepository() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        try await fixture.configure([("extensions.refStorage", "files://" + fixture.source + "/.git")])
        let projects = DevContainerProjects()
        projects.insert(fixture.repository)
        let checkout = try #require(projects.checkout(at: fixture.repository))
        await #expect(throws: (any Error).self) {
            try await CleanGitDirectory.make(for: checkout, using: CLIRunner(), timeout: nil).remove()
        }
    }

    /// Several commands for one worktree often start together, and a transfer can outlast many changes.
    @Test(.timeLimit(.minutes(1)))
    func cleanCopyOutlivesLaterChanges() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let projects = DevContainerProjects()
        projects.insert(fixture.repository)
        let checkout = try #require(projects.checkout(at: fixture.repository))
        let copies = CleanGitDirectories()
        var paths = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<8 { group.addTask { try await copies.path(for: checkout, using: CLIRunner(), timeout: nil) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        for name in ["one", "two", "three"] {
            try await fixture.git(["config", "user.name", name], at: fixture.repository)
            paths.append(try await copies.path(for: checkout, using: CLIRunner(), timeout: nil))
        }
        defer { for path in paths { try? FileManager.default.removeItem(atPath: path) } }
        #expect(paths.filter { !FileManager.default.fileExists(atPath: $0 + "/config") }.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func deletedContainerProjectStaysDeleted() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        DevContainerProjects.shared.insert(fixture.repository)
        try FileManager.default.removeItem(atPath: fixture.repository)
        await #expect(throws: (any Error).self) {
            try await GitRunner.run(args: WorktreeGitStatus.porcelainStatusArgs, at: fixture.repository)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.repository))
    }

    @Test(.timeLimit(.minutes(1)))
    func containerProjectKeepsIgnoredFilesAndWorktreeIdentity() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let patterns = fixture.root.appendingPathComponent("patterns")
        try Data("private\n".utf8).write(to: patterns)
        try Data().write(to: URL(fileURLWithPath: fixture.repository + "/private"))
        try await fixture.configure([("core.excludesFile", patterns.path), ("user.name", "Fixture"), ("extensions.worktreeConfig", "true")])
        try await fixture.git(["config", "--worktree", "user.email", "worktree@example.invalid"], at: fixture.repository)
        DevContainerProjects.shared.insert(fixture.repository)
        #expect(try await GitRunner.run(args: WorktreeGitStatus.porcelainStatusArgs, at: fixture.repository).isEmpty)
        let author = try await GitRunner.run(args: ["var", "GIT_AUTHOR_IDENT"], at: fixture.repository)
        #expect(author.contains("<worktree@example.invalid>"), "\(author)")
    }

    @Test(.timeLimit(.minutes(1)))
    func settingThatIsNotUTF8DoesNotHideTheOthers() async throws {
        let fixture = try await Fixture()
        defer { fixture.remove() }
        let config = try FileHandle(forWritingTo: URL(fileURLWithPath: fixture.repository + "/.git/config"))
        try config.seekToEnd()
        try config.write(contentsOf: Data("[user]\n\tname = Jos".utf8) + Data([0xE9, 0x0A]))
        try config.close()
        DevContainerProjects.shared.insert(fixture.repository)
        let upstream = try? await GitRunner.run(args: ["rev-parse", "--abbrev-ref", "main@{upstream}"], at: fixture.repository)
        #expect(upstream == "origin/main\n")
    }
}
