import ArgumentParser
import Foundation
import GrafttyProtocol
import SwiftUI
import Testing
@testable import Graftty
@testable import GrafttyCLI
@testable import enum GrafttyCLI.CLIError
@testable import GrafttyKit

@Suite("CLI worktree removal")
struct CLIWorktreeRemovalTests {
    @Test("""
    @spec AGENT-5.7: `graftty worktree remove <worktree>` shall resolve a tracked worktree name, absolute path, or `.` for the current worktree; reject ambiguous names and the repository's main checkout; and route removal through the same application flow as the native Delete Worktree action so successful removal tears down its panes, removes it from the UI and per-path stores, emits team departure state, and preserves its Git branch. A normal removal shall fail when Git reports modified, staged, or untracked files, include `git status --short` in the CLI error, and instruct the user to rerun with `--force`; `--force` shall mirror the UI's Force Delete action. The CLI shall poll an asynchronous operation status so slow removal does not exceed the control socket request timeout.
    """)
    func helpDocumentsBranchPreservationAndForce() throws {
        let help = WorktreeRemove.helpMessage()

        #expect(help.contains("preserving its branch"))
        #expect(help.contains("--force"))
        #expect(help.contains("untracked"))
        #expect(help.contains("graftty team list"))
        #expect(
            try GrafttyTeamSkillText.load(reference: "worktrees").contains(
                "graftty worktree remove"
            )
        )
    }

    @Test("@spec AGENT-5.30: When a worktree removal status poll has a transient transport failure, the CLI shall retry only status reads with the accepted operation ID and report success when removal completes.", arguments: [
        CLIError.socketTimeout, .socketClosedWithoutResponse,
        .socketError("connection reset"), .socketBusy,
        .socketError("Unparseable response from app"),
    ])
    func transientStatusFailureThenRemovedSucceeds(error: CLIError) throws {
        let command = try WorktreeRemove.parse(["feature"])
        var requests: [NotificationMessage] = []
        var lines: [String] = []
        try command.waitForRemoval(
            response: removalStatus(.pending), deadline: .distantFuture,
            send: { message in
                requests.append(message)
                if requests.count == 1 { throw error }
                return removalStatus(.removed)
            },
            sleep: { _ in }, writeLine: { lines.append($0) }
        )
        #expect(requests == Array(repeating: .worktreeRemoveStatus(operationID: "remove-577"), count: 2))
        #expect(lines == ["removed worktree='/repo/.worktrees/feature'  branch-preserved=true"])
    }

    @Test("@spec AGENT-5.31: While removal status polling encounters retriable failures, the CLI shall retain the original absolute deadline and, on timeout, name the accepted operation ID and state that removal may still finish.", arguments: [
        CLIError.socketTimeout, .socketClosedWithoutResponse,
        .socketError("connection reset"), .socketBusy,
        .socketError("Unparseable response from app"),
    ])
    func repeatedStatusFailuresKeepOriginalDeadline(error: CLIError) throws {
        let command = try WorktreeRemove.parse(["feature"])
        var time = Date(timeIntervalSince1970: 100)
        let deadline = time.addingTimeInterval(1)
        var attempts = 0
        var errors: [String] = []
        #expect(throws: ExitCode(1)) {
            try command.waitForRemoval(
                response: removalStatus(.pending), deadline: deadline,
                send: { message in
                    #expect(message == .worktreeRemoveStatus(operationID: "remove-577"))
                    attempts += 1
                    if attempts > 5 {
                        Issue.record("Polling exceeded the original deadline")
                        return removalStatus(.removed)
                    }
                    // Include a successful pending poll before failures, so the
                    // retry budget cannot restart with each new status read.
                    if attempts == 1 { return removalStatus(.pending) }
                    time = time.addingTimeInterval(0.25)
                    throw error
                },
                now: { time }, sleep: { time = time.addingTimeInterval($0) },
                writeLine: { _ in Issue.record("Unexpected success") },
                writeError: { errors.append($0) }
            )
        }
        #expect(attempts == 4)
        #expect(time.timeIntervalSince1970 >= 101)
        #expect(time.timeIntervalSince1970 < 101.3)
        #expect(errors == ["timed out waiting for worktree removal; operation remove-577 may still finish"])
    }

    @Test("@spec AGENT-5.32: If a removal status poll has a permanent transport failure, a rejected operation, or an unexpected response type, then the CLI shall fail without retrying or reporting success.")
    func permanentStatusFailuresAndRejectedResponsesFailImmediately() throws {
        let command = try WorktreeRemove.parse(["feature"])
        let failures: [CLIError] = [
            CLIError.socketPermissionDenied(path: "/tmp/s", errno: EPERM),
            CLIError.notInsideWorktree, CLIError.appNotRunning,
            CLIError.staleControlSocket(path: "/tmp/s"), CLIError.socketPathTooLong(bytes: 200, maxBytes: 100),
            CLIError.responseTooLarge(maxBytes: 100),
        ]
        for failure in failures {
            var attempts = 0
            var errors: [String] = []
            #expect(throws: ExitCode(1)) {
                try command.waitForRemoval(
                    response: removalStatus(.pending), deadline: .distantFuture,
                    send: { _ in
                        attempts += 1
                        if attempts == 1 { throw failure }
                        return removalStatus(.removed)
                    },
                    sleep: { _ in },
                    writeLine: { _ in Issue.record("Unexpected success") },
                    writeError: { errors.append($0) }
                )
            }
            #expect(attempts == 1)
            #expect(!errors.isEmpty)
            if case .socketPermissionDenied = failure {
                #expect(errors.last == "worktree removal operation remove-577 may still finish")
            }
        }

        for response in [ResponseMessage.error("unknown removal operation"), .ok,
                         removalStatus(.failed)] {
            var attempts = 0
            #expect(throws: ExitCode(1)) {
                try command.waitForRemoval(
                    response: removalStatus(.pending), deadline: .distantFuture,
                    send: { _ in attempts += 1; return response },
                    sleep: { _ in },
                    writeLine: { _ in Issue.record("Unexpected success") }, writeError: { _ in }
                )
            }
            #expect(attempts == 1)
        }
    }

    private func removalStatus(_ state: WorktreeRemoveState) -> ResponseMessage {
        .worktreeRemove(.init(operationID: "remove-577", state: state,
                             worktreePath: "/repo/.worktrees/feature"))
    }

    @Test func parsedForceFlagReachesProtocolRequest() throws {
        let command = try WorktreeRemove.parse(["feature-auth", "--force"])
        let request = command.removalRequest(
            worktreePath: "/repo/.worktrees/feature-auth"
        )

        guard case let .removeWorktree(worktreePath, force, pinned) = request else {
            Issue.record("expected removeWorktree request")
            return
        }
        #expect(worktreePath == "/repo/.worktrees/feature-auth")
        #expect(force)
        #expect(!pinned)
    }

    @Test func resolvesTrackedNameAndAbsolutePath() throws {
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "graftty-remove-state-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let worktreePath = stateDirectory
            .appendingPathComponent("feature-auth", isDirectory: true)
            .path
        let state = AppState(repos: [
            RepoEntry(
                path: "/repo",
                displayName: "repo",
                worktrees: [
                    WorktreeEntry(path: "/repo", branch: "main"),
                    WorktreeEntry(
                        path: worktreePath,
                        branch: "feature/auth"
                    ),
                ]
            ),
        ])
        try state.save(to: stateDirectory)

        #expect(
            WorktreeRemove.resolveTarget(
                "feature/auth",
                stateDirectory: stateDirectory
            ) == .resolved(worktreePath)
        )
        #expect(
            WorktreeRemove.resolveTarget(
                worktreePath,
                stateDirectory: stateDirectory
            ) == .resolved(worktreePath)
        )
        #expect(
            WorktreeRemove.resolveTarget(
                "missing",
                stateDirectory: stateDirectory
            ) == .unknown
        )
    }

    @Test func rejectsAmbiguousNamesAcrossRepositories() throws {
        let stateDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "graftty-remove-ambiguous-\(UUID().uuidString)",
                isDirectory: true
            )
        defer { try? FileManager.default.removeItem(at: stateDirectory) }
        let state = AppState(repos: [
            RepoEntry(
                path: "/repo-a",
                displayName: "repo-a",
                worktrees: [
                    WorktreeEntry(
                        path: "/repo-a/.worktrees/feature",
                        branch: "feature"
                    ),
                ]
            ),
            RepoEntry(
                path: "/repo-b",
                displayName: "repo-b",
                worktrees: [
                    WorktreeEntry(
                        path: "/repo-b/.worktrees/feature",
                        branch: "feature"
                    ),
                ]
            ),
        ])
        try state.save(to: stateDirectory)

        #expect(
            WorktreeRemove.resolveTarget(
                "feature",
                stateDirectory: stateDirectory
            ) == .ambiguous([
                "/repo-a/.worktrees/feature",
                "/repo-b/.worktrees/feature",
            ])
        )
    }

    @Test func forceableFailureIncludesStatusAndRetryInstruction() {
        let status = WorktreeRemoveStatus(
            operationID: "remove-1",
            state: .failed,
            worktreePath: "/repo/.worktrees/feature",
            error: "contains modified or untracked files",
            forceAllowed: true,
            shortStatus: " M tracked.txt\n?? scratch.txt"
        )

        let message = WorktreeRemove.failureMessage(status)
        #expect(message.contains("contains modified or untracked files"))
        #expect(message.contains(" M tracked.txt"))
        #expect(message.contains("?? scratch.txt"))
        #expect(message.contains("Rerun with --force"))
    }

    @MainActor
    @Test func removalStorePreservesFailureDetailsAcrossPolling() {
        let store = CLIWorktreeRemovalStore(terminalRetention: 60)
        let started = store.begin(
            worktreePath: "/repo/.worktrees/feature",
            now: Date(timeIntervalSince1970: 100)
        )
        #expect(started.state == .pending)

        store.markFailed(
            operationID: started.operationID,
            error: "dirty",
            forceAllowed: true,
            shortStatus: "?? scratch.txt",
            now: Date(timeIntervalSince1970: 101)
        )
        let failed = store.status(
            operationID: started.operationID,
            now: Date(timeIntervalSince1970: 102)
        )

        #expect(failed?.state == .failed)
        #expect(failed?.worktreePath == "/repo/.worktrees/feature")
        #expect(failed?.forceAllowed == true)
        #expect(failed?.shortStatus == "?? scratch.txt")
    }

    @MainActor
    @Test func removalStoreMarksSuccessfulRemoval() {
        let store = CLIWorktreeRemovalStore()
        let started = store.begin(
            worktreePath: "/repo/.worktrees/feature"
        )

        #expect(store.hasPendingRemoval(worktreePath: started.worktreePath))
        store.markRemoved(operationID: started.operationID)

        #expect(store.status(operationID: started.operationID)?.state == .removed)
        #expect(!store.hasPendingRemoval(worktreePath: started.worktreePath))
    }
}

