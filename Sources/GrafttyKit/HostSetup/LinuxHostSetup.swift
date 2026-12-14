#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation
import GrafttyProtocol

public struct LinuxHostSetup: Sendable {
    private let executor: any CLIExecutor
    private let ssh: any LinuxHostSSHExecuting
    private let providerExecutor: (any CLIExecutor)?
    private let skillHome: URL
    private let skillEnvironment: [String: String]
    private let releases: @Sendable () async throws -> [LinuxHostRelease.Record]

    public init(executor: (any CLIExecutor)? = nil, ssh: any LinuxHostSSHExecuting = LinuxHostSSHRunner()) {
        self.init(executor: executor, ssh: ssh, skillHome: FileManager.default.homeDirectoryForCurrentUser,
                  skillEnvironment: ProcessInfo.processInfo.environment)
    }

    init(executor: (any CLIExecutor)?, ssh: any LinuxHostSSHExecuting, skillHome: URL,
         skillEnvironment: [String: String] = [:],
         releases: @escaping @Sendable () async throws -> [LinuxHostRelease.Record] = { try await LinuxHostRelease.published() }) {
        self.releases = releases
        self.executor = executor ?? LinuxHostSetupLocalRunner()
        self.ssh = ssh
        self.providerExecutor = executor
        self.skillHome = skillHome
        self.skillEnvironment = skillEnvironment
    }

