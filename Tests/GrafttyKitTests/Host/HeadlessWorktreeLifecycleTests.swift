import Foundation
import Testing
@testable import GrafttyKit
import GrafttyProtocol

// `graftty worktree add` / `worktree remove` on the headless host. These run
// the request path the Mac app shares (`ControlRequestCore`), against real
// Git repositories and a fake zmx driver.

@MainActor
private final class LifecycleTerminals: HostTerminalDriver {
    var live: Set<String> = []
    var starts: [ZmxSpawnConfiguration] = []
    var killed: [String] = []
    func sessions() async throws -> Set<String> { live }
    func start(_ configuration: ZmxSpawnConfiguration) async throws {
        starts.append(configuration)
        live.insert(configuration.sessionName)
    }
    func kill(_ session: String) async throws { killed.append(session); live.remove(session) }
    func send(_ text: String, to session: String) async throws {}
    func show(_ session: String, lines: Int) async throws -> String { "" }
    func detachAll() {}
}

@Suite @MainActor
struct HeadlessWorktreeLifecycleTests {
    private struct Host {
        let root: URL
        let runtime: HeadlessHostRuntime
        let terminals: LifecycleTerminals
        var repo: String { root.path }
    }

    /// A registered repository with one commit on `main`.
    private func host() async throws -> Host {
        let raw = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("ghw-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        let root = URL(fileURLWithPath: CanonicalPath.canonicalize(raw.path), isDirectory: true)
        try await git(["init", "--initial-branch=main"], at: root.path)
        try await commit("initial", at: root.path)
        let configuration = HostConfiguration(stateDirectory: root.appendingPathComponent(".state"),
            runtimeDirectory: root.appendingPathComponent(".run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let terminals = LifecycleTerminals()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals,
            initialState: AppState())
        _ = try await runtime.registerRepository(root.path)
        return Host(root: root, runtime: runtime, terminals: terminals)
    }

    @discardableResult
    private func git(_ args: [String], at path: String) async throws -> String {
        try await GitRunner.run(args: args, at: path)
    }

    private func commit(_ message: String, at path: String) async throws {
        try await git(["-c", "user.name=Host Test", "-c", "user.email=host@example.invalid",
            "-c", "core.hooksPath=/dev/null", "commit", "--no-gpg-sign", "--allow-empty", "-m", message], at: path)
    }

    @Test("@spec REMOTE-13.76: When a runner refreshes branches to list a repository, the application shall report worktree mounts discovered by that refresh.", arguments: [false, true])
    func repositoryInfoIncludesNewlyDiscoveredMount(scopedToRepository: Bool) async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let mount = host.repo + "/.worktrees/external"
        try await git(["worktree", "add", "-b", "external", mount], at: host.repo)

        let repositories = await host.runtime.repositoryInfo(path: scopedToRepository ? host.repo : nil)
        let repository = try #require(repositories.first)
        let branch = try #require(repository.branches.first { $0.name == "external" })
        #expect(branch.mountedWorktreeID == mount)
    }

    private func create(_ host: Host, name: String, branch: String? = nil, existing: Bool = false,
                        base: String? = nil, command: String? = nil, agent: TeamHookRuntime? = nil,
                        prompt: String? = nil, caller: String? = nil) async -> ResponseMessage {
        await host.runtime.handle(.createWorktree(callerWorktree: caller ?? host.repo, worktreeName: name,
            branchName: branch ?? name, existing: existing, base: base, command: command ?? (agent == nil ? "exec /bin/sh" : nil),
            agentRuntime: agent, agentPrompt: prompt, operationID: UUID().uuidString))
    }

    /// Polls a creation until it leaves `.pending` (bounded).
    private func finished(_ host: Host, _ response: ResponseMessage) async throws -> WorktreeCreateStatus {
        guard case .worktreeCreate(var status) = response else {
            Issue.record("creation was not accepted: \(response)")
            throw CancellationError()
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while status.state == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            guard case .worktreeCreate(let next) = await host.runtime.handle(.worktreeCreateStatus(operationID: status.operationID)) else {
                Issue.record("creation status was lost")
                throw CancellationError()
            }
            status = next
        }
        return status
    }

    /// Polls a removal until it leaves `.pending` (bounded).
    private func finished(removal response: ResponseMessage, _ host: Host) async throws -> WorktreeRemoveStatus {
        guard case .worktreeRemove(var status) = response else {
            Issue.record("removal was not accepted: \(response)")
            throw CancellationError()
        }
        let deadline = ContinuousClock.now + .seconds(20)
        while status.state == .pending, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
            guard case .worktreeRemove(let next) = await host.runtime.handle(.worktreeRemoveStatus(operationID: status.operationID)) else {
                Issue.record("removal status was lost")
                throw CancellationError()
            }
            status = next
        }
        return status
    }

    private func createdWorktree(_ host: Host, name: String) async throws -> String {
        let status = try await finished(host, await create(host, name: name))
        try #require(status.state == .ready, "\(status.error ?? "creation did not finish")")
        return status.worktreePath
    }

