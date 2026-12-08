import ArgumentParser
import GrafttyKit

struct WorktreeRename: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Change a worktree’s display name",
        discussion: "Use a tracked name, absolute path, or . for the current worktree. The Git directory and branch keep their existing names."
    )

    @Argument(help: "Tracked worktree name, absolute path, or . for the current worktree")
    var target: String

    @Argument(help: "New display name")
    var name: String

    @Option(help: "Saved name or device ID of the connected host that owns the worktree")
    var remote: String?

    func validate() throws {
        if remote != nil && target == "." {
            throw ValidationError("With --remote, specify a worktree name or absolute path on the saved host.")
        }
    }

    func run() throws {
        let resolvedTarget = target == "." && remote == nil ? try CLIEnv.resolveWorktree() : target
        try CLIEnv.expectOk(
            CLIEnv.sendRequest(.renameWorktree(target: resolvedTarget, name: name, remote: remote)),
            for: "worktree rename"
        )
    }
}

struct RemoteRename: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Change the saved name of a remote host",
        discussion: "Use the exact saved name shown by graftty remote hosts or a device ID. The name is stored on this Mac."
    )

    @Argument(help: "Saved host name or device ID")
    var target: String

    @Argument(help: "New display name")
    var name: String

    func run() throws {
        try CLIEnv.expectOk(CLIEnv.sendRequest(.renameRemoteMac(target: target, name: name)), for: "remote rename")
    }
}
