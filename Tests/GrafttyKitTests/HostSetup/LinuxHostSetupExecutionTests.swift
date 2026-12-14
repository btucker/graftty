import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

struct LinuxHostSetupExecutionTests {
    @Test("@spec REMOTE-21.16: When an agent CLI already exists in the login shell PATH, Linux setup shall verify it without installing or replacing it.", arguments: [TeamHookRuntime.claude, .codex])
    func existingLoginCLIThroughSetup(provider: TeamHookRuntime) async throws {
        let fixture = try AgentInstallFixture()
        defer { fixture.remove() }
        try fixture.executable(fixture.profile.appendingPathComponent(provider.rawValue), "echo existing >> \"$HOME/versions\"")
        try fixture.executable(fixture.local.appendingPathComponent(provider.rawValue), "echo wrong-local >> \"$HOME/versions\"")
        let staging = fixture.root.appendingPathComponent("graftty/releases/.setup-test1234")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let ssh = RecordingSetupSSH(dataDirectory: fixture.root.path)
        let tool = try #require(LinuxHostComponent(rawValue: provider.rawValue))
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()), agentTools: [tool], requireAgentTools: true)
        _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
        let command = try #require(await ssh.calls.first { $0.arguments.last?.contains(provider == .claude ? "https://claude.ai/install.sh" : "https://chatgpt.com/codex/install.sh") == true }?.arguments.last)
        let result = try await fixture.runScript(command, provider: provider)
        #expect(result.exitCode == 0)
        #expect(fixture.contents("versions").contains("existing"))
        #expect(!fixture.contents("versions").contains("wrong-local"))
        #expect(fixture.contents("downloads").isEmpty)
        #expect(result.stdout.isEmpty)
    }

    @Test("@spec REMOTE-21.35: When OpenSSH setup prepares an agent tool, the application shall transfer the local user plugin inventory and its enabled and disabled choices to the installed runner.")
    func copiesSelectedToolPluginsOverSSH() async throws {
        let ssh = RecordingSetupSSH()
        let skills = try SkillFixture()
        defer { skills.remove() }
        try skills.write("home/.claude/skills/flower/SKILL.md", "fixture")
        let setup = LinuxHostSetup(executor: SetupConfigExecutor(disabledClaudePlugin: true), ssh: ssh, skillHome: skills.root.appendingPathComponent("home"))
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "~/projects", projects: [],
            archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 3, count: 32).base64EncodedString()), agentTools: [.claude])
        let result = try await setup.run(plan: plan)
        #expect(result.toolOutcomes.first?.status == .succeeded)
        let payload = try #require(await ssh.calls.first { $0.arguments.last?.contains("--plugins-from-stdin") == true }?.input)
        let profile = try JSONDecoder().decode(RemoteProjectEnvironment.self, from: payload)
        #expect(profile.author.entries.isEmpty)
        #expect(profile.provider == .claude)
        #expect(profile.plugins.count == 1)
        #expect(profile.plugins.first?.id == "violet@flowers")
        #expect(profile.plugins.first?.enabled == false)
        #expect(profile.skills?.files.first?.path == ".claude/skills/flower/SKILL.md")
        #expect(profile.overwriteExistingSkills == nil)

        let overwriteSSH = RecordingSetupSSH()
        let overwriteSetup = LinuxHostSetup(executor: SetupConfigExecutor(disabledClaudePlugin: true), ssh: overwriteSSH, skillHome: skills.root.appendingPathComponent("home"))
        let overwritePlan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "~/projects", projects: [],
            archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 3, count: 32).base64EncodedString()), agentTools: [.claude], overwriteExistingSkills: true)
        _ = try await overwriteSetup.run(plan: overwritePlan)
        let overwritePayload = try #require(await overwriteSSH.calls.first { $0.arguments.last?.contains("--plugins-from-stdin") == true }?.input)
        let overwriteProfile = try JSONDecoder().decode(RemoteProjectEnvironment.self, from: overwritePayload)
        #expect(overwriteProfile.overwriteExistingSkills == true)
    }

    @Test("@spec REMOTE-21.26: When Linux setup reports agent tool outcomes, the application shall bound failure diagnostics and emit concise success messages before serializing the setup result.", arguments: [false, true])
    func boundedToolOutcomes(fails: Bool) async throws {
        let noise = "diagnostic-head\n" + String(repeating: "\u{0301}", count: 1_048_576) + "\ndiagnostic-tail"
        let ssh = RecordingSetupSSH(toolOutput: .init(stdout: noise, stderr: "", exitCode: fails ? 42 : 0))
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()), agentTools: [.codex])
        let result = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
        let outcome = try #require(result.toolOutcomes.first)
        #expect(outcome.status == (fails ? .failed : .succeeded))
        #expect(outcome.message.utf8.count < 32_768)
        #expect(try JSONEncoder().encode(result).count < 1_048_576)
        if fails {
            #expect(outcome.message.contains("diagnostic-head"))
            #expect(outcome.message.contains("diagnostic-tail"))
            #expect(outcome.message.contains("exit status 42"))
        }
    }

    @Test("@spec REMOTE-22.68: When Linux setup installs a selected missing Antigravity, the application shall run the official Antigravity installer for the agy command and report an Antigravity outcome, without installing another provider in its place.")
    func installsAntigravity() async throws {
        let ssh = RecordingSetupSSH()
        let outcomes = SetupToolOutcomes()
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "~/projects", projects: [], archive: .release(version: "1.0.0"),
                                      client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()),
                                      agentTools: [.antigravity])
        _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory)
            .run(plan: plan, toolOutcome: { await outcomes.append($0) })
        let commands = await ssh.calls.compactMap(\.arguments.last)
        #expect(commands.contains { $0.contains("https://antigravity.google/cli/install.sh") && $0.contains("agy") })
        #expect(!commands.contains { $0.contains("chatgpt.com/codex") || $0.contains("claude.ai/install.sh") })
        #expect(await outcomes.values.map(\.component) == [.antigravity])
        #expect(await outcomes.values.map(\.status) == [.succeeded])
    }

    @Test("@spec REMOTE-22.33: When fresh Linux setup installs selected missing agent tools, the application shall report each tool outcome before later identity or project setup failures, preserving existing installations and keeping sign-in separate.")
    func reportsToolsBeforeLaterSetupFailure() async throws {
        let ssh = RecordingSetupSSH(trustFailure: true, toolFailure: true)
        let outcomes = SetupToolOutcomes()
        let client = LinuxHostTrustRequest(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 3, count: 32).base64EncodedString())
        let plan = LinuxHostSetupPlan(destination: try .init("alias"), destinationRoot: "~/projects", projects: [], archive: .release(version: "1.0.0"), client: client, agentTools: [.codex, .claude])
        await #expect(throws: LinuxHostSetupError.self) {
            try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan, toolOutcome: { await outcomes.append($0) })
        }
        #expect(await outcomes.values.map(\.status) == [.failed, .succeeded])
        let toolCommand = try #require(await ssh.calls.first { $0.arguments.last?.contains("chatgpt.com/codex") == true })
        #expect(toolCommand.arguments.last?.contains("if command -v") == true)
        #expect(toolCommand.arguments.last?.contains("agent_path_file=") == true)
    }
    @Test("@spec REMOTE-21.8: When Linux setup installs a release, the application shall use an explicit version and architecture archive, verify its SHA-256 checksum, install a user service, and exchange only public identity over authenticated OpenSSH.")
    func releaseAndPublicTrust() async throws {
        let ssh = RecordingSetupSSH()
        let setup = LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory)
        let client = LinuxHostTrustRequest(deviceID: "mac-id", displayName: "My Mac", publicKey: Data(repeating: 3, count: 32).base64EncodedString())
        let plan = LinuxHostSetupPlan(destination: try .init("config-alias"), destinationRoot: "~/projects", projects: [], archive: .release(version: "1.2.3-beta.1"), client: client)
        let result = try await setup.run(plan: plan)
        #expect(result.openSSH.hostname == "192.0.2.44")
        #expect(result.openSSH.port == 2222)
        #expect(result.identity.port == 8801)
        let calls = await ssh.calls
        let install = try #require(calls.first { $0.arguments.last?.contains("install.sh") == true })
        #expect(install.arguments.last?.contains("graftty-linux-1.2.3-beta.1-aarch64.tar.gz") == true)
        #expect(install.arguments.last?.contains("sha256sum --check") == true)
        #expect(install.arguments.last?.contains(#"--bind-address "$bind_address" --ssh-port 8801"#) == true)
        let trust = try #require(calls.first { $0.arguments.last?.contains("trust-client") == true })
        let trustData = try #require(trust.input)
        #expect(try JSONDecoder().decode(LinuxHostTrustRequest.self, from: trustData) == client)
        #expect(trust.arguments.contains("StrictHostKeyChecking=yes"))
        #expect(trust.arguments.contains("BatchMode=yes"))
        #expect(trust.arguments.contains("config-alias"))
        #expect(trust.arguments.last?.contains(LinuxHostScripts.runnerCommand + " trust-client") == true)
        let keys = try #require(JSONSerialization.jsonObject(with: trustData) as? [String: Any])
        #expect(Set(keys.keys) == Set(["deviceID", "displayName", "publicKey"]))
    }

    @Test("@spec REMOTE-21.20: When CLI Linux auto-setup prepares a host, the application shall ensure Claude Code and Codex are available before pairing, and stop with a provider-specific error if installation fails.")
    func agentsBeforePairing() async throws {
        for failedProvider in ["", "claude", "codex"] {
            let ssh = RecordingSetupSSH(agentFailure: failedProvider)
            let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()), agentTools: [.claude, .codex], requireAgentTools: true)
            do {
                _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
                #expect(failedProvider.isEmpty)
            } catch let error as LinuxHostSetupError {
                #expect(!failedProvider.isEmpty)
                #expect(error.localizedDescription.contains(failedProvider == "claude" ? "Claude Code" : "Codex"))
                #expect(error.localizedDescription.contains("exit status 43"))
            }
            let commands = await ssh.calls.compactMap { $0.arguments.last }
            let host = try #require(commands.firstIndex { $0.contains("unpacked/install.sh") })
            let claude = try #require(commands.firstIndex { $0.contains("https://claude.ai/install.sh") })
            #expect(host < claude)
            if failedProvider != "claude" {
                let codex = try #require(commands.firstIndex { $0.contains("https://chatgpt.com/codex/install.sh") })
                #expect(claude < codex)
                if failedProvider.isEmpty {
                    let trust = try #require(commands.firstIndex { $0.contains("trust-client") })
                    #expect(codex < trust)
                }
            }
            if !failedProvider.isEmpty { #expect(!commands.contains { $0.contains("trust-client") }) }
        }
    }

    @Test("@spec REMOTE-21.9: When a development archive is selected, the application shall transfer that archive over authenticated OpenSSH without fetching a release or transferring private credentials.")
    func localArchive() async throws {
        let archive = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-dev-\(UUID().uuidString).tar.gz")
        let bytes = Data("developer tar bytes".utf8)
        try bytes.write(to: archive)
        defer { try? FileManager.default.removeItem(at: archive) }
        let ssh = RecordingSetupSSH()
        let setup = LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory)
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .local(archive), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        _ = try await setup.run(plan: plan)
        let calls = await ssh.calls
        let upload = try #require(calls.first { $0.arguments.last?.contains("cat >") == true })
        #expect(upload.input == bytes)
        let install = try #require(calls.first { $0.arguments.last?.contains("install.sh") == true })
        #expect(install.arguments.last?.contains("curl") == false)
    }

    @Test("@spec REMOTE-21.10: When Linux setup is cancelled during an OpenSSH command, the application shall terminate the bootstrap process and stop subsequent setup commands before allowing a retry.")
    func processCancellation() async throws {
        let runner = LinuxHostSSHRunner(executable: "/bin/sleep", timeout: 20)
        let task = Task { try await runner.capture(arguments: ["30"], inputFile: nil) }
        try await Task.sleep(for: .milliseconds(100))
        let started = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(started.duration(to: .now) < .seconds(3))
    }

    @Test(arguments: ["22.04", "26.04"])
    func permitsOtherUbuntuVersions(ubuntuVersion: String) async throws {
        let ssh = RecordingSetupSSH(ubuntuVersion: ubuntuVersion)
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
        #expect(await ssh.calls.contains { $0.arguments.last?.contains("unpacked/install.sh") == true })
    }

    @Test("@spec REMOTE-21.12: When a remote setup command fails, the application shall identify the operation and exit status, preserve available output, and explicitly report when no output was returned.", arguments: ["", "Installer stopped before starting the service"])
    func remoteFailureDetails(stdout: String) async throws {
        let ssh = RecordingSetupSSH(installFailure: .init(stdout: stdout, stderr: "", exitCode: 42))
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        do {
            _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
            Issue.record("Installation must fail")
        } catch let error as LinuxHostSetupError {
            let message = error.localizedDescription
            #expect(message.contains("Installing Linux host and user service"))
            #expect(message.contains("exit status 42"))
            #expect(message.contains(stdout.isEmpty ? "No output was returned" : stdout))
        }
        #expect(await ssh.calls.allSatisfy { $0.arguments.last?.contains("trust-client") != true })
    }

    @Test("@spec REMOTE-21.14: When Linux setup probes an archive, the application shall stage it privately on the configured installation data filesystem and remove only that staging directory after completion.")
    func stagingUsesInstallationFilesystem() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dataHome = root.appendingPathComponent("custom data 'home")
        let ssh = RecordingSetupSSH(dataDirectory: dataHome.path, executeStaging: true)
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/srv/projects", projects: [], archive: .release(version: "1.2.3"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        _ = try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan)
        let path = try #require(await ssh.stagingPath)
        #expect(path.hasPrefix(dataHome.path + "/graftty/releases/.setup-"))
        #expect(await ssh.stagingPermissions == 0o700)
        // Cleanup is detached from cancellation, so wait for its observable result.
        for _ in 0..<100 where FileManager.default.fileExists(atPath: path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(FileManager.default.fileExists(atPath: dataHome.path))
    }

    @Test func processTimeout() async throws {
        let runner = LinuxHostSSHRunner(executable: "/bin/sleep", timeout: 0.1)
        await #expect(throws: CLIError.self) { try await runner.capture(arguments: ["10"], inputFile: nil) }
    }

    @Test("@spec REMOTE-21.36: When Linux setup is asked for the latest published release, the application shall install the newest stable release that publishes an archive and checksum for the host architecture, and name that version in its progress.")
    func latestPublishedRelease() async throws {
        let ssh = RecordingSetupSSH()
        let records: [LinuxHostRelease.Record] = [
            .init(tag: "v0.10.0-beta.1", publishedAt: "2026-12-07", draft: false,
                  assets: ["graftty-linux-0.10.0-beta.1-aarch64.tar.gz", "graftty-linux-0.10.0-beta.1-aarch64.tar.gz.sha256"]),
            .init(tag: "v0.9.1", publishedAt: "2026-12-06", draft: false, assets: ["Graftty-0.9.1.zip"]),
            .init(tag: "v0.9.0", publishedAt: "2026-12-05", draft: false,
                  assets: ["graftty-linux-0.9.0-aarch64.tar.gz", "graftty-linux-0.9.0-aarch64.tar.gz.sha256"]),
        ]
        let setup = LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory,
                                   releases: { records })
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "~/projects", projects: [], archive: .latestRelease,
                                      client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        let messages = SetupProgressMessages()
        _ = try await setup.run(plan: plan, progress: { await messages.append($0.message) })
        let install = try #require(await ssh.calls.first { $0.arguments.last?.contains("install.sh") == true })
        #expect(install.arguments.last?.contains("/v0.9.0/graftty-linux-0.9.0-aarch64.tar.gz") == true)
        #expect(await messages.values.contains { $0.contains("0.9.0") })

        let none = LinuxHostSetup(executor: SetupConfigExecutor(), ssh: RecordingSetupSSH(), skillHome: FileManager.default.temporaryDirectory,
                                  releases: { [] })
        await #expect(throws: LinuxHostSetupError.self) { try await none.run(plan: plan) }
    }

    @Test("@spec REMOTE-21.37: When the Linux setup sheet opens in a development, nightly, or CI build, the application shall leave the release version blank so setup installs the latest published release, and prefill the app version otherwise.")
    func setupDefaultVersion() {
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: "0.9.0") == "0.9.0")
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: "0.8.5-alpha.2") == "0.8.5-alpha.2")
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: "0.0.0-dev.push-a043b4c5") == "")
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: "1.0.0-nightly.3") == "")
        // A locally signed build, as docs/release/README.md builds one.
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: "0.0.0-local") == "")
        #expect(LinuxHostRelease.setupDefaultVersion(appVersion: nil) == "")
        #expect(LinuxHostArchive(version: "") == .latestRelease)
        #expect(LinuxHostArchive(version: " 0.9.0 ") == .release(version: "0.9.0"))
    }

    @Test("@spec REMOTE-21.38: If a release archive download fails, then the application shall report that the version may have no published Linux archive for the host architecture and suggest the latest release.")
    func missingReleaseArchive() {
        let script = LinuxHostScripts.install(staging: "/tmp/s", archiveURL: URL(string: "https://example.com/a.tar.gz")!)
        #expect(script.contains("GRAFTTY_RELEASE_DOWNLOAD_FAILED"))
        let message = LinuxHostSetupError.remoteFailure("GRAFTTY_RELEASE_DOWNLOAD_FAILED\ncurl: (22) The requested URL returned error: 404").errorDescription ?? ""
        #expect(message.contains("published Linux archive"))
        #expect(message.contains("latest"))
        // setup-linux requires --version or --archive, so a blank version is not an option there.
        #expect(!message.contains("blank"))
    }

    @Test func cancellingLatestReleaseLookupCancelsSetup() async throws {
        struct LookupFailed: Error {}
        // URLSession reports a cancelled request as its own error, not CancellationError.
        let setup = LinuxHostSetup(executor: SetupConfigExecutor(), ssh: RecordingSetupSSH(), skillHome: FileManager.default.temporaryDirectory,
                                   releases: { withUnsafeCurrentTask { $0?.cancel() }; throw LookupFailed() })
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "~/projects", projects: [], archive: .latestRelease,
                                      client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()))
        let task = Task { try await setup.run(plan: plan) }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func invalidIdentityStopsBeforeBootstrap() async throws {
        let ssh = RecordingSetupSSH()
        let plan = LinuxHostSetupPlan(destination: try .init("host"), destinationRoot: "/tmp/projects", projects: [], archive: .release(version: "latest"), client: .init(deviceID: "mac", displayName: "Mac", publicKey: "private-key-is-not-allowed"))
        await #expect(throws: LinuxHostIdentityError.self) { try await LinuxHostSetup(executor: SetupConfigExecutor(), ssh: ssh, skillHome: FileManager.default.temporaryDirectory).run(plan: plan) }
        #expect(await ssh.calls.isEmpty)
    }
}

