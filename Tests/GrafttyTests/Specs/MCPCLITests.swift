import ArgumentParser
import Foundation
import Testing
@testable import GrafttyCLI
@testable import GrafttyKit

@Suite("MCP CLI command")
struct MCPCLITests {
    @Test func rootCommandRegistersMCPSubcommand() throws {
        let parsed = try GrafttyCLI.parseAsRoot(["mcp"])
        #expect(parsed is MCPCommand)
        #expect(MCPCommand.configuration.commandName == "mcp")
    }

    @Test func makeServerCapturesCallerIdentityFromLaunchEnvironment() {
        let server = MCPCommand.makeServer(
            environment: [
                "ZMX_SESSION": "zmx-cli-pane",
                "GRAFTTY_AGENT_ID": "claude-abcdef012345",
                "GRAFTTY_MANAGED_AGENT_ID": "managed-cli-1",
                "GRAFTTY_ASSIGNMENT_ID": "33333333-3333-3333-3333-333333333333",
                "CLAUDE_CODE_SESSION_ID": "claude-sess-7",
                "PWD": "/stale-parent",
            ],
            workingDirectory: "/repo/.worktrees/cli-test",
            send: { _ in .ok }
        )
        #expect(server.callerIdentity.paneSessionName == "zmx-cli-pane")
        #expect(server.callerIdentity.explicitAgentID == "claude-abcdef012345")
        #expect(server.callerIdentity.managedAgentID == "managed-cli-1")
        #expect(server.callerIdentity.assignmentID == "33333333-3333-3333-3333-333333333333")
        #expect(server.callerIdentity.providerRuntime == .claude)
        #expect(server.callerIdentity.providerSessionID == "claude-sess-7")
        #expect(server.callerIdentity.workingDirectory == "/repo/.worktrees/cli-test")

        let pwdFallback = MCPCommand.makeServer(
            environment: ["PWD": "/repo/.worktrees/from-pwd"],
            workingDirectory: "",
            send: { _ in .ok }
        )
        #expect(pwdFallback.callerIdentity.workingDirectory == "/repo/.worktrees/from-pwd")
    }
}