    @Test("Creation status and snapshots expose live Git output, then retain the final result", arguments: [false, true])
    func creationDiagnosticsEndToEnd(fail: Bool) async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        // A branch collision makes Git fail before pane startup.
        if fail { try await git(["branch", "feature"], at: host.repo) }
        let executable = host.root.appendingPathComponent("test-git")
        let release = host.root.appendingPathComponent("release-git")
        try """
        #!/bin/sh
        /usr/bin/git "$@" || exit $?
        echo 'setting up environment'
        echo 'waiting for setup lock' >&2
        while [ ! -f '\(release.path)' ]; do sleep 0.02; done
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let response = await GitWorktreeAdd.$gitExecutable.withValue(executable.path) {
            await create(host, name: "feature")
        }
        guard case .worktreeCreate(let admitted) = response else { Issue.record("not admitted"); return }
        if !fail {
            let deadline = ContinuousClock.now + .seconds(5)
            var observed: WorktreeCreateStatus?
            while ContinuousClock.now < deadline {
                if case .worktreeCreate(let status) = await host.runtime.handle(.worktreeCreateStatus(operationID: admitted.operationID)),
                   status.progress?.output.contains("waiting for setup lock") == true {
                    observed = status
                    break
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            // Release before assertions so a failing test cannot leave Git running.
            try Data().write(to: release)
            #expect(observed?.state == .pending)
            #expect(observed?.progress?.phase == .git)
            #expect(host.terminals.starts.isEmpty)
        }
        let completed = try await finished(host, response)
        #expect(completed.state == (fail ? .failed : .ready))
        #expect(completed.progress?.phase == (fail ? .failed : .ready))
        #expect(completed.progress?.finishedAt != nil)
        let entry = try #require(host.runtime.state.worktree(forPath: completed.worktreePath))
        #expect(entry.creationProgress == completed.progress)
        if fail {
            #expect(entry.state == .stale)
            #expect(entry.creationProgress?.output.contains("already exists") == true)
        } else {
            #expect(entry.creationProgress?.output.contains("setting up environment") == true)
        }
        let saved = try AppState.load(from: host.runtime.configuration.stateDirectory)
        #expect(saved.worktree(forPath: entry.path)?.creationProgress == entry.creationProgress)
        // The in-memory operation store is empty in a new runtime. Diagnostics
        // remain queryable from persisted worktree state.
        let restarted = try HeadlessHostRuntime(configuration: host.runtime.configuration,
            terminals: LifecycleTerminals(), initialState: saved)
        guard case .worktreeCreate(let retained) = await restarted.handle(.worktreeCreateStatus(operationID: admitted.operationID)) else {
            Issue.record("saved diagnostics were lost"); return
        }
        #expect(retained.progress == completed.progress)
    }

    @Test("A Git failure after checkout retains the actual checkout and its diagnostics")
    func failedGitRetainsCheckout() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let executable = host.root.appendingPathComponent("test-git")
        try "#!/bin/sh\n/usr/bin/git \"$@\" || exit $?\necho 'environment setup failed' >&2\nexit 7\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let completed = try await GitWorktreeAdd.$gitExecutable.withValue(executable.path) {
            try await finished(host, await create(host, name: "git-failed"))
        }
        #expect(completed.state == .failed)
        #expect(completed.progress?.output.contains("environment setup failed") == true)
        #expect(host.runtime.state.worktree(forPath: completed.worktreePath)?.state == .closed)
        #expect(host.terminals.starts.isEmpty)
    }

    @Test("@spec GIT-5.29: When a creation operation is inspected, the application shall expose only that operation's output, including for paired callers and after a host restart.")
    func statusIsolationAndInterruptedRestart() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let old = try await finished(host, await create(host, name: "old"))
        let path = old.worktreePath
        host.runtime.state.removeWorktree(atPath: path)
        var replacement = WorktreeEntry(path: path, branch: "replacement", state: .creating)
        replacement.creationProgress = WorktreeCreationProgress(operationID: "replacement")
        replacement.creationProgress?.output = "private replacement output"
        host.runtime.state.repos[0].worktrees.append(replacement)
        guard case .worktreeCreate(let retained) = await host.runtime.handle(.worktreeCreateStatus(operationID: old.operationID)) else {
            Issue.record("old result missing"); return
        }
        #expect(retained.state == .ready)
        #expect(retained.progress == nil)
        try host.runtime.save()
        let restarted = try HeadlessHostRuntime(configuration: host.runtime.configuration,
            terminals: LifecycleTerminals(), initialState: AppState.load(from: host.runtime.configuration.stateDirectory))
        guard case .worktreeCreate(let interrupted) = await restarted.handle(.worktreeCreateStatus(operationID: "replacement")) else {
            Issue.record("interrupted diagnostics missing"); return
        }
        #expect(interrupted.state == .failed)
        #expect(interrupted.progress?.phase == .interrupted)
        #expect(interrupted.progress?.output == "private replacement output")
        #expect(interrupted.error == WorktreeCreationProgress.interruptionMessage)
        #expect(await restarted.handle(.worktreeCreateStatus(operationID: old.operationID)) == .error("unknown or expired worktree creation operation"))
    }

    @Test("@spec REMOTE-22.50: If a headless host receives a worktree creation request from an untracked caller, with an invalid worktree name, with an agent prompt but no agent runtime, or with an obsolete prompt loader, then the application shall reject it with the Mac app's message before acknowledging an operation.")
    func creationAdmissionMatchesTheMac() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let obsoleteLoader = "_graftty_agent_prompt_file='/tmp/task'; exec codex; /bin/rm -f \"$_graftty_agent_prompt_file\""

        #expect(await create(host, name: "a", caller: "/nowhere") == .error("caller is not inside a tracked worktree"))
        #expect(await create(host, name: "../outside") == .error(try #require(
            WorktreeCreationInput.validationError(worktreeName: "../outside", branchName: "../outside", existing: false, base: nil))))
        #expect(await create(host, name: "b", prompt: "task") == .error("an agent prompt requires an agent runtime"))
        #expect(await create(host, name: "c", command: obsoleteLoader, agent: .codex) == .error(
            "this request uses an obsolete agent prompt loader; use the graftty CLI bundled with the running app and retry"))
        #expect(host.runtime.state.repos[0].worktrees.count == 1)
    }

    @Test("@spec REMOTE-22.51: When a headless host receives a worktree creation request with an explicit base, the application shall resolve the base in the caller's worktree before acknowledging the operation, and shall reject a base that does not resolve.")
    func explicitBaseIsCapturedBeforeAcknowledging() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }

        guard case .error(let message) = await create(host, name: "unresolved", base: "no-such-ref") else {
            Issue.record("an unresolvable base was acknowledged")
            return
        }
        #expect(message.hasPrefix("could not resolve worktree base:"), "\(message)")
        #expect(host.runtime.state.worktree(forPath: host.repo + "/.worktrees/unresolved") == nil)
    }

    @Test("@spec REMOTE-22.52: When a headless host accepts a worktree creation request, the application shall show a creating row for the destination before acknowledging it, and shall reject a destination that is already tracked or an existing branch that is already checked out.")
    func creationInsertsAPlaceholderAndRejectsCollisions() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }

        #expect(await create(host, name: "mounted", branch: "main", existing: true)
            == .error("branch is already mounted at " + host.root.lastPathComponent))
        let response = await create(host, name: "feature")
        #expect(host.runtime.state.worktree(forPath: host.repo + "/.worktrees/feature")?.state == .creating)
        #expect(await create(host, name: "feature") == .error("a worktree at that name already exists"))
        let status = try await finished(host, response)
        #expect(status.state == .ready, "\(status.error ?? "")")
        #expect(host.runtime.state.worktree(forPath: status.worktreePath)?.state == .running)
    }

    @Test("@spec REMOTE-22.53: When a headless host creates a new branch without an explicit base, the application shall start it from the branch that origin names as its default rather than from the main checkout's current HEAD, as the Mac app does.")
    func newBranchStartsFromOriginsDefaultBranch() async throws {
        let raw = URL(fileURLWithPath: "/tmp", isDirectory: true).appendingPathComponent("gho-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        let scratch = URL(fileURLWithPath: CanonicalPath.canonicalize(raw.path), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let origin = scratch.appendingPathComponent("origin.git").path
        let clone = scratch.appendingPathComponent("clone").path
        try await git(["init", "--bare", "--initial-branch=main", origin], at: scratch.path)
        try await git(["clone", origin, clone], at: scratch.path)
        try await commit("first", at: clone)
        try await git(["push", "origin", "main"], at: clone)
        let defaultHead = try await git(["rev-parse", "main"], at: clone).trimmingCharacters(in: .whitespacesAndNewlines)
        // The main checkout moves to a topic branch ahead of main.
        try await git(["checkout", "-b", "topic"], at: clone)
        try await commit("topic work", at: clone)
        let configuration = HostConfiguration(stateDirectory: scratch.appendingPathComponent("state"),
            runtimeDirectory: scratch.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true"))
        let terminals = LifecycleTerminals()
        let runtime = try HeadlessHostRuntime(configuration: configuration, terminals: terminals, initialState: AppState())
        _ = try await runtime.registerRepository(clone)
        let host = Host(root: URL(fileURLWithPath: clone), runtime: runtime, terminals: terminals)

        let status = try await finished(host, await create(host, name: "feature"))

        try #require(status.state == .ready, "\(status.error ?? "")")
        #expect(try await git(["rev-parse", "feature"], at: clone).trimmingCharacters(in: .whitespacesAndNewlines) == defaultHead)
    }

    @Test("@spec REMOTE-22.54: If a headless host is polled for a worktree creation or removal that it does not retain, then the application shall answer with the Mac app's unknown-or-expired message, and launch rendezvous results shall expire after the retention period while creation diagnostics remain on the worktree row.")
    func operationResultsExpireLikeTheMac() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }

        #expect(await host.runtime.handle(.worktreeCreateStatus(operationID: "missing"))
            == .error("unknown or expired worktree creation operation"))
        #expect(await host.runtime.handle(.worktreeRemoveStatus(operationID: "missing"))
            == .error("unknown or expired worktree removal operation"))

        let status = try await finished(host, await create(host, name: "short-lived"))
        try #require(status.state == .ready)
        // The Mac's ten-minute retention, read with an explicit clock.
        let creations = host.runtime.worktreeCreations
        var launchStatus = status
        launchStatus.progress = nil
        #expect(creations.status(operationID: status.operationID, now: Date().addingTimeInterval(9 * 60)) == launchStatus)
        #expect(creations.status(operationID: status.operationID, now: Date().addingTimeInterval(11 * 60)) == nil)
        #expect(await host.runtime.handle(.worktreeCreateStatus(operationID: status.operationID)) == .worktreeCreate(status))
    }

    @Test("@spec REMOTE-22.55: When paired Macs create or poll worktrees on a headless host with the same operation ID, the application shall retain independent operations for each peer and the local CLI, and shall reject a stranger's status poll.")
    func remoteOperationsAreScopedToThePeer() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let operationID = "shared-id"
        let owner = RemoteDeviceID(value: "mac-a")
        let other = RemoteDeviceID(value: "mac-b")

        let store = TrustedPeerStore(directory: host.runtime.configuration.identityDirectory)
        var identities: [RemoteDeviceID: RemoteMacConnectionSummary.ID] = [:]
        for (index, device) in [owner, other].enumerated() {
            let key = try RemoteIdentityPublicKey(rawRepresentation: Data(repeating: UInt8(index), count: 32))
            let peer = TrustedPeer(id: device, kind: .mac, publicKey: key, displayName: device.value,
                capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil)
            try store.add(peer)
            identities[device] = .init(deviceID: device, fingerprint: peer.fingerprint)
        }
        func remoteTeam(_ request: RemoteTeamRequest, deviceID: RemoteDeviceID) async -> RemoteTeamResponse {
            await PairedHostRequest.$identity.withValue(identities[deviceID]) {
                await host.runtime.remoteTeam(request, deviceID: deviceID)
            }
        }
        let denied = await host.runtime.remoteTeam(.worktree(.status(operationID: operationID)), deviceID: owner)
        #expect(denied == .error("Worktree management requires a currently authorized computer."))

        func remoteCreation(_ name: String, from device: RemoteDeviceID) async throws -> WorktreeCreateStatus {
            let creation = RemoteWorktreeCreation(callerWorktree: "/elsewhere/project", project: host.repo,
                worktreeName: name, branchName: name, existing: false, base: nil, command: "exec /bin/sh",
                agentRuntime: nil, agentPrompt: nil, operationID: operationID)
            let response = await remoteTeam(.worktree(.create(creation)), deviceID: device)
            guard case .worktreeCreate(var status) = response else {
                Issue.record("remote creation was rejected: \(response)")
                throw CancellationError()
            }
            // Finish before removing the fixture, even when an assertion fails.
            let deadline = ContinuousClock.now + .seconds(20)
            while status.state == .pending, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
                let response = await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: device)
                guard case .worktreeCreate(let next) = response else {
                    Issue.record("the owning peer could not poll its operation: \(response)")
                    throw CancellationError()
                }
                status = next
            }
            #expect(status.operationID == operationID)
            #expect(status.state == .ready, "\(status.error ?? "")")
            #expect(status.progress?.phase == .ready)
            #expect(status.progress?.operationID == operationID)
            #expect(status.progress?.output.isEmpty == false)
            #expect(status.worktreePath == host.repo + "/.worktrees/" + name)
            return status
        }

        let first = try await remoteCreation("remote-a", from: owner)
        #expect(await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: other)
            == .error("Unknown or expired remote worktree operation"))
        #expect(await host.runtime.handle(.worktreeCreateStatus(operationID: operationID))
            == .error("unknown or expired worktree creation operation"))

        let second = try await remoteCreation("remote-b", from: other)
        #expect(first.worktreePath != second.worktreePath)
        #expect(await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: owner)
            == .worktreeCreate(first))
        #expect(await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: other)
            == .worktreeCreate(second))

        var peer = try #require(try store.get(id: owner))
        peer.capabilities.worktreeManagement = .disabled
        try store.update(peer)
        #expect(await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: owner) == denied)
        try store.remove(id: owner)
        #expect(await remoteTeam(.worktree(.status(operationID: operationID)), deviceID: owner) == denied)

        let local = try await finished(host, await host.runtime.handle(.createWorktree(
            callerWorktree: host.repo, worktreeName: "local", branchName: "local", existing: false,
            base: nil, command: "exec /bin/sh", agentRuntime: nil, agentPrompt: nil, operationID: operationID)))
        #expect(local.state == .ready)
        #expect(local.worktreePath == host.repo + "/.worktrees/local")
        #expect(host.terminals.starts.count == 3)
    }

    @Test("Paired deletion requires unpinning the linked worktree", arguments: [false, true])
    func pairedDeleteRequiresUnpin(force: Bool) async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "feature")
        try #require(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: true)) == .ok)
        let request = WorktreeManagementRequest.delete(worktreeID: path, force: force)

        #expect(await host.runtime.manage(request) == .error(code: "git-failed", message: "unpin the worktree before deleting it",
            forceAllowed: false, shortStatus: nil))
        #expect(host.runtime.state.worktree(forPath: path)?.isPinned == true)
        try #require(FileManager.default.fileExists(atPath: path + "/.git"))

        try #require(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: false)) == .ok)
        #expect(await host.runtime.manage(request) == .deleted(dismissed: false))
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("@spec REMOTE-22.70: If Git refuses to remove a vanished worktree on a paired runner, then the application shall dismiss its row without overriding Git's lock.",
          arguments: [false, true])
    func pairedDeleteDismissesLockedVanishedWorktree(force: Bool) async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "vanished")
        let lockReason = "retained by Graftty test"
        try await git(["worktree", "lock", "--reason", lockReason, path], at: host.repo)
        try FileManager.default.removeItem(atPath: path)
        let gitRemoval = try await GitRunner.captureAll(
            args: ["worktree", "remove"] + (force ? ["--force"] : []) + [path], at: host.repo)
        try #require(gitRemoval.exitCode != 0 && gitRemoval.stderr.contains("locked"))
        let registration = "worktree \(path)\n"
        try #require(try await git(["worktree", "list", "--porcelain"], at: host.repo).contains(registration))

        try await host.runtime.refreshRepository(host.repo)
        #expect(host.runtime.snapshot().first { $0.path == path }?.state == .stale)
        let request = WorktreeManagementRequest.delete(worktreeID: path, force: force)
        try #require(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: true)) == .ok)
        #expect(await host.runtime.manage(request) == .error(code: "git-failed", message: "unpin the worktree before deleting it",
            forceAllowed: false, shortStatus: nil))
        try #require(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: false)) == .ok)

        let response = await host.runtime.manage(request)

        #expect(response == .deleted(dismissed: true))
        #expect(!host.runtime.snapshot().contains { $0.path == path })
        #expect(try AppState.load(from: host.runtime.configuration.stateDirectory).worktree(forPath: path) == nil)
        try await host.runtime.refreshRepository(host.repo)
        #expect(!host.runtime.snapshot().contains { $0.path == path })
        let listing = try await git(["worktree", "list", "--porcelain"], at: host.repo)
        let lockedRegistration = try #require(listing.components(separatedBy: "\n\n").first { $0.hasPrefix(registration) })
        #expect(lockedRegistration.split(separator: "\n").contains("locked \(lockReason)"))
    }

    @Test("@spec REMOTE-22.60: If a paired client asks a headless host to delete a worktree that is still being created or removed, then the application shall reject the request and leave the row to the operation that owns it.")
    func pairedDeleteLeavesInFlightRowsAlone() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        // `graftty worktree add` inserts its row at admission, before its Git
        // task takes the worktree lease.
        let path = AppState.linkedWorktreePath(repoPath: host.repo, worktreeName: "admitted")
        _ = host.runtime.state.insertCreatingWorktree(repoPath: host.repo, worktreeName: "admitted",
            branch: .createNew(name: "admitted"))

        let response = await host.runtime.manage(.delete(worktreeID: path, force: false))

        #expect(response == .error(code: "git-failed", message: "a worktree operation is already in progress",
            forceAllowed: false, shortStatus: nil))
        #expect(host.runtime.state.worktree(forPath: path)?.state == .creating)
        #expect(try host.runtime.inbox.messages(teamID: TeamLookup.id(forRepoPath: host.repo)).isEmpty)
    }

    @Test("@spec REMOTE-22.61: If a headless host cannot save a new worktree's initial agent task, then the application shall reject the creation and drop its creating row from saved state as well as from the live model.")
    func unsavedInitialTaskLeavesNoSavedRow() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        // A file where the team inbox directory belongs fails the task write.
        let inbox = host.runtime.configuration.stateDirectory.appendingPathComponent("team-inbox")
        try? FileManager.default.removeItem(at: inbox)
        try Data().write(to: inbox)

        let response = await create(host, name: "tasked", agent: .codex, prompt: "Ship it")

        guard case .error(let message) = response else {
            Issue.record("creation was acknowledged without its task: \(response)")
            return
        }
        #expect(message.hasPrefix("could not save initial agent task:"), "\(message)")
        let path = host.repo + "/.worktrees/tasked"
        #expect(host.runtime.state.worktree(forPath: path) == nil)
        #expect(try AppState.load(from: host.runtime.configuration.stateDirectory).worktree(forPath: path) == nil)
    }

    @Test("@spec REMOTE-22.62: When a headless host removes a worktree, the application shall drop the worktree's cached diff statistics, so a worktree created later at the same path starts without them.")
    func removalDropsCachedStatistics() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "counted")
        host.runtime.worktreeStats[path] = WorktreeWireStats(ahead: 3, behind: 0, hasUncommittedChanges: true, baseRef: "main")

        let removal = try await finished(removal: await host.runtime.handle(.removeWorktree(worktreePath: path, force: true)), host)

        #expect(removal.state == .removed, "\(removal.error ?? "")")
        #expect(host.runtime.worktreeStats[path] == nil)
    }

    @Test("A paired client's invalid worktree name reports the name rule even when the worktree container exists")
    func pairedCreationValidatesTheNameBeforeTheDestination() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        try FileManager.default.createDirectory(atPath: host.repo + "/.worktrees", withIntermediateDirectories: true)
        let rule = try #require(WorktreeCreationInput.validationError(worktreeName: "", branchName: "empty"))

        do {
            _ = try await host.runtime.createWorktree(repository: host.repo, name: "", branch: "empty")
            Issue.record("an empty worktree name was accepted")
        } catch {
            #expect("\(error)".contains(rule), "\(error)")
        }
    }

    @Test("@spec REMOTE-22.56: When a headless host creates or removes a linked worktree, the application shall send the team's member-joined or member-left event to the main checkout, as the Mac app does.")
    func membershipEventsReachTheMainCheckout() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "member")

        let removal = try await finished(removal: await host.runtime.handle(.removeWorktree(worktreePath: path, force: false)), host)

        #expect(removal.state == .removed, "\(removal.error ?? "")")
        let kinds = try host.runtime.inbox.messages(teamID: TeamLookup.id(forRepoPath: host.repo)).map(\.kind)
        #expect(kinds == [TeamChannelEvents.EventType.memberJoined, TeamChannelEvents.EventType.memberLeft], "\(kinds)")
    }

    @Test("@spec REMOTE-22.57: If a headless host receives a worktree removal request for an unknown worktree, the main checkout, a pinned worktree without --pinned, or a worktree whose removal is already pending, then the application shall reject it with the Mac app's message before acknowledging, and shall recheck the pin before Git runs.")
    func removalAdmissionMatchesTheMac() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "pinned")

        #expect(await host.runtime.handle(.removeWorktree(worktreePath: "/nowhere", force: false)) == .error("unknown worktree"))
        #expect(await host.runtime.handle(.removeWorktree(worktreePath: host.repo, force: true)) == .error("cannot remove the main checkout"))
        #expect(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: true)) == .ok)
        #expect(await host.runtime.handle(.removeWorktree(worktreePath: path, force: true)) == .error(
            "worktree is pinned; rerun with --pinned to authorize removal; --force does not bypass pin protection"))
        #expect(await host.runtime.handle(.setWorktreePinned(worktreePath: path, isPinned: false)) == .ok)

        let first = await host.runtime.handle(.removeWorktree(worktreePath: path, force: false))
        #expect(await host.runtime.handle(.removeWorktree(worktreePath: path, force: false)) == .error("worktree removal is already in progress"))
        // Pinned after admission, before the removal task runs.
        let index = try #require(host.runtime.state.indices(forWorktreePath: path))
        host.runtime.state.repos[index.repo].worktrees[index.worktree].isPinned = true
        let status = try await finished(removal: first, host)
        #expect(status.state == .failed)
        #expect(status.error == "worktree is pinned; rerun with --pinned to authorize removal; --force does not bypass pin protection")
        #expect(FileManager.default.fileExists(atPath: path))
    }

    @Test("@spec REMOTE-22.58: If Git refuses to remove a headless worktree because of local changes, then the application shall report Git's message with the worktree's `git status --short` output and allow a forced retry.")
    func forceableRemovalReportsShortStatus() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "dirty")
        try "draft".write(toFile: path + "/notes.txt", atomically: true, encoding: .utf8)

        let status = try await finished(removal: await host.runtime.handle(.removeWorktree(worktreePath: path, force: false)), host)

        #expect(status.state == .failed)
        #expect(status.forceAllowed)
        #expect(status.shortStatus == "?? notes.txt")
        #expect(status.error?.contains("notes.txt") == true || status.error?.contains("untracked") == true, "\(status.error ?? "")")
        let forced = try await finished(removal: await host.runtime.handle(.removeWorktree(worktreePath: path, force: true)), host)
        #expect(forced.state == .removed, "\(forced.error ?? "")")
    }

    @Test("@spec REMOTE-22.59: While a headless host removes a worktree, the application shall show it as deleting, and if Git refuses the removal, the application shall restore the worktree's prior state.")
    func removalShowsDeletingThenRestores() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "busy")
        try "draft".write(toFile: path + "/notes.txt", atomically: true, encoding: .utf8)

        let response = await host.runtime.handle(.removeWorktree(worktreePath: path, force: false))
        guard case .worktreeRemove(let pending) = response else {
            Issue.record("removal was not accepted: \(response)")
            return
        }
        // Git takes tens of milliseconds to refuse; the row must read
        // `.deleting` while it runs.
        var sawDeleting = false
        let deadline = ContinuousClock.now + .seconds(10)
        while !sawDeleting, ContinuousClock.now < deadline,
              case .worktreeRemove(let current) = await host.runtime.handle(.worktreeRemoveStatus(operationID: pending.operationID)),
              current.state == .pending {
            sawDeleting = host.runtime.state.worktree(forPath: path)?.state == .deleting
            if !sawDeleting { try await Task.sleep(for: .milliseconds(1)) }
        }
        #expect(sawDeleting)
        let status = try await finished(removal: response, host)

        #expect(status.state == .failed)
        #expect(host.runtime.state.worktree(forPath: path)?.state == .running)
    }

    @Test("@spec REMOTE-22.63: If Git refuses a headless worktree creation, then the application shall report Git's message as the operation's error, as the Mac app does.")
    func gitRefusalReportsGitsMessage() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }

        let status = try await finished(host, await create(host, name: "missing", branch: "no-such-branch", existing: true))

        #expect(status.state == .failed)
        let error = try #require(status.error)
        #expect(error.contains("no-such-branch") && !error.hasPrefix("gitFailed("), "\(error)")
    }

    @Test("@spec REMOTE-22.64: When a paired client creates or deletes a worktree on a headless host, the application shall use the Mac's create-failed, not-found, invalid, and git-failed error codes, report Git creation failures with the Mac's message, and include short status only when forceAllowed is true.")
    func pairedClientFailuresMatchTheMac() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }

        #expect(await host.runtime.manage(.delete(worktreeID: "/missing", force: false)) == .error(
            code: "not-found", message: "unknown worktree", forceAllowed: false, shortStatus: nil))
        #expect(await host.runtime.manage(.delete(worktreeID: host.repo, force: false)) == .error(
            code: "invalid", message: "cannot delete the main checkout", forceAllowed: false, shortStatus: nil))

        let dirty = try await createdWorktree(host, name: "dirty")
        try "draft".write(toFile: dirty + "/notes.txt", atomically: true, encoding: .utf8)
        guard case .error(let code, let message, let forceAllowed, let capturedStatus) =
                await host.runtime.manage(.delete(worktreeID: dirty, force: false)) else {
            Issue.record("a dirty worktree was deleted without force")
            return
        }
        #expect(code == "git-failed" && forceAllowed && capturedStatus == "?? notes.txt" && message.contains("untracked"))

        // `--force` does not override a lock, so Git refuses again.
        try await git(["worktree", "lock", dirty], at: host.repo)
        guard case .error(let forcedCode, _, let forcedAllowed, let forcedStatus) =
                await host.runtime.manage(.delete(worktreeID: dirty, force: true)) else {
            Issue.record("a locked worktree was deleted")
            return
        }
        #expect(forcedCode == "git-failed" && !forcedAllowed && forcedStatus == nil)
        #expect(host.runtime.state.worktree(forPath: dirty)?.state == .running)

        #expect(await host.runtime.manage(.create(repositoryID: host.repo, worktreeName: "dirty", branchName: "other",
            existingSource: nil, launchDefaultAgent: false)) == .error(code: "create-failed",
            message: "worktree destination already exists or is invalid", forceAllowed: false, shortStatus: nil))

        try await git(["branch", "taken"], at: host.repo)
        let macMessage: String
        do {
            try await GitWorktreeAdd.add(repoPath: host.repo,
                worktreePath: host.repo + "/.worktrees/mac-reference", branch: .createNew(name: "taken"), startPoint: nil)
            Issue.record("the reference Git creation should reject an existing branch")
            return
        } catch let error as GitWorktreeAdd.Error {
            // AddWorktreeFlow makes this conversion before the Mac envelope map runs.
            macMessage = try #require(WorktreeCreationError(gitAddFailure: error).userMessage)
        }
        #expect(macMessage.contains("taken") && !macMessage.hasPrefix("gitFailed("))
        let headlessResponse = await host.runtime.manage(.create(repositoryID: host.repo, worktreeName: "git-refused",
            branchName: "taken", existingSource: nil, launchDefaultAgent: false))
        #expect(headlessResponse == .creationFailure(message: macMessage))
    }

    @Test("A removal whose final save fails is not reported as done")
    func removalSaveFailureIsReported() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let viaEnvelope = try await createdWorktree(host, name: "envelope")
        let viaCLI = try await createdWorktree(host, name: "cli")
        // A directory where state.json belongs makes every save fail.
        let stateFile = host.runtime.configuration.stateDirectory.appendingPathComponent("state.json")
        try FileManager.default.removeItem(at: stateFile)
        try FileManager.default.createDirectory(at: stateFile.appendingPathComponent("blocked"), withIntermediateDirectories: true)

        guard case .error(let code, _, _, _) = await host.runtime.manage(.delete(worktreeID: viaEnvelope, force: false)) else {
            Issue.record("an unsaved removal was acknowledged")
            return
        }
        #expect(code == "git-failed")

        let status = try await finished(removal: await host.runtime.handle(.removeWorktree(worktreePath: viaCLI, force: false)), host)
        #expect(status.state == .failed)
        #expect(!status.forceAllowed)
    }

    @Test("headless worktree remove --dry-run and --if-merged evaluate live Git and PR state")
    func dryRunAndIfMergedGuardsInRealGitRepo() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "feature-guard")

        // Add an unmerged commit and an untracked file in the linked worktree.
        try "feature work".write(toFile: path + "/feature.txt", atomically: true, encoding: .utf8)
        try await git(["add", "feature.txt"], at: path)
        try await git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "feature"], at: path)
        let firstFeatureHead = try await git(["rev-parse", "HEAD"], at: path).trimmingCharacters(in: .whitespacesAndNewlines)
        try "scratch".write(toFile: path + "/scratch.txt", atomically: true, encoding: .utf8)

        // Dry-run with --if-merged reports dirty + unmerged without deleting anything.
        guard case .worktreeRemoveDryRun(let blocked) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: true)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(!blocked.wouldRemove)
        #expect(blocked.isDirty)
        #expect(blocked.shortStatus == "?? scratch.txt")
        #expect(blocked.isMerged == false)
        #expect(!blocked.forceAllowed)
        #expect(FileManager.default.fileExists(atPath: path))

        // Actual removal with --if-merged refuses even with --force while unmerged.
        guard case .error(let refused) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: true, pinned: false, dryRun: false, ifMerged: true)
        ) else {
            Issue.record("expected --if-merged rejection for unmerged branch")
            return
        }
        #expect(refused.contains("not merged"))
        #expect(FileManager.default.fileExists(atPath: path))

        // Cached .merged PR with matching headSHA satisfies --if-merged (e.g. squash-merge) even before git ancestor matches.
        host.runtime.prStatusStore.applyInfoForTesting(
            worktreePath: path,
            info: PRInfo(number: 42, title: "Feature", url: URL(string: "https://example.com/pr/42")!,
                         state: .merged, checks: .success, headSHA: firstFeatureHead, fetchedAt: Date())
        )
        guard case .worktreeRemoveDryRun(let squashMerged) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: true)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(!squashMerged.wouldRemove)
        #expect(squashMerged.isMerged == true)
        #expect(squashMerged.forceAllowed)

        // A new unmerged local commit after the PR merged MUST fail closed even while PR cache still says .merged.
        try FileManager.default.removeItem(atPath: path + "/scratch.txt")
        try "followup work".write(toFile: path + "/followup.txt", atomically: true, encoding: .utf8)
        try await git(["add", "followup.txt"], at: path)
        try await git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "followup"], at: path)

        guard case .worktreeRemoveDryRun(let postMergeCommit) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: true)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(!postMergeCommit.wouldRemove)
        #expect(postMergeCommit.isMerged == false)
        #expect(postMergeCommit.blockers.first?.contains("PR #42") == true)

        guard case .error(let refusedAfterNewCommit) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: true, pinned: false, dryRun: false, ifMerged: true)
        ) else {
            Issue.record("expected --if-merged rejection after new unmerged commit")
            return
        }
        #expect(refusedAfterNewCommit.contains("not merged"))
        #expect(FileManager.default.fileExists(atPath: path))

        // Merge into main in Git, clear PR cache -> dry-run passes and real removal succeeds.
        host.runtime.prStatusStore.clear(worktreePath: path)
        try await git(["merge", "--ff-only", "feature-guard"], at: host.repo)

        guard case .worktreeRemoveDryRun(let ready) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: true)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(ready.wouldRemove)
        #expect(ready.blockers.isEmpty)
        #expect(!ready.isDirty)
        #expect(ready.isMerged == true)
        #expect(FileManager.default.fileExists(atPath: path))

        let removed = try await finished(
            removal: await host.runtime.handle(
                .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: false, ifMerged: true)
            ),
            host
        )
        #expect(removed.state == .removed, "\(removed.error ?? "")")
        #expect(!FileManager.default.fileExists(atPath: path))
    }

    @Test("worktree remove status checks ignore status.branch=true and status.showUntrackedFiles=no")
    func removalStatusIgnoresUserStatusGitConfig() async throws {
        let host = try await host()
        defer { try? FileManager.default.removeItem(at: host.root) }
        let path = try await createdWorktree(host, name: "configured-status")

        try await git(["config", "status.branch", "true"], at: host.repo)
        try await git(["config", "status.showUntrackedFiles", "no"], at: host.repo)

        // Clean worktree with status.branch=true must NOT false-positive as dirty.
        guard case .worktreeRemoveDryRun(let clean) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: false)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(clean.wouldRemove)
        #expect(!clean.isDirty)
        #expect(clean.shortStatus == nil)

        // Untracked file with status.showUntrackedFiles=no MUST still be reported as dirty and block non-forced removal.
        try "secret draft".write(toFile: path + "/hidden.txt", atomically: true, encoding: .utf8)
        guard case .worktreeRemoveDryRun(let dirty) = await host.runtime.handle(
            .removeWorktreeGuarded(worktreePath: path, force: false, pinned: false, dryRun: true, ifMerged: false)
        ) else {
            Issue.record("expected worktreeRemoveDryRun response")
            return
        }
        #expect(!dirty.wouldRemove)
        #expect(dirty.isDirty)
        #expect(dirty.shortStatus == "?? hidden.txt")
        #expect(dirty.forceAllowed)

        let refused = try await finished(
            removal: await host.runtime.handle(.removeWorktree(worktreePath: path, force: false)),
            host
        )
        #expect(refused.state == .failed)
        #expect(refused.forceAllowed)
        #expect(refused.shortStatus == "?? hidden.txt")
        #expect(FileManager.default.fileExists(atPath: path + "/hidden.txt"))
    }
}
