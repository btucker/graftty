import Foundation
import Testing
import ArgumentParser
@testable import Graftty
@testable import GrafttyCLI
@testable import GrafttyKit

@Suite("@spec ATTN-1.15: When `pane show <addr>` is invoked against a running pane, the application shall return the last `--lines` lines (default 100) of that pane's `zmx` scrollback as plain text on the CLI's stdout.")
struct PaneShowHandlerTests {
    @Test("Tails 200 lines to the requested 50")
    func tails200To50() {
        let body = (1...200).map { "line\($0)" }.joined(separator: "\n")
        let stubReader = StubZmxHistoryReader(output: body)
        let response = SocketRequestRouter.showPaneResponse(
            sessionName: "graftty-stub", lines: 50, reader: stubReader
        )
        guard case .paneShow(let text) = response else {
            Issue.record("expected .paneShow, got \(response)")
            return
        }
        let lines = text.split(separator: "\n")
        #expect(lines.count == 50)
        #expect(lines.first == "line151")
        #expect(lines.last == "line200")
    }

    @Test("Large scrollback (>64KB) does not deadlock the stub+tail path")
    func largeScrollbackNoDeadlock() {
        // Each line is ~100 bytes; 1000 lines ≈ 100KB, well past the macOS
        // pipe buffer. This exercises only the stub reader, so the actual
        // deadlock fix in `ZmxHistorySubprocessReader` isn't directly
        // covered here — but the test pins down that the stub+tail
        // integration handles large bodies cleanly.
        let body = (1...1000)
            .map { String(repeating: "x", count: 100) + "\($0)" }
            .joined(separator: "\n")
        let stub = StubZmxHistoryReader(output: body)
        let response = SocketRequestRouter.showPaneResponse(
            sessionName: "graftty-stub", lines: 50, reader: stub
        )
        guard case .paneShow(let text) = response else {
            Issue.record("expected .paneShow, got \(response)")
            return
        }
        #expect(text.split(separator: "\n").count == 50)
    }

    private final class StubZmxHistoryReader: ZmxHistoryReader, @unchecked Sendable {
        let output: String
        init(output: String) { self.output = output }
        func history(sessionName: String) throws -> String { output }
    }
}

@Suite("@spec ATTN-1.16: When `pane send <addr> <text>` is invoked, the application shall inject `text` into the addressed pane's PTY and, unless `--no-enter` is set, additionally send Return so TUI consumers in raw mode (Codex, Claude) treat the input as committed. When Graftty's in-memory surface is absent but the pane still has a zmx session, it shall send the same bytes through `zmx send` instead of reporting `pane has no surface`.")
struct PaneSendHandlerTests {
    @Test("Default flag types text and presses Return")
    @MainActor
    func sendsAndCommits() async throws {
        let sink = RecordingPaneInputSink()
        let response = SocketRequestRouter.handleSendPane_forTesting(
            text: "pnpm test", pressEnter: true, sink: sink
        )
        #expect(response == .ok)
        #expect(sink.typedText == ["pnpm test"])
        #expect(sink.returnPresses == 1)
    }

    @Test("--no-enter types text only")
    @MainActor
    func noEnterTypesOnly() async throws {
        let sink = RecordingPaneInputSink()
        let response = SocketRequestRouter.handleSendPane_forTesting(
            text: "y", pressEnter: false, sink: sink
        )
        #expect(response == .ok)
        #expect(sink.typedText == ["y"])
        #expect(sink.returnPresses == 0)
    }

    @Test("Ownership rejection is reported instead of false success")
    @MainActor
    func rejectedWriteReturnsError() {
        let sink = RecordingPaneInputSink(acceptsDelivery: false)
        let response = SocketRequestRouter.handleSendPane_forTesting(
            text: "pnpm test", pressEnter: true, sink: sink
        )

        #expect(response == .error("pane input was not accepted"))
    }