    public func run(
        plan: LinuxHostSetupPlan,
        toolOutcome: @escaping @Sendable (LinuxHostComponentOutcome) async -> Void = { _ in },
        progress: @escaping @Sendable (LinuxHostSetupProgress) async -> Void = { _ in }
    ) async throws -> LinuxHostSetupResult {
        try plan.client.validate()
        try Self.validateProjects(plan.projects, destinationRoot: plan.destinationRoot)
        var version: String?
        switch plan.archive {
        case .release(let value):
            guard Self.validVersion(value) else { throw LinuxHostSetupError.invalidPlan("Enter a published release version, such as 1.2.3 or 1.2.3-beta.1.") }
            version = value
        case .latestRelease:
            version = nil
        case .local(let file):
            guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path) else {
                throw LinuxHostSetupError.invalidPlan("Choose a readable local Linux release archive.")
            }
            version = nil
        }
        let total = 6 + plan.projects.count * 2
        await progress(.init(message: "Checking SSH destination and Linux dependencies", completed: 0, total: total))
        try Task.checkCancellation()
        let config = try await executor.run(command: "/usr/bin/ssh", args: ["-G", "--", plan.destination.value], at: NSHomeDirectory(), timeout: .seconds(15))
        let resolved = try LinuxHostResolvedSSH.parse(config.stdout)
        let platform = try LinuxHostPlatform.parse(try await remote(plan.destination, operation: "Checking SSH destination and Linux dependencies", command: LinuxHostScripts.detect).stdout)
        if plan.archive == .latestRelease {
            await progress(.init(message: "Finding the latest published Linux release", completed: 0, total: total))
            let records: [LinuxHostRelease.Record]
            do { records = try await self.releases() }
            catch is CancellationError { throw CancellationError() }
            catch {
                // URLSession reports a cancelled request as URLError, not CancellationError.
                try Task.checkCancellation()
                throw LinuxHostSetupError.invalidPlan("Could not load published Graftty releases from GitHub. Check this Mac's network access, or enter a release version.")
            }
            guard let release = try LinuxHostRelease.select(from: records, architecture: platform.architecture) else {
                throw LinuxHostSetupError.invalidPlan("No published Graftty release has a Linux archive for \(platform.architecture). Choose a development archive instead.")
            }
            version = release.version
        }
        let root = plan.destinationRoot.hasPrefix("~/")
            ? platform.homeDirectory + String(plan.destinationRoot.dropFirst()) : plan.destinationRoot
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-linux-setup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: local) }
        // Validate and snapshot every project before modifying the Linux host.
        // Existing remote project registrations are harmless on a retry.
        var snapshots: [LinuxHostRepositorySnapshot] = []
        for (index, project) in plan.projects.enumerated() {
            await progress(.init(message: "Preparing committed history for \(project.directoryName)", completed: 1, total: total))
            snapshots.append(try await Self.prepareBundle(project: project, output: local.appendingPathComponent("\(index).bundle"), executor: executor))
        }
        // Probe on the install filesystem: /tmp may deliberately be noexec.
        let releases = platform.dataDirectory.replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression) + "/graftty/releases"
        let stagingPrefix = releases + "/.setup-"
        let stagingCommand = "umask 077; mkdir -p -- " + LinuxHostScripts.quote(releases)
            + " && mktemp -d " + LinuxHostScripts.quote(stagingPrefix + "XXXXXXXX")
        let staging = try await remote(plan.destination, operation: "Creating remote staging directory", command: stagingCommand).stdout.trimmingCharacters(in: .newlines)
        let suffix = staging.dropFirst(stagingPrefix.count)
        guard staging.hasPrefix(stagingPrefix), suffix.count == 8,
              suffix.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            throw LinuxHostSetupError.invalidPlan("The Linux host returned an invalid temporary directory.")
        }
        defer {
            let ssh = self.ssh
            let arguments = Self.sshArguments(plan.destination, command: "rm -rf -- \(LinuxHostScripts.quote(staging))")
            // A detached cleanup doesn't inherit cancellation. Only this run's
            // private mktemp directory is removed; repositories remain intact.
            Task.detached { _ = try? await ssh.capture(arguments: arguments, inputFile: nil) }
        }
        await progress(.init(message: version.map { "Installing Graftty \($0) host and user service" } ?? "Installing Linux host and user service", completed: 1, total: total))
        let archiveURL = version.map { LinuxHostRelease(version: $0, architecture: platform.architecture).archiveURL }
        if case .local(let archive) = plan.archive {
            _ = try await remote(plan.destination, operation: "Uploading development archive", command: "umask 077; cat > \(LinuxHostScripts.quote(staging + "/archive.tar.gz"))", inputFile: archive)
        }
        _ = try await remote(plan.destination, operation: "Installing Linux host and user service", command: LinuxHostScripts.install(staging: staging, archiveURL: archiveURL))
        var toolOutcomes: [LinuxHostComponentOutcome] = []
        for tool in plan.agentTools {
            guard let provider = tool.agent else { continue }
            await progress(.init(message: "Installing missing \(tool.title)", completed: 2, total: total))
            do {
                _ = try await remote(plan.destination, operation: "Installing missing \(tool.title)", command: LinuxHostScripts.ensureAgentCLI(provider: provider, staging: staging))
                await progress(.init(message: "Copying \(tool.title) configuration", completed: 2, total: total))
                let message = try await Self.syncPlugins(provider, overwriteExistingSkills: plan.overwriteExistingSkills,
                    providerExecutor: providerExecutor, skillHome: skillHome, skillEnvironment: skillEnvironment, temporary: local) { file in
                    try await remote(plan.destination, operation: "Copying provider configuration",
                        command: LinuxHostScripts.runnerCommand + " setup --plugins-from-stdin", inputFile: file)
                }
                toolOutcomes.append(.init(component: tool, status: .succeeded, message: "\(tool.title) is available." + message))
            } catch is CancellationError { throw CancellationError() }
            catch {
                let diagnostic = error.localizedDescription
                let message = diagnostic.utf8.count <= 8192 ? diagnostic
                    : String(decoding: diagnostic.utf8.prefix(2048), as: UTF8.self)
                        + "\n[... truncated ...]\n"
                        + String(decoding: diagnostic.utf8.suffix(6144), as: UTF8.self)
                let outcome = LinuxHostComponentOutcome(component: tool, status: .failed, message: message)
                toolOutcomes.append(outcome)
                if plan.requireAgentTools {
                    await toolOutcome(outcome)
                    throw error
                }
            }
            if let outcome = toolOutcomes.last { await toolOutcome(outcome) }
        }
        await progress(.init(message: "Exchanging Graftty public identities", completed: 2, total: total))
        let trustFile = local.appendingPathComponent("trust.json")
        try JSONEncoder().encode(plan.client).write(to: trustFile, options: .atomic)
        let response = try await remote(plan.destination, operation: "Exchanging Graftty public identities", command: LinuxHostScripts.runnerCommand + " trust-client --stdin --json", inputFile: trustFile)
        let identity: LinuxHostIdentity
        do { identity = try JSONDecoder().decode(LinuxHostIdentity.self, from: Data(response.stdout.utf8)) }
        catch { throw LinuxHostSetupError.invalidPlan("The Linux host returned invalid identity JSON. Check that the archive matches the Mac's Graftty version.") }
        try identity.validate()
        var paths: [String] = []
        for (index, project) in plan.projects.enumerated() {
            let path = root + "/" + project.directoryName
            let bundle = staging + "/\(index).bundle"
            await progress(.init(message: "Importing committed history for \(project.directoryName)", completed: 5 + index * 2, total: total))
            _ = try await remote(plan.destination, operation: "Uploading committed project history", command: "umask 077; cat > \(LinuxHostScripts.quote(bundle))", inputFile: local.appendingPathComponent("\(index).bundle"))
            _ = try await remote(plan.destination, operation: "Importing committed project history", command: LinuxHostScripts.importRepository(bundle: bundle, destination: path, snapshot: snapshots[index]))
            await progress(.init(message: "Registering \(project.directoryName)", completed: 6 + index * 2, total: total))
            _ = try await remote(plan.destination, operation: "Registering project", command: LinuxHostScripts.runnerCommand + " project add \(LinuxHostScripts.quote(path)) --json")
            paths.append(path)
        }
        try Task.checkCancellation()
        await progress(.init(message: "Connecting to Linux Graftty", completed: total - 1, total: total))
        return LinuxHostSetupResult(identity: identity, openSSH: resolved, destination: plan.destination, projectPaths: paths, toolOutcomes: toolOutcomes)
    }

    static func syncPlugins(
        _ provider: TeamHookRuntime,
        overwriteExistingSkills: Bool,
        providerExecutor: (any CLIExecutor)?,
        skillHome: URL,
        skillEnvironment: [String: String],
        temporary: URL,
        send: (URL) async throws -> CLIOutput
    ) async throws -> String {
        do {
            let cli: any CLIExecutor
            if let providerExecutor { cli = providerExecutor } else { cli = try await RemoteProjectEnvironment.executor() }
            var (profile, sourceIssues) = try await RemoteProjectEnvironment.capturePlugins(provider, executor: cli, skillHome: skillHome, skillEnvironment: skillEnvironment)
            if overwriteExistingSkills { profile.overwriteExistingSkills = true }
            var skipped = sourceIssues
            if profile.hasConfiguration {
                let bytes = try JSONEncoder().encode(profile)
                guard bytes.count <= RemoteProjectEnvironment.maximumBytes else { throw RemoteSkillError("The plugin profile exceeds the transfer limit.") }
                let file = temporary.appendingPathComponent(provider.rawValue + "-plugins-" + UUID().uuidString + ".json")
                try bytes.write(to: file, options: .withoutOverwriting)
                let output = try await send(file)
                skipped += try JSONDecoder().decode([ClaudeProfileSkippedSkill].self, from: Data(output.stdout.utf8))
            }
            if skipped.isEmpty {
                guard profile.hasConfiguration else { return "" }
                return overwriteExistingSkills ? " Updated user skills and plugin settings." : " Copied user skills and plugin settings."
            }
            let details = skipped.prefix(12).map { "\($0.name): \($0.reason)" }.joined(separator: "\n")
            let extra = skipped.count > 12 ? "\nAnd \(skipped.count - 12) more." : ""
            return "\n\(details)\(extra)"
        } catch is CancellationError { throw CancellationError() }
        catch let error as CLIError {
            if case .timedOut = error { throw error }
            return " Configuration copy did not finish. Check the provider on both hosts and the installed runner version, then retry."
        }
        catch { return " Configuration copy did not finish. Check the provider on both hosts and the installed runner version, then retry." }
    }

    private func remote(_ destination: LinuxHostDestination, operation: String, command: String, inputFile: URL? = nil) async throws -> CLIOutput {
        try Task.checkCancellation()
        let output = try await ssh.capture(arguments: Self.sshArguments(destination, command: command), inputFile: inputFile)
        try Task.checkCancellation()
        guard output.exitCode == 0 else {
            let details = [output.stderr, output.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            let diagnostic = details.isEmpty ? "No output was returned by the remote command." : details
            throw LinuxHostSetupError.remoteFailure("\(operation) failed (exit status \(output.exitCode)).\n\(diagnostic)")
        }
        return output
    }

    static func sshArguments(_ destination: LinuxHostDestination, command: String) -> [String] {
        ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=15",
         "-o", "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2", "--", destination.value,
         "/bin/sh -c " + LinuxHostScripts.quote(command)]
    }

    static func validVersion(_ value: String) -> Bool {
        value.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9]+(?:[.-][A-Za-z0-9]+)*)?$"#, options: .regularExpression) != nil
    }

    public static func validateProjects(_ projects: [LinuxHostProject], destinationRoot: String) throws {
        guard destinationRoot.hasPrefix("/") || destinationRoot.hasPrefix("~/"),
              !destinationRoot.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw LinuxHostSetupError.invalidPlan("Enter an absolute Linux project root or a path starting with ~/.")
        }
        var names = Set<String>()
        for project in projects {
            guard project.localPath.hasPrefix("/"), !project.branch.isEmpty,
                  !project.directoryName.isEmpty, project.directoryName != ".", project.directoryName != "..",
                  !project.directoryName.contains("/"), !project.directoryName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  names.insert(project.directoryName).inserted else {
                throw LinuxHostSetupError.invalidPlan("Each selected project needs a local repository, branch, and unique destination folder name.")
            }
        }
    }

    static func validateOrigin(_ origin: String) throws {
        guard origin.utf8.first != 0x2D else {
            throw LinuxHostSetupError.invalidPlan("The origin URL cannot start with a hyphen.")
        }
        let url = URLComponents(string: origin)
        if let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
           url.user != nil || url.password != nil || url.query != nil || url.fragment != nil {
            throw LinuxHostSetupError.invalidPlan("The origin URL contains credentials or URL parameters. Remove private credentials from the local origin before importing.")
        }
        if url?.password != nil {
            throw LinuxHostSetupError.invalidPlan("The origin URL contains a password. Remove it before importing.")
        }
        let lowercaseOrigin = origin.lowercased()
        if ["ssh://", "git+ssh://", "ssh+git://"].contains(where: { lowercaseOrigin.hasPrefix($0) }) {
            guard let url, let host = url.host, !host.isEmpty, host.utf8.first != 0x2D,
                  url.user.map({ user in
                      user.utf8.first != 0x2D && user.range(of: #"\A[A-Za-z0-9._-]+\z"#, options: .regularExpression) != nil
                  }) ?? true else {
                throw LinuxHostSetupError.invalidPlan("The SSH origin contains an invalid hostname or username.")
            }
        }
    }

    static func prepareBundle(project: LinuxHostProject, output: URL, executor: any CLIExecutor) async throws -> LinuxHostRepositorySnapshot {
        try Task.checkCancellation()
        let originOutput = try await executor.capture(command: "git", args: ["config", "--get", "remote.origin.url"], at: project.localPath, timeout: .seconds(15))
        guard originOutput.exitCode == 0 || originOutput.exitCode == 1 else {
            throw LinuxHostSetupError.invalidPlan("Could not read \(project.directoryName)'s origin URL.")
        }
        let origin = originOutput.exitCode == 0 ? originOutput.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        if let origin { try validateOrigin(origin) }
        let history = try await writeCommittedHistory(project: project, output: output, executor: executor)
        let source = URL(fileURLWithPath: project.localPath).resolvingSymlinksInPath().standardizedFileURL.path
        let key = SHA256.hash(data: Data((source + "\n" + (origin ?? "")).utf8)).map { String(format: "%02x", $0) }.joined()
        let author = try await RemoteProjectEnvironment.captureAuthor(at: project.localPath, executor: executor)
        return LinuxHostRepositorySnapshot(branch: project.branch, commit: history.commit, origin: origin, importKey: key, author: author, shallowCommits: history.shallowCommits)
    }

    struct CommittedHistory: Sendable {
        let commit: String
        let shallowCommits: [String]
    }

    static func validCommitOID(_ value: String, expectedLength: Int? = nil) -> Bool {
        let count = value.utf8.count
        guard expectedLength.map({ count == $0 }) ?? [40, 64].contains(count) else { return false }
        return value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func validShallowCommits(_ commits: [String], commitLength: Int) -> Bool {
        commits.count <= 10_000 && commits.allSatisfy { validCommitOID($0, expectedLength: commitLength) }
    }

    /// The bundle contains only local branch and tag history. A paired copy
    /// restores the reviewed origin independently of the source Git config.
    static func writeCommittedHistory(project: LinuxHostProject, output: URL, executor: any CLIExecutor, selectedBranchOnly: Bool = false) async throws -> CommittedHistory {
        try Task.checkCancellation()
        _ = try await executor.run(command: "git", args: ["check-ref-format", "refs/heads/" + project.branch], at: project.localPath, timeout: .seconds(15))
        let commit = try await executor.run(command: "git", args: ["rev-parse", "--verify", "refs/heads/\(project.branch)^{commit}"], at: project.localPath, timeout: .seconds(15)).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validCommitOID(commit) else {
            throw LinuxHostSetupError.invalidPlan("Could not verify \(project.directoryName)'s selected branch commit.")
        }
        let shallowCommits = try await readShallowCommits(project: project, commitLength: commit.utf8.count, selectedBranchOnly: selectedBranchOnly, executor: executor)
        _ = try await executor.run(command: "git", args: ["bundle", "create", output.path] + (selectedBranchOnly ? ["refs/heads/" + project.branch] : ["--branches", "--tags"]), at: project.localPath, timeout: .seconds(300))
        // A concurrent local commit must not silently change the selected branch
        // between snapshot and bundle creation. Inspect the bundle itself.
        let heads = try await executor.run(command: "git", args: ["bundle", "list-heads", output.path, "refs/heads/" + project.branch], at: project.localPath, timeout: .seconds(15))
        guard heads.stdout.split(separator: "\n").contains(Substring(commit + " refs/heads/" + project.branch)) else {
            throw LinuxHostSetupError.invalidPlan("\(project.directoryName)'s selected branch changed during setup. Retry to capture its new commit.")
        }
        try Task.checkCancellation()
        return CommittedHistory(commit: commit, shallowCommits: shallowCommits)
    }

    private static func readShallowCommits(project: LinuxHostProject, commitLength: Int, selectedBranchOnly: Bool, executor: any CLIExecutor) async throws -> [String] {
        let shallow = try await executor.run(command: "git", args: ["rev-parse", "--is-shallow-repository"], at: project.localPath, timeout: .seconds(15))
            .stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if shallow == "false" { return [] }
        guard shallow == "true" else {
            throw LinuxHostSetupError.invalidPlan("Could not determine shallow history state for \(project.directoryName).")
        }
        let pathOutput = try await executor.run(command: "git", args: ["rev-parse", "--path-format=absolute", "--git-path", "shallow"], at: project.localPath, timeout: .seconds(15))
            .stdout.trimmingCharacters(in: .newlines)
        let shallowURL = pathOutput.hasPrefix("/")
            ? URL(fileURLWithPath: pathOutput)
            : URL(fileURLWithPath: project.localPath).appendingPathComponent(pathOutput)
        guard FileManager.default.fileExists(atPath: shallowURL.path) else { return [] }
        let raw: String
        do { raw = try String(contentsOf: shallowURL, encoding: .utf8) }
        catch { throw LinuxHostSetupError.invalidPlan("Could not read shallow history boundaries for \(project.directoryName).") }
        let entries = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // An empty shallow file imposes no boundary grafts.
        if entries.isEmpty { return [] }
        guard validShallowCommits(entries, commitLength: commitLength) else {
            throw LinuxHostSetupError.invalidPlan("\(project.directoryName) has invalid shallow history metadata.")
        }
        let refArgs = selectedBranchOnly ? ["refs/heads/" + project.branch] : ["--branches", "--tags"]
        let rootsOutput = try await executor.run(command: "git", args: ["rev-list", "--max-parents=0"] + refArgs, at: project.localPath, timeout: .seconds(60))
        let reachableRoots = Set(rootsOutput.stdout.split(whereSeparator: \.isNewline).map(String.init))
        return Array(Set(entries).intersection(reachableRoots)).sorted()
    }
}