@Test("@spec GIT-4.39: When `graftty worktree remove` leaves detached processes running, the application shall print the PID, name and listening ports of each, and with `--dry-run` it shall print them before removing anything.")
@MainActor func worktreeRemoveReportsDetachedProcesses() throws {
    let processes = [DetachedProcess(pid: 42, startTime: 1, name: "node server.ts", ports: [8742]),
                     DetachedProcess(pid: 43, startTime: 1, name: "idb_companion")]
    let dryRun = WorktreeRemove.dryRunLines(.init(worktreePath: "/w", wouldRemove: true, blockers: [], isDirty: false,
                                                  isPinned: false, detachedProcesses: processes))
    #expect(dryRun.suffix(2) == ["  pid=42  node server.ts  port=8742", "  pid=43  idb_companion"])

    var output: [String] = []
    let store = CLIWorktreeRemovalStore()
    let status = store.begin(worktreePath: "/w")
    store.markRemoved(operationID: status.operationID, remainingProcesses: processes)
    try WorktreeRemove.parse(["w"]).waitForRemoval(
        response: .worktreeRemove(try #require(store.status(operationID: status.operationID))), deadline: .distantFuture,
        writeLine: { output.append($0) })
    #expect(output.suffix(3) == ["Detached processes still running:", "  pid=42  node server.ts  port=8742", "  pid=43  idb_companion"])
}

@Suite("@spec GIT-4.33: When `graftty worktree remove` is invoked with `--dry-run` or `--if-merged`, the application shall require the `worktree_remove_preflight` capability and dispatch the distinct `remove_worktree_guarded` wire request; evaluate main-checkout, pin, in-flight, dirty-tree (using porcelain status with untracked files enabled), and optional merge guards (cached `PRStatusStore` `.merged` whose `headSHA` matches live `HEAD` or `git merge-base --is-ancestor -- HEAD <qualifiedDefaultRef>`, failing closed otherwise); return a structured `WorktreeRemoveDryRunResult` without waking or deleting on `--dry-run`; and enforce pin and `--if-merged` guards at admission and immediately before Git worktree deletion (including after stopping any dev container).")
struct CLIWorktreeRemovalGuardTests {
    @Test func flagsReachRequestAndRequirePreflightCapability() throws {
        let plain = try WorktreeRemove.parse(["feature-auth"])
        #expect(plain.requiredCapabilities == [.worktreePinnedRemoval])
        #expect(plain.removalRequest(worktreePath: "/repo/.worktrees/feature-auth")
            == .removeWorktree(worktreePath: "/repo/.worktrees/feature-auth", force: false, pinned: false))

        let dryOnly = try WorktreeRemove.parse(["feature-auth", "--dry-run", "--json"])
        #expect(dryOnly.requiredCapabilities == [.worktreePinnedRemoval, .worktreeRemovePreflight])
        #expect(dryOnly.json)
        #expect(dryOnly.removalRequest(worktreePath: "/repo/.worktrees/feature-auth")
            == .removeWorktreeGuarded(worktreePath: "/repo/.worktrees/feature-auth", force: false, pinned: false, dryRun: true, ifMerged: false))

        let mergedOnly = try WorktreeRemove.parse(["feature-auth", "--if-merged"])
        #expect(mergedOnly.requiredCapabilities == [.worktreePinnedRemoval, .worktreeRemovePreflight])
        #expect(mergedOnly.removalRequest(worktreePath: "/repo/.worktrees/feature-auth")
            == .removeWorktreeGuarded(worktreePath: "/repo/.worktrees/feature-auth", force: false, pinned: false, dryRun: false, ifMerged: true))

        let help = WorktreeRemove.helpMessage()
        #expect(help.contains("--dry-run"))
        #expect(help.contains("--if-merged"))
        #expect(help.contains("--json"))
    }

    @Test func dryRunOutputSupportsJSONAndHumanReadableVerdicts() throws {
        let verdict = WorktreeRemoveDryRunResult(
            worktreePath: "/repo/.worktrees/feature",
            wouldRemove: false,
            blockers: ["contains modified or untracked files"],
            isDirty: true,
            shortStatus: " M app.swift",
            isPinned: false,
            isMerged: true,
            activeAgentCount: 1,
            forceAllowed: true
        )

        let jsonCommand = try WorktreeRemove.parse(["feature", "--dry-run", "--if-merged", "--json"])
        var jsonLines: [String] = []
        try jsonCommand.handleDryRunResponse(.worktreeRemoveDryRun(verdict), writeLine: { jsonLines.append($0) })
        let rawJSON = try #require(jsonLines.first)
        #expect(try JSONDecoder().decode(WorktreeRemoveDryRunResult.self, from: Data(rawJSON.utf8)) == verdict)

        let humanCommand = try WorktreeRemove.parse(["feature", "--dry-run", "--if-merged"])
        var humanLines: [String] = []
        try humanCommand.handleDryRunResponse(.worktreeRemoveDryRun(verdict), writeLine: { humanLines.append($0) })
        #expect(humanLines.first?.contains("would-remove=false") == true)
        #expect(humanLines.first?.contains("merged=true") == true)
        #expect(humanLines.first?.contains("active-agents=1") == true)
        #expect(humanLines.contains("blocker: contains modified or untracked files"))
        #expect(humanLines.contains(" M app.swift"))
        #expect(humanLines.contains("Rerun with --force to remove it anyway."))
    }

    @Test func normalRemovalSupportsJSONOutput() throws {
        let command = try WorktreeRemove.parse(["feature", "--json"])
        let status = WorktreeRemoveStatus(operationID: "op-1", state: .removed, worktreePath: "/repo/.worktrees/feature")
        var lines: [String] = []
        try command.waitForRemoval(response: .worktreeRemove(status), deadline: .distantFuture, writeLine: { lines.append($0) })
        let decoded = try JSONDecoder().decode(WorktreeRemoveStatus.self, from: Data(try #require(lines.first).utf8))
        #expect(decoded == status)
    }

    @Test func dryRunAndIfMergedProbeRefusesOlderApps() throws {
        for arguments in [["feature", "--dry-run"], ["feature", "--if-merged"], ["feature", "--dry-run", "--if-merged"]] {
            let command = try WorktreeRemove.parse(arguments)
            #expect(throws: ExitCode(1)) {
                try command.requirePinnedRemovalSupport(send: { _ in
                    .capabilities(["worktree_pinned_removal"])
                })
            }
            try command.requirePinnedRemovalSupport(send: { _ in
                .capabilities(["worktree_pinned_removal", "worktree_remove_preflight"])
            })
        }
    }

    @MainActor
    @Test func macWorktreeManagementResolvesPRInfoAndQualifiedDefaultBranchRef() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("graftty-wt-mgmt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let originPath = dir.appendingPathComponent("origin.git").path
        let repoPath = dir.appendingPathComponent("repo").path
        _ = try await GitRunner.run(args: ["init", "--bare", "--initial-branch=main", originPath], at: dir.path)
        _ = try await GitRunner.run(args: ["clone", originPath, repoPath], at: dir.path)
        _ = try await GitRunner.run(args: ["-c", "user.name=Test", "-c", "user.email=t@t", "commit", "--allow-empty", "-m", "init"], at: repoPath)
        _ = try await GitRunner.run(args: ["push", "-u", "origin", "main"], at: repoPath)

        let featurePath = repoPath + "/.worktrees/feature"
        let repo = RepoEntry(path: repoPath, displayName: "repo", worktrees: [
            WorktreeEntry(path: repoPath, branch: "main"),
            WorktreeEntry(path: featurePath, branch: "feature"),
        ], defaultBranchHint: "main")
        var state = AppState(repos: [repo])
        let binding = Binding(get: { state }, set: { state = $0 })
        let prStore = PRStatusStore()
        let remoteBranchStore = RemoteBranchStore(list: { _ in
            RemoteBranchSnapshot(
                remoteBranches: [BranchRef(name: "main", lastCommitDate: Date())],
                defaultBranch: "main"
            )
        })
        let inbox = TeamInbox(rootDirectory: dir.appendingPathComponent("inbox"))
        let management = WorktreeManagement(
            appState: binding,
            terminalManager: TerminalManager(socketPath: dir.appendingPathComponent("control.sock").path),
            teamInbox: inbox,
            teamEventDispatcher: TeamEventDispatcher(inbox: inbox, preferencesProvider: { .init() }, templateProvider: { "" }),
            worktreeMonitor: WorktreeMonitor(),
            statsStore: WorktreeStatsStore(),
            prStatusStore: prStore,
            remoteBranchStore: remoteBranchStore,
            worktreeCreations: CLIWorktreeCreationStore(),
            worktreeRemovals: CLIWorktreeRemovalStore()
        )

        #expect(management.prInfo(for: featurePath) == nil)
        let resolvedRef = await management.defaultBranchRef(for: repo)
        #expect(resolvedRef?.fullRef == "refs/remotes/origin/main")
        #expect(resolvedRef?.displayName == "origin/main")

        let expectedPR = PRInfo(
            number: 7, title: "Fix", url: URL(string: "https://example.com/pr/7")!,
            state: .merged, checks: .success, headSHA: "deadbeef", fetchedAt: Date()
        )
        prStore.applyInfoForTesting(worktreePath: featurePath, info: expectedPR)
        #expect(management.prInfo(for: featurePath) == expectedPR)
        #expect(management.prInfo(for: featurePath)?.headSHA == "deadbeef")
    }
}