    @Test("Missing surface falls back to the persisted zmx session")
    @MainActor
    func missingSurfaceUsesZmxSession() {
        let writer = RecordingZmxPaneInputWriter()
        let response = SocketRequestRouter.handleSendPaneWithoutSurface_forTesting(
            text: "pnpm test",
            pressEnter: true,
            sessionName: "graftty-a21c104c",
            writer: writer
        )

        #expect(response == .ok)
        #expect(writer.writes == [
            .init(sessionName: "graftty-a21c104c", text: "pnpm test\r")
        ])
    }

    @Test("Missing surface preserves --no-enter")
    @MainActor
    func missingSurfaceNoEnter() {
        let writer = RecordingZmxPaneInputWriter()
        let response = SocketRequestRouter.handleSendPaneWithoutSurface_forTesting(
            text: "y",
            pressEnter: false,
            sessionName: "graftty-a21c104c",
            writer: writer
        )

        #expect(response == .ok)
        #expect(writer.writes == [
            .init(sessionName: "graftty-a21c104c", text: "y")
        ])
    }

    private final class RecordingPaneInputSink: PaneInputSink {
        var typedText: [String] = []
        var returnPresses: Int = 0
        let acceptsDelivery: Bool

        init(acceptsDelivery: Bool = true) {
            self.acceptsDelivery = acceptsDelivery
        }

        func send(text: String, pressEnter: Bool) -> Bool {
            guard acceptsDelivery else { return false }
            typedText.append(text)
            if pressEnter { returnPresses += 1 }
            return true
        }
    }

    private final class RecordingZmxPaneInputWriter: ZmxPaneInputWriter, @unchecked Sendable {
        struct Write: Equatable {
            let sessionName: String
            let text: String
        }

        var writes: [Write] = []

        func send(sessionName: String, text: String) throws {
            writes.append(.init(sessionName: sessionName, text: text))
        }
    }
}