private struct SetupConfigExecutor: CLIExecutor {
    var disabledClaudePlugin = false
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        if args == ["plugin", "list", "--json"] {
            let json = command == "codex" ? #"{"installed":[]}"# :
                disabledClaudePlugin ? #"[{"id":"violet@flowers","scope":"user","enabled":false}]"# : "[]"
            return .init(stdout: json, stderr: "", exitCode: 0)
        }
        if args == ["plugin", "marketplace", "list", "--json"] { return .init(stdout: "[]", stderr: "", exitCode: 0) }
        #expect(command == "/usr/bin/ssh")
        #expect(args.first == "-G")
        return .init(stdout: "hostname 192.0.2.44\nuser developer\nport 2222\n", stderr: "", exitCode: 0)
    }
    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        try await run(command: command, args: args, at: directory)
    }
}

private actor RecordingSetupSSH: LinuxHostSSHExecuting {
    struct Call: Sendable { let arguments: [String]; let input: Data? }
    private(set) var calls: [Call] = []
    private let ubuntuVersion: String
    private let installFailure: CLIOutput?
    private let agentFailure: String
    private let dataDirectory: String
    private let executeStaging: Bool
    private let trustFailure: Bool
    private let toolFailure: Bool
    private let toolOutput: CLIOutput?
    private(set) var stagingPath: String?
    private(set) var stagingPermissions: Int?
    init(ubuntuVersion: String = "24.04", agentFailure: String = "", installFailure: CLIOutput? = nil, dataDirectory: String = "/home/developer/.local/share", executeStaging: Bool = false, trustFailure: Bool = false, toolFailure: Bool = false, toolOutput: CLIOutput? = nil) {
        self.ubuntuVersion = ubuntuVersion
        self.agentFailure = agentFailure
        self.installFailure = installFailure
        self.dataDirectory = dataDirectory
        self.executeStaging = executeStaging
        self.trustFailure = trustFailure
        self.toolFailure = toolFailure
        self.toolOutput = toolOutput
    }
    func capture(arguments: [String], inputFile: URL?) async throws -> CLIOutput {
        calls.append(.init(arguments: arguments, input: try inputFile.map { try Data(contentsOf: $0) }))
        let command = arguments.last ?? ""
        if command.contains("/etc/os-release") { return .init(stdout: "ubuntu\n\(ubuntuVersion)\naarch64\n/home/developer\n\(dataDirectory)\n", stderr: "", exitCode: 0) }
        if command.contains("mktemp -d"), command.contains(".setup-XXXXXXXX") {
            if executeStaging {
                let result = try await CLIRunner().run(command: "/bin/sh", args: ["-c", command], at: NSHomeDirectory())
                let path = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                stagingPath = path
                stagingPermissions = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
                return result
            }
            return .init(stdout: dataDirectory + "/graftty/releases/.setup-test1234\n", stderr: "", exitCode: 0)
        }
        if executeStaging, command.hasPrefix("/bin/sh -c 'rm -rf --") {
            return try await CLIRunner().run(command: "/bin/sh", args: ["-c", command], at: NSHomeDirectory())
        }
        if command.contains("unpacked/install.sh"), let installFailure { return installFailure }
        if !agentFailure.isEmpty, command.contains(agentFailure == "claude" ? "https://claude.ai/install.sh" : "https://chatgpt.com/codex/install.sh") {
            return .init(stdout: "", stderr: "Installer failed", exitCode: 43)
        }
        if command.contains("chatgpt.com/codex"), toolFailure { return .init(stdout: "", stderr: "Codex download failed", exitCode: 42) }
        if command.contains("chatgpt.com/codex"), let toolOutput { return toolOutput }
        if command.contains("--plugins-from-stdin") { return .init(stdout: "[]", stderr: "", exitCode: 0) }
        if command.contains("trust-client") {
            if trustFailure { return .init(stdout: "invalid identity JSON", stderr: "", exitCode: 0) }
            let identity = LinuxHostIdentity(deviceID: "linux", displayName: "Ubuntu", publicKey: Data(repeating: 2, count: 32).base64EncodedString(), port: 8801)
            return .init(stdout: String(decoding: try JSONEncoder().encode(identity), as: UTF8.self), stderr: "", exitCode: 0)
        }
        return .init(stdout: "", stderr: "", exitCode: 0)
    }
}

