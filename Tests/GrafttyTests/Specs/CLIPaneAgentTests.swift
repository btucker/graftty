import Foundation
import ArgumentParser
import Testing
@testable import Graftty
@testable import GrafttyCLI
@testable import GrafttyKit

@Suite("CLI pane add agent launch")
struct CLIPaneAgentTests {
    @Test("@spec ATTN-1.31: When a managed agent launch into an existing worktree is retried after a lost reply, the CLI shall reuse the operation ID during transport retries and accept the same ID on a later invocation.", arguments: [false, true])
    func retriesReuseLaunchOperation(compatibilityCommand: Bool) throws {
        let path = "/repo/review"
        let task = "Review the diff"
        let id = UUID().uuidString
        let flags = ["--prompt", task, "--operation-id", id]
        func parseRequest() throws -> AgentControlRequest {
            if compatibilityCommand {
                let command = try PaneAdd.parse([path, "--agent", "codex"] + flags)
                return try command.launchRequest(path: path, provider: .codex, initialTask: command.prompt)
            }
            let command = try AgentAdd.parse(["Codex", "--worktree", path, "--provider", "codex"] + flags)
            return try command.launchRequest(target: path, initialTask: command.prompt)
        }
        #expect(throws: (any Error).self) { _ = try AgentAdd.parse(["new", "--operation-id", id]) }
        let first = try parseRequest()
        let later = try parseRequest()
        #expect(first == later)
        #expect(first.operationID == id.lowercased())
        #expect(first.prompt == task)
        #expect(first.worktree == path)
        #expect(first.provider == .codex)
        var attempts: [NotificationMessage] = []
        _ = try WorktreeAdd.sendRequestRetryingTimeout(.agent(first), operationID: id,
            deadline: .distantFuture, send: { message in
                attempts.append(message)
                if attempts.count == 1 { throw CLIError.socketClosedWithoutResponse }
                return .agents([])
            }, sleep: { _ in })
        #expect(attempts == [.agent(first), .agent(later)])
    }

    @Test("A lost reply followed by an absent host keeps the launch ID available")
    func hostExitAfterLostReplyReportsOperation() {
        let id = UUID().uuidString
        let request = AgentControlRequest(action: .add, callerWorktree: "/repo", worktree: "/repo", operationID: id)
        var attempts = 0
        var errors: [String] = []
        #expect(throws: ExitCode.self) {
            _ = try WorktreeAdd.sendRequestRetryingTimeout(.agent(request), operationID: id, deadline: .distantFuture,
                send: { _ in
                    attempts += 1
                    throw attempts == 1 ? CLIError.socketClosedWithoutResponse : CLIError.appNotRunning
                }, sleep: { _ in }, writeError: { errors.append($0) })
        }
        #expect(attempts == 2)
        #expect(errors.last?.contains("--operation-id \(id)") == true)
    }

    @Test("@spec ZMX-9.12: When the CLI requests a new pane or worktree from a zmx terminal, the application shall carry the source pane's session identity through request encoding so startup can inherit its controlling client's dimensions.")
    func startupRequestsCarrySourcePaneIdentity() throws {
        let environment = ["ZMX_SESSION": "graftty-source"]
        let pane = try PaneAdd.parse([]).request(path: "/repo", environment: environment)
        let worktree = try WorktreeAdd.parse(["fix"]).creationRequest(callerWorktree: "/repo",
            names: ("fix", "fix"), agentRuntime: nil, resolvedPrompt: nil, environment: environment)
        for request in [pane, worktree] {
            let decoded = try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(request))
            switch decoded {
            case .addPane(let payload): #expect(payload.sourcePaneSessionName == "graftty-source")
            case .createWorktree(let payload): #expect(payload.sourcePaneSessionName == "graftty-source")
            default: Issue.record("Unexpected startup request")
            }
        }
    }
    @Test("@spec ATTN-1.24: When `graftty pane add` is invoked with `--agent <codex|claude|antigravity>`, the CLI shall request an agent launch in the new pane with the initial task from `--prompt` or `--prompt-stdin`, and shall reject a prompt flag without `--agent`, both prompt flags together, `--agent` with `--command`, and an unknown runtime.")
    func agentFlagsBuildAgentRequest() throws {
        let command = try PaneAdd.parse(["review-wt", "--agent", "codex", "--prompt", "Review the diff"])
        let path = "/repo/.worktrees/review-wt"
        let request = try command.launchRequest(path: path, provider: .codex, initialTask: command.prompt)
        #expect(request.worktree == path)
        #expect(request.provider == .codex)
        #expect(request.prompt == "Review the diff")
        #expect(request.operationID.flatMap(UUID.init(uuidString:)) != nil)

        _ = try PaneAdd.parse(["--agent", "claude", "--prompt-stdin"])
        for invalid in [
            ["--prompt", "x"],
            ["--prompt-stdin"],
            ["--agent", "codex", "--prompt", "x", "--prompt-stdin"],
            ["--agent", "codex", "--command", "codex"],
            ["--agent", "gemini"],
            ["--agent", "codex", "--operation-id", "invalid"],
            ["--operation-id", UUID().uuidString],
        ] {
            #expect(throws: (any Error).self) { _ = try PaneAdd.parse(invalid) }
        }
    }

    @Test("@spec ATTN-1.27: If an add-pane request carries an agent prompt without an agent runtime, or an agent runtime together with a command, then the application shall reject it before splitting a pane.")
    func appRejectsInvalidAgentPaneRequests() {
        #expect(CLIWorktreeCreationPolicy.paneAddError(
            agentRuntime: nil, command: nil, agentPrompt: "x") != nil)
        #expect(CLIWorktreeCreationPolicy.paneAddError(
            agentRuntime: .codex, command: "codex", agentPrompt: nil) != nil)
        #expect(CLIWorktreeCreationPolicy.paneAddError(
            agentRuntime: .codex, command: nil, agentPrompt: "x") == nil)
        #expect(CLIWorktreeCreationPolicy.paneAddError(
            agentRuntime: nil, command: "pnpm test", agentPrompt: nil) == nil)
    }

    @Test("@spec ATTN-1.28: When a pane added with `graftty pane add --agent` is destroyed, the application shall delete that pane's staged agent prompt file and withdraw its pending durable initial task, so a pane closed before its agent starts leaves no task behind for the next agent of that runtime.")
    @MainActor
    func destroyedPaneRunsStagedLaunchCleanup() {
        let manager = TerminalManager(socketPath: "/tmp/graftty-pane-prompt-test.sock")
        let pane = PaneSlotID()
        var cleanups = 0
        manager.trackStagedLaunch(for: pane) { cleanups += 1 }

        manager.destroySurface(terminalID: PaneSlotID())
        #expect(cleanups == 0)
        manager.destroySurface(terminalID: pane)
        #expect(cleanups == 1)
        manager.destroySurface(terminalID: pane)
        #expect(cleanups == 1)
    }

    @Test("`graftty pane add --help` documents --agent, --prompt-stdin, and exact-ID addressing")
    func helpDocumentsAgentLaunch() {
        let help = PaneAdd.helpMessage()
        #expect(help.contains("--agent"))
        #expect(help.contains("--prompt-stdin"))
        #expect(help.contains("only when no other agent of that runtime"))
    }

    @Test("A plain `pane add --command` request carries no agent fields")
    func commandRequestHasNoAgent() throws {
        let command = try PaneAdd.parse(["--command", "pnpm test"])
        let request = command.request(path: "/wt", environment: [:])
        #expect(request == .addPane(path: "/wt", direction: .right, command: "pnpm test"))
    }
}