@Suite("@spec ATTN-1.17: When any `pane` subcommand (`list`/`add`/`close`/`show`/`send`) is invoked with a `<wt>` or `<wt>:<id>` address, the application shall resolve the worktree by its branch/member name, its creation-time directory name, or its canonical absolute path and operate on that worktree regardless of the caller's current working directory; an unknown address shall produce a stderr error and a non-zero exit.")
struct WorktreeNameResolutionTests {
    @Test("Resolves branch name to tracked worktree path")
    func resolvesBranchName() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let resolved = WorktreeNameLookup.resolvePath(name: "drag-files", stateDirectory: stateDir)
        #expect(resolved == "/tmp/wt-drag-files")
    }

    @Test("Returns nil for unknown branch name")
    func unknownNameNil() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        #expect(WorktreeNameLookup.resolvePath(name: "nope", stateDirectory: stateDir) == nil)
    }

    @Test("Matches sanitized branch name (the same form `team list` prints)")
    func matchesSanitizedName() throws {
        // `feature/drag files` sanitizes to `feature/drag-files`; the user
        // types the sanitized form (matching `team list` output) and the
        // lookup must find it against the raw branch.
        let stateDir = try makeTempStateWithWorktree(
            branch: "feature/drag files",
            path: "/tmp/wt-feature"
        )
        defer { try? FileManager.default.removeItem(at: stateDir) }
        #expect(
            WorktreeNameLookup.resolvePath(name: "feature/drag-files", stateDirectory: stateDir)
                == "/tmp/wt-feature"
        )
    }

    @Test("Resolves the directory name passed to worktree add when branch differs")
    func resolvesCreationDirectoryName() throws {
        let stateDir = try makeTempStateWithWorktree(
            branch: "unified-coverage-metric",
            path: "/tmp/repo/.worktrees/carp-1681-coverage"
        )
        defer { try? FileManager.default.removeItem(at: stateDir) }

        #expect(
            WorktreeNameLookup.resolvePath(
                name: "carp-1681-coverage",
                stateDirectory: stateDir
            ) == "/tmp/repo/.worktrees/carp-1681-coverage"
        )
        let resolved = try CLIEnv.resolveAddress(
            "carp-1681-coverage",
            stateDirectory: stateDir
        )
        #expect(resolved.path == "/tmp/repo/.worktrees/carp-1681-coverage")
        #expect(resolved.paneID == nil)
    }

    @Test("Resolves the exact absolute address printed by worktree add")
    func resolvesCanonicalAbsoluteAddress() throws {
        let path = "/tmp/repo/.worktrees/carp-1681-coverage"
        let stateDir = try makeTempStateWithWorktree(
            branch: "unified-coverage-metric",
            path: path
        )
        defer { try? FileManager.default.removeItem(at: stateDir) }

        #expect(WorktreeNameLookup.resolvePath(name: path, stateDirectory: stateDir) == path)
        let resolved = try CLIEnv.resolveAddress(path, stateDirectory: stateDir)
        #expect(resolved.path == path)
        #expect(resolved.paneID == nil)
    }

    @Test("Rejects a short alias that matches more than one worktree")
    func ambiguousShortNameRequiresAbsolutePath() throws {
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("graftty-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateDir,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: stateDir) }

        var state = AppState()
        state.addRepo(RepoEntry(
            path: "/tmp/repo-a",
            displayName: "repo-a",
            worktrees: [
                WorktreeEntry(
                    path: "/tmp/repo-a/.worktrees/shared",
                    branch: "first"
                ),
            ]
        ))
        state.addRepo(RepoEntry(
            path: "/tmp/repo-b",
            displayName: "repo-b",
            worktrees: [
                WorktreeEntry(
                    path: "/tmp/repo-b/.worktrees/second",
                    branch: "shared"
                ),
            ]
        ))
        try state.save(to: stateDir)

        #expect(
            WorktreeNameLookup.resolvePathResult(
                name: "shared",
                stateDirectory: stateDir
            ) == .ambiguous([
                "/tmp/repo-a/.worktrees/shared",
                "/tmp/repo-b/.worktrees/second",
            ])
        )

        let stderr = CapturingTextSink()
        #expect(throws: ExitCode.self) {
            _ = try CLIEnv.resolveAddress(
                "shared",
                stderr: stderr,
                stateDirectory: stateDir
            )
        }
        #expect(stderr.text.contains("ambiguous worktree 'shared'"))
        #expect(stderr.text.contains("/tmp/repo-a/.worktrees/shared"))
        #expect(stderr.text.contains("/tmp/repo-b/.worktrees/second"))
    }

    @Test("Absolute path with a colon remains addressable")
    func absolutePathContainingColonResolves() throws {
        let path = "/tmp/Project: Next/.worktrees/carp-1681"
        let stateDir = try makeTempStateWithWorktree(
            branch: "unified-coverage",
            path: path
        )
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let resolved = try CLIEnv.resolveAddress(path + ":2", stateDirectory: stateDir)
        #expect(resolved.path == path)
        #expect(resolved.paneID == 2)
    }
}

/// One worktree outside `.worktrees`, whose directory and branch differ.
private func sidebarNameRepos(extra: [WorktreeEntry] = []) -> [RepoEntry] {
    [RepoEntry(path: "/tmp/harbor-api", displayName: "harbor-api", worktrees: [
        WorktreeEntry(path: "/tmp/harbor-api", branch: "develop"),
        WorktreeEntry(path: "/tmp/harbor-api-fix-login", branch: "fix-login"),
    ] + extra)]
}

@Suite("@spec ATTN-1.33: If a worktree name given to the CLI matches no path, custom name, branch name, or `.worktrees` directory name, then the application shall resolve it as the name the sidebar shows for a linked worktree, and shall reject the name when more than one worktree shows it.")
struct SidebarNameAddressTests {
    @Test func sidebarNameResolves() {
        let repos = sidebarNameRepos()
        for name in ["harbor-api-fix-login", "fix-login"] {
            #expect(WorktreeNameLookup.resolve(name: name, in: repos) == .found("/tmp/harbor-api-fix-login"))
        }
        // The main checkout's label is a branch it may not have checked out.
        #expect(WorktreeNameLookup.resolve(name: "main", in: repos) == .notFound)
    }