private actor SetupProgressMessages {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

private actor SetupToolOutcomes {
    private(set) var values: [LinuxHostComponentOutcome] = []
    func append(_ value: LinuxHostComponentOutcome) { values.append(value) }
}

struct LinuxHostCompatibilityTests {
    @Test("@spec REMOTE-21.13: When Linux setup stages an archive, the application shall verify its runner, CLI, and terminal binaries can execute before invoking the installer, and report incompatible binaries without changing the installed service.", arguments: ["none", "graftty-runner", "graftty", "zmx"])
    func checksBinariesBeforeInstallation(failingBinary: String) async throws {
        let result = try await runInstallFixture(failingBinary: failingBinary)
        let output = result.output
        if failingBinary == "none" {
            #expect(output.exitCode == 0)
            #expect(result.installed)
        } else {
            #expect(output.exitCode != 0)
            #expect(output.stderr.contains("GRAFTTY_INCOMPATIBLE:" + failingBinary))
            #expect(output.stderr.contains("47"))
            #expect(!result.installed)
            #expect(result.lingerCalls.isEmpty)
        }
    }

    @Test("@spec REMOTE-21.29: If a staged Linux archive has no graftty-runner executable, then the application shall report that the archive predates the runner rename, rather than a CPU or library incompatibility, without changing the installed service.")
    func rejectsArchivesFromBeforeTheRename() async throws {
        let result = try await runInstallFixture(archiveCommands: ["graftty-host", "graftty", "zmx"])
        #expect(result.output.exitCode != 0)
        #expect(!result.installed)
        #expect(result.lingerCalls.isEmpty)
        let message = LinuxHostSetupError.remoteFailure(result.output.stderr).localizedDescription
        #expect(message.contains("predates graftty-runner"))
        #expect(!message.contains("CPU architecture"))
    }

    @Test("@spec REMOTE-21.15: When Linux setup installs a user service, the application shall enable and verify lingering for the authenticated user without interactive authorization, or stop before installation with an actionable administrator command.", arguments: ["enabled", "enables", "denied", "no-effect"])
    func ensuresLingeringBeforeInstallation(mode: String) async throws {
        let result = try await runInstallFixture(lingerMode: mode)
        #expect(result.output.stdout.isEmpty)
        #expect(result.lingerCalls.contains("show-user --property=Linger --value -- fixture-user"))
        if mode == "enabled" || mode == "enables" {
            #expect(result.output.exitCode == 0)
            #expect(result.installed)
        } else {
            #expect(result.output.exitCode != 0)
            #expect(!result.installed)
            #expect(result.output.stderr.contains("GRAFTTY_LINGER_REQUIRED:"))
            let message = LinuxHostSetupError.remoteFailure(result.output.stderr).localizedDescription
            #expect(message.contains("sudo loginctl enable-linger fixture-user"))
        }
        #expect(result.lingerCalls.contains("--no-ask-password enable-linger -- fixture-user") == (mode != "enabled"))
    }

    private func runInstallFixture(failingBinary: String = "none", lingerMode: String = "enabled", archiveCommands: [String] = ["graftty-runner", "graftty", "zmx"]) async throws -> (output: CLIOutput, installed: Bool, lingerCalls: String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let staging = root.appendingPathComponent("staging")
        let tools = root.appendingPathComponent("tools")
        for directory in [source.appendingPathComponent("bin"), staging, tools] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        func executable(_ path: URL, _ body: String) throws {
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: path)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        }
        // Only the finite fixture commands run here; timeout's deadline behavior
        // is provided by coreutils on the destination.
        try executable(tools.appendingPathComponent("timeout"), "shift 2; exec \"$@\"")
        try executable(tools.appendingPathComponent("id"), "test \"$*\" = -un || exit 99; echo fixture-user")
        let calls = LinuxHostScripts.quote(root.appendingPathComponent("linger-calls").path)
        let state = LinuxHostScripts.quote(root.appendingPathComponent("linger-state").path)
        try executable(tools.appendingPathComponent("loginctl"), """
        printf '%s\\n' "$*" >> \(calls)
        case "$*" in
          'show-user --property=Linger --value -- fixture-user')
            if test \(LinuxHostScripts.quote(lingerMode)) = enabled || test -f \(state); then echo yes; else echo no; fi ;;
          '--no-ask-password enable-linger -- fixture-user')
            echo 'authorization output must not escape'
            case \(LinuxHostScripts.quote(lingerMode)) in
              denied) echo 'Access denied' >&2; exit 1 ;;
              enables) touch \(state) ;;
            esac ;;
          *) exit 99 ;;
        esac
        """)
        for name in archiveCommands {
            try executable(source.appendingPathComponent("bin/" + name), name == failingBinary ? "exit 47" : "exit 0")
        }
        let marker = root.appendingPathComponent("installed")
        try executable(source.appendingPathComponent("install.sh"), "touch " + LinuxHostScripts.quote(marker.path))
        _ = try await CLIRunner().run(command: "/usr/bin/tar", args: ["-czf", staging.appendingPathComponent("archive.tar.gz").path, "-C", source.path, "."], at: root.path)
        let script = "PATH=" + LinuxHostScripts.quote(tools.path) + ":\"$PATH\"\n" + LinuxHostScripts.install(staging: staging.path, archiveURL: nil)
        let output = try await CLIRunner().capture(command: "/bin/sh", args: ["-c", script], at: root.path)
        return (output, FileManager.default.fileExists(atPath: marker.path),
                (try? String(contentsOf: root.appendingPathComponent("linger-calls"), encoding: .utf8)) ?? "")
    }
}
