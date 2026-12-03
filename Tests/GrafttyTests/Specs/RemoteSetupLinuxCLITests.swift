import Foundation
import Testing
@testable import GrafttyCLI
import GrafttyKit
import GrafttyProtocol

struct RemoteSetupLinuxCLITests {
    @Test("@spec REMOTE-21.28: The CLI shall accept graftty remote add-runner as another name for graftty remote setup-linux.")
    func addRunnerIsAnAlias() throws {
        let command = try #require(GrafttyCLI.parseAsRoot(["remote", "add-runner", "developer@host", "--version", "1.2.3"]) as? RemoteSetupLinux)
        #expect(command.destination == "developer@host")
        #expect(command.version == "1.2.3")
    }

    @Test("@spec REMOTE-21.31: When graftty remote add or its add-runner alias receives an invite, the CLI shall redeem it through the running app instead of installing over SSH.")
    func addRunnerAcceptsAnInvite() throws {
        let invite = RunnerInvite(identity: LinuxHostIdentity(deviceID: "runner", displayName: "Runner",
            publicKey: Data(repeating: 2, count: 32).base64EncodedString(), port: 8801),
            endpoint: .init(address: "fixture", port: 8801), secret: Data(repeating: 3, count: 32),
            expiresAt: Date(timeIntervalSince1970: 1_900_000_000))
        let command = try #require(GrafttyCLI.parseAsRoot(["remote", "add-runner", invite.encoded()]) as? RemoteSetupLinux)
        #expect(command.invite == invite)
        #expect((try GrafttyCLI.parseAsRoot(["remote", "add", invite.encoded()]) as? RemoteSetupLinux)?.invite == invite)
        #expect(throws: (any Error).self) {
            _ = try GrafttyCLI.parseAsRoot(["remote", "add-runner", invite.encoded(), "--version", "1.2.3"])
        }
        #expect(throws: (any Error).self) { _ = try GrafttyCLI.parseAsRoot(["remote", "add-runner", "graftty-invite-1:broken"]) }
    }

    /// A Mac's invite comes from its Settings, so redeem errors for one must not
    /// send the user to graftty-runner.
    @Test("@spec REMOTE-33.39: When graftty remote add-runner fails to redeem an invite, the application shall name the host as a Mac or a runner according to the invite.")
    func inviteErrorsNameTheKindOfHost() {
        let mac = RemoteSetupLinux.InviteWording(.mac)
        for message in [mac.expired, mac.mismatch, mac.refused, mac.unreachable] {
            #expect(!message.contains("runner"))
        }
        #expect(mac.expired.contains("Settings"))
        let runner = RemoteSetupLinux.InviteWording(.linux)
        #expect(runner.expired.contains("graftty-runner invite"))
        #expect(runner.refused.contains("graftty-runner invite"))
    }

    @Test("@spec REMOTE-21.32: When graftty remote setup-linux prints its JSON result, the CLI shall omit the runner's Tailcat endpoint.")
    func jsonOutputOmitsTheTailcatEndpoint() throws {
        let json = #"{"destination":"alias","identity":{"deviceID":"dev","displayName":"Linux","port":8801,"publicKey":"key","tailcatEndpoint":{"address":"fixture-secret-address","port":8801}},"openSSH":{"hostname":"h","port":22,"user":"u"},"projectPaths":["/home/u/app"],"toolOutcomes":[]}"#
        let result = try JSONDecoder().decode(LinuxHostSetupResult.self, from: Data(json.utf8))
        #expect(result.identity.tailcatEndpoint != nil)
        let printed = String(decoding: try JSONEncoder().encode(RemoteSetupLinux.SetupOutput(host: result, connectionRequested: true)), as: UTF8.self)
        #expect(!printed.contains("fixture-secret-address"))
        #expect(!printed.contains("tailcatEndpoint"))
        #expect(printed.contains(#""deviceID":"dev""#))
        #expect(printed.contains(#""connectionRequested":true"#))
    }

    @Test("@spec REMOTE-21.22: When graftty remote setup-linux runs, the CLI shall require an explicit release or archive, resolve selected repositories and branches, and reuse Linux setup with the running Mac app's public identity.")
    func parsesAndResolvesProjectPlan() async throws {
        let command = try #require(GrafttyCLI.parseAsRoot([
            "remote", "setup-linux", "developer@host", "--version", "1.2.3",
            "--project", "/tmp/repo", "--project-root", "~/code", "--json"
        ]) as? RemoteSetupLinux)
        let client = LinuxHostTrustRequest(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString())
        let plan = try await command.makePlan(client: client, executor: SetupProjectExecutor())
        #expect(plan.client == client)
        #expect(plan.destination.value == "developer@host")
        #expect(plan.destinationRoot == "~/code")
        #expect(plan.archive == .release(version: "1.2.3"))
        #expect(plan.projects == [.init(localPath: "/canonical/project", branch: "feature", directoryName: "project")])
        #expect(plan.agentTools == [.claude, .codex])
        #expect(plan.requireAgentTools)
        #expect(command.json)
    }

    @Test(arguments: [[], ["--version", "1.2.3", "--archive", "/tmp/archive"], ["--version", "1.2.3", "--branch", "feature"]])
    func rejectsAmbiguousOptions(options: [String]) {
        #expect(throws: (any Error).self) { _ = try GrafttyCLI.parseAsRoot(["remote", "setup-linux", "host"] + options) }
    }

    @Test("@spec REMOTE-21.25: When CLI Linux setup is cancelled while resolving a project, the application shall stop before subsequent Git probes or remote setup commands.")
    func cancellationStopsProjectProbes() async throws {
        let command = try #require(GrafttyCLI.parseAsRoot(["remote", "setup-linux", "host", "--version", "1.2.3", "--project", "/tmp/repo"]) as? RemoteSetupLinux)
        let task = Task {
            try await command.makePlan(client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()), executor: SetupProjectExecutor(cancelAfterRoot: true))
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func explicitBranchAndArchive() async throws {
        let command = try #require(GrafttyCLI.parseAsRoot(["remote", "setup-linux", "host", "--archive", "./archive.tar.gz", "--project", "/tmp/repo", "--branch", "other"]) as? RemoteSetupLinux)
        let plan = try await command.makePlan(client: .init(deviceID: "mac", displayName: "Mac", publicKey: Data(repeating: 1, count: 32).base64EncodedString()), executor: SetupProjectExecutor())
        #expect(plan.projects.first?.branch == "other")
        guard case .local(let archive) = plan.archive else { Issue.record("Expected local archive"); return }
        #expect(archive.isFileURL)
        #expect(archive.path.hasSuffix("/archive.tar.gz"))
    }
}

private struct SetupProjectExecutor: CLIExecutor {
    var cancelAfterRoot = false
    func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
        #expect(command == "git")
        switch args {
        case ["rev-parse", "--show-toplevel"]:
            if cancelAfterRoot { withUnsafeCurrentTask { $0?.cancel() } }
            return .init(stdout: "/canonical/project\n", stderr: "", exitCode: 0)
        case ["symbolic-ref", "--quiet", "--short", "HEAD"]:
            #expect(!cancelAfterRoot)
            return .init(stdout: "feature\n", stderr: "", exitCode: 0)
        default: Issue.record("Unexpected Git command: \(args)"); return .init(stdout: "", stderr: "", exitCode: 1)
        }
    }
    func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput { try await run(command: command, args: args, at: directory) }
}