    @Test func branchNameWinsOverAnotherWorktreesSidebarName() {
        let repos = sidebarNameRepos(extra: [
            WorktreeEntry(path: "/tmp/elsewhere", branch: "harbor-api-fix-login"),
        ])
        #expect(WorktreeNameLookup.resolve(name: "harbor-api-fix-login", in: repos) == .found("/tmp/elsewhere"))
    }

    @Test func sharedSidebarNameIsAmbiguous() {
        let other = RepoEntry(path: "/tmp/other", displayName: "other", worktrees: [
            WorktreeEntry(path: "/tmp/copies/harbor-api-fix-login", branch: "unrelated"),
        ])
        #expect(WorktreeNameLookup.resolve(name: "harbor-api-fix-login", in: sidebarNameRepos() + [other])
            == .ambiguous(["/tmp/copies/harbor-api-fix-login", "/tmp/harbor-api-fix-login"]))
    }

    @Test func teamAddressAcceptsSidebarName() throws {
        let repos = sidebarNameRepos()
        let team = try #require(TeamView.team(for: repos[0].worktrees[0], in: repos))
        #expect(team.memberNamed("harbor-api-fix-login")?.worktreePath == "/tmp/harbor-api-fix-login")
        #expect(team.memberNamed("fix-login")?.worktreePath == "/tmp/harbor-api-fix-login")
    }

    /// Without a custom name, the main checkout's label is only a branch.
    @Test func renamedMainCheckoutHasASidebarName() throws {
        var repos = sidebarNameRepos()
        repos[0].worktrees[0].customName = "Harbor home"
        let team = try #require(TeamView.team(for: repos[0].worktrees[1], in: repos))
        #expect(team.memberNamed("Harbor home")?.worktreePath == "/tmp/harbor-api")
        #expect(team.memberNamed("develop")?.sidebarName == "Harbor home")
        #expect(WorktreeNameLookup.resolve(name: "Harbor home", in: repos) == .found("/tmp/harbor-api"))
    }
}

@Suite("@spec ATTN-1.34: When `graftty worktree list` or `graftty team list` prints a worktree whose sidebar name differs from its CLI name, the application shall print both names and shall keep the CLI name in the existing name field.")
struct SidebarNameOutputTests {
    private func item(at index: Int) -> WorktreeListItem {
        let repo = sidebarNameRepos()[0]
        return WorktreeSummaryBuilder.listItem(for: repo.worktrees[index], in: repo, hostID: "local", hostLabel: "Mac",
                                               isLocal: true, prInfo: nil, presenceRecords: [])
    }

    @Test func worktreeListShowsBothNames() throws {
        let linked = item(at: 1)
        #expect(linked.name == "fix-login")
        #expect(linked.sidebarName == "harbor-api-fix-login")
        #expect(item(at: 0).sidebarName == nil)
        let host = WorktreeListHostStatus(id: "local", label: "Mac", isLocal: true, status: .connected)
        let lines = WorktreeList.formatHuman(WorktreeListResult(hosts: [host], worktrees: [item(at: 0), linked]))
        #expect(lines.last?.contains("fix-login ") == true)
        #expect(lines.last?.contains("sidebar:harbor-api-fix-login") == true)
        #expect(lines.filter { $0.contains("sidebar:") }.count == 1)
    }

    @Test func teamListShowsBothNames() {
        func member(_ name: String, label: String?, project: String? = nil) -> TeamListMember {
            TeamListMember(name: name, branch: "fix-login", worktreePath: "/tmp/harbor-api-fix-login",
                           isMainWorktree: false, isRunning: false, projectName: project, worktreeName: label)
        }
        #expect(TeamOutput.memberLine(member("fix-login", label: "harbor-api-fix-login"))
            .hasSuffix("  sidebar=harbor-api-fix-login"))
        #expect(!TeamOutput.memberLine(member("fix-login", label: nil)).contains("sidebar="))
        #expect(!TeamOutput.memberLine(member("harbor-api/fix-login", label: "fix-login", project: "harbor-api"))
            .contains("sidebar="))
        // The roster puts the host's name in front.
        #expect(!TeamOutput.memberLine(member("Mac mini/harbor-api/fix-login", label: "fix-login", project: "harbor-api"))
            .contains("sidebar="))
        #expect(TeamOutput.memberLine(member("Mac mini/harbor-api/fix-login", label: "Login work", project: "harbor-api"))
            .hasSuffix("  sidebar=Login work"))
    }
}

