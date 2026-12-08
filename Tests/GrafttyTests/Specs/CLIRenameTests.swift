import Testing
@testable import GrafttyCLI

struct CLIRenameTests {
    @Test func parsesWorktreeRenameWithRemoteOwner() throws {
        let command = try #require(
            GrafttyCLI.parseAsRoot(["worktree", "rename", "fix-auth", "Auth review", "--remote", "Build Mac"]) as? WorktreeRename
        )
        #expect(command.target == "fix-auth")
        #expect(command.name == "Auth review")
        #expect(command.remote == "Build Mac")
    }

    @Test func parsesRemoteHostRename() throws {
        let command = try #require(
            GrafttyCLI.parseAsRoot(["remote", "rename", "Studio Mac", "Build Mac"]) as? RemoteRename
        )
        #expect(command.target == "Studio Mac")
        #expect(command.name == "Build Mac")
    }
}