@Suite("""
@spec ATTN-1.19: When `pane show` or `pane send` is invoked against a worktree that has more than one pane and the address omits the `<id>` part, the application shall print the equivalent of `pane list <wt>` to stderr, append a 'specify a pane' hint, and exit non-zero. With exactly one pane, the bare-worktree form shall target that pane.
""")
struct PaneShowAmbiguityTests {
    @Test("Bare worktree with >1 panes triggers list-and-error")
    func multiPaneBareWt() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [
            .paneList([
                PaneInfo(id: 1, title: "zsh", focused: true),
                PaneInfo(id: 2, title: "claude", focused: false),
            ])
        ]
        let stdout = CapturingTextSink()
        let stderr = CapturingTextSink()
        let exit = PaneShowDispatcher.run(
            address: "drag-files",
            lines: 100,
            transport: transport,
            stdout: stdout,
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 1)
        #expect(stderr.text.contains("specify a pane"))
        // The full list should be embedded — the equivalent of `pane list`.
        #expect(stderr.text.contains("zsh"))
        #expect(stderr.text.contains("claude"))
    }

    @Test("Bare worktree with 1 pane targets it (no error)")
    func singlePaneBareWt() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [
            .paneList([PaneInfo(id: 1, title: "zsh", focused: true)]),
            .paneShow("history-output\n"),
        ]
        let stdout = CapturingTextSink()
        let stderr = CapturingTextSink()
        let exit = PaneShowDispatcher.run(
            address: "drag-files",
            lines: 100,
            transport: transport,
            stdout: stdout,
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 0)
        #expect(stdout.text.contains("history-output"))
        #expect(stderr.text.isEmpty)
    }
}

@Suite("""
@spec ATTN-1.18: When `pane show` or `pane send` is invoked against a worktree that is not in the `running` state, the application shall fail with a `worktree not running` error rather than auto-launch the worktree's panes.
""")
struct PaneShowClosedWorktreeTests {
    @Test("Server `.error(\"worktree not running\")` is surfaced verbatim")
    func surfacesWorktreeNotRunning() throws {
        // The CLI sees a `.paneList` request return `.error("worktree not running")`
        // when the worktree is closed (per the app handler from Task 4); surface
        // the message verbatim and exit 1 — don't fall back to auto-launching.
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [.error("worktree not running")]
        let stderr = CapturingTextSink()
        let exit = PaneShowDispatcher.run(
            address: "drag-files",
            lines: 100,
            transport: transport,
            stdout: CapturingTextSink(),
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 1)
        #expect(stderr.text.contains("worktree not running"))
    }
}

@Suite("@spec ATTN-1.22: When `pane show` or `pane send` errors out due to ambiguity, unknown worktree, or missing-current-worktree, the error text shall include the literal next-step invocation the caller should run.")
struct PaneShowNextStepHintTests {
    @Test("Ambiguity hint includes the literal next command")
    func ambiguityIncludesNextCommand() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [.paneList([
            PaneInfo(id: 1, title: "zsh", focused: true),
            PaneInfo(id: 2, title: "claude", focused: false),
        ])]
        let stderr = CapturingTextSink()
        _ = PaneShowDispatcher.run(
            address: "drag-files",
            lines: 100,
            transport: transport,
            stdout: CapturingTextSink(),
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(stderr.text.contains("graftty pane show drag-files:<id>"))
    }

    @Test("Unknown-worktree error includes a 'graftty team list' next step")
    func unknownWorktreeIncludesNextCommand() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let stderr = CapturingTextSink()
        let exit = PaneShowDispatcher.run(
            address: "no-such-wt",
            lines: 100,
            transport: StubSocketTransport(), // not consulted; resolution fails first
            stdout: CapturingTextSink(),
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 1)
        #expect(stderr.text.contains("unknown worktree 'no-such-wt'"))
        #expect(stderr.text.contains("graftty team list"))
    }
}

@Suite("pane send applies same ambiguity rules as pane show")
struct PaneSendAmbiguityTests {
    @Test("Bare worktree with >1 panes prints list and exits 1")
    func multiPaneBareWtSend() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [.paneList([
            PaneInfo(id: 1, title: "zsh", focused: true),
            PaneInfo(id: 2, title: "claude", focused: false),
        ])]
        let stderr = CapturingTextSink()
        let exit = PaneSendDispatcher.run(
            address: "drag-files",
            text: "pnpm test",
            pressEnter: true,
            transport: transport,
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 1)
        #expect(stderr.text.contains("specify a pane"))
        #expect(stderr.text.contains("graftty pane send drag-files:<id>"))
    }

    @Test("Single pane bare-wt sends ok")
    func singlePaneBareWtSend() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [
            .paneList([PaneInfo(id: 1, title: "zsh", focused: true)]),
            .ok,
        ]
        let stderr = CapturingTextSink()
        let exit = PaneSendDispatcher.run(
            address: "drag-files",
            text: "pnpm test",
            pressEnter: true,
            transport: transport,
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 0)
        #expect(stderr.text.isEmpty)
    }

    @Test("Worktree-not-running error from app is surfaced verbatim")
    func sendSurfacesWorktreeNotRunning() throws {
        let stateDir = try makeTempStateWithWorktree(branch: "drag-files", path: "/tmp/wt-drag-files")
        defer { try? FileManager.default.removeItem(at: stateDir) }
        let transport = StubSocketTransport()
        transport.queue = [.error("worktree not running")]
        let stderr = CapturingTextSink()
        let exit = PaneSendDispatcher.run(
            address: "drag-files",
            text: "ls",
            pressEnter: true,
            transport: transport,
            stderr: stderr,
            stateDirectory: stateDir
        )
        #expect(exit == 1)
        #expect(stderr.text.contains("worktree not running"))
    }
}

func makeTempStateWithWorktree(branch: String, path: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("graftty-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var state = AppState()
    state.addRepo(RepoEntry(
        path: "/tmp/repo",
        displayName: "repo",
        worktrees: [WorktreeEntry(path: path, branch: branch)]
    ))
    try state.save(to: dir)
    return dir
}

final class StubSocketTransport: SocketTransport, @unchecked Sendable {
    var queue: [ResponseMessage] = []
    func send(_ message: NotificationMessage) -> ResponseMessage {
        guard !queue.isEmpty else {
            fatalError("StubSocketTransport: queue empty for \(message)")
        }
        return queue.removeFirst()
    }
}

final class CapturingTextSink: TextSink, @unchecked Sendable {
    private(set) var text: String = ""
    func write(_ text: String) { self.text += text }
}

/// Wiring-level tests for ATTN-1.21: the helper itself is spec'd in
/// `SubcommandSuggestionsTests`; here we prove that
/// `GrafttyCLIEntryPoint` actually invokes it on the real error path,
/// so a `graftty paen list` invocation surfaces the hint to stderr.
@Suite("ATTN-1.21 wiring: GrafttyCLIEntryPoint feeds parser errors through SubcommandSuggestions before exiting, so the rendered stderr text carries the hint.")
struct DidYouMeanWiringTests {
    @Test("Top-level typo gets pane suggestion")
    func paneTypo() {
        let augmented = GrafttyCLIErrorEnricher.enrich(
            "Error: Unexpected argument 'paen'",
            attemptedSubcommand: "paen",
            knownAtThatLevel: ["pane", "team", "notify", "internal"]
        )
        #expect(augmented.contains("Did you mean 'pane'?"))
    }

    @Test("Inner-level typo gets pane-subcommand suggestion")
    func paneShowTypo() {
        let augmented = GrafttyCLIErrorEnricher.enrich(
            "Error: Unexpected argument 'shwo'",
            attemptedSubcommand: "shwo",
            knownAtThatLevel: ["list", "add", "close", "show", "send"]
        )
        #expect(augmented.contains("Did you mean 'show'?"))
    }

    @Test("Distance-3+ typo doesn't suggest")
    func farTypo() {
        let augmented = GrafttyCLIErrorEnricher.enrich(
            "Error: Unexpected argument 'xyzzy'",
            attemptedSubcommand: "xyzzy",
            knownAtThatLevel: ["pane", "team", "notify"]
        )
        #expect(!augmented.contains("Did you mean"))
    }

    @Test("End-to-end: `graftty paen list` produces 'Did you mean pane'")
    func endToEndPaneTypo() throws {
        try expectStderrContains(args: ["paen", "list"], substring: "Did you mean 'pane'?")
    }

    @Test("End-to-end: `graftty pane shwo` produces 'Did you mean show'")
    func endToEndShowTypo() throws {
        try expectStderrContains(args: ["pane", "shwo"], substring: "Did you mean 'show'?")
    }

    /// Runs `graftty-cli` with `args` and asserts `substring` appears in
    /// stderr. Skips when the binary isn't built (a partial `swift test`
    /// run that doesn't build the executable target shouldn't fail this
    /// suite — the unit-level enricher tests above are the load-bearing
    /// assertions).
    private func expectStderrContains(args: [String], substring: String) throws {
        let exec = URL(fileURLWithPath: ".build/debug/graftty-cli")
        guard FileManager.default.isExecutableFile(atPath: exec.path) else { return }
        let process = Process()
        process.executableURL = exec
        process.arguments = args
        let stderr = Pipe()
        process.standardError = stderr
        process.standardOutput = Pipe()
        try process.run()
        process.waitUntilExit()
        let text = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(text.contains(substring))
    }
}

@Suite("@spec ATTN-1.23: The Graftty Team provider skill shall name the `pane list` / `pane show` / `pane send` commands, warn that `pane send` writes directly to the PTY without an inbox or consent layer, and point to `graftty pane send --help` for details.")
struct TeamSkillPaneBulletsTests {
    @Test("Skill text includes pane control commands")
    func skillHasPaneBullets() throws {
        let skill = try GrafttyTeamSkillText.load(reference: "worktrees")
        #expect(skill.contains("graftty pane list"))
        #expect(skill.contains("graftty pane show"))
        #expect(skill.contains("graftty pane send"))
        #expect(skill.contains("graftty pane send --help"))
    }

    @Test("Skill text flags lack of consent layer for pane send")
    func skillWarnsAboutPaneSend() throws {
        let skill = try GrafttyTeamSkillText.load(reference: "worktrees")
        #expect(skill.contains("no inbox or consent layer"))
    }
}

@Suite("Pane subcommands ship with worked-example discussion blocks")
struct PaneDiscussionTextTests {
    @Test("`graftty pane show --help` includes <wt>:<id> example")
    func showHelpHasExamples() throws {
        let help = PaneShow.helpMessage()
        #expect(help.contains("drag-files:1"))
        #expect(help.contains("Examples:"))
    }

    @Test("`graftty pane send --help` warns about no consent layer")
    func sendHelpWarns() throws {
        let help = PaneSend.helpMessage()
        #expect(help.contains("no inbox") || help.contains("consent"))
    }

    @Test("`graftty pane list --help` documents the optional <wt>")
    func listHelpExtended() throws {
        let help = PaneList.helpMessage()
        #expect(help.contains("worktree") || help.contains("<worktree>"))
    }

    @Test("`graftty pane --help` shows the address grammar")
    func paneHelpShowsGrammar() throws {
        let help = Pane.helpMessage()
        #expect(help.contains("<worktree>:<id>") || help.contains("worktree>:<id"))
    }

    @Test("`graftty pane add --help` includes a worktree-name example")
    func addHelpHasExample() throws {
        let help = PaneAdd.helpMessage()
        #expect(help.contains("drag-files") || help.contains("<worktree>"))
    }

    @Test("`graftty pane close --help` includes both id forms")
    func closeHelpHasExamples() throws {
        let help = PaneClose.helpMessage()
        #expect(help.contains("graftty pane close 2") || help.contains("close 2"))
        #expect(help.contains("drag-files:2") || help.contains("<worktree>:<id>"))
    }
}
