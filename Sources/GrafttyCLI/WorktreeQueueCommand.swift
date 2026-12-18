import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct WorktreeBlocked: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "blocked", abstract: "Mark a linked worktree blocked or report a condition check.")
    @Argument(help: "Worktree name, absolute path, or .") var target: String?
    @Option(help: "Condition to verify before continuing") var until: String?
    @Option(help: "Recurring check interval, e.g. 15m, 2h or 1d") var every: String?
    @Option(help: "Active blocker UUID for a check report") var id: String?
    @Option(help: "Result of a successful check") var checked: String?
    @Option(help: "Reason the condition could not be verified") var checkFailed: String?
    @Flag(help: "Read the active blocker without changing it") var status = false

    func action() throws -> WorktreeQueueAction? {
        if status {
            guard until == nil, every == nil, id == nil, checked == nil, checkFailed == nil else {
                throw ValidationError("--status is read only")
            }
            return nil
        }
        if let id {
            guard let uuid = UUID(uuidString: id), let result = checked ?? checkFailed,
                  checked == nil || checkFailed == nil, until == nil, every == nil else {
                throw ValidationError("supply --id UUID and either --checked or --check-failed")
            }
            return .checked(id: uuid, result: result, failed: checkFailed != nil)
        }
        guard checkFailed == nil, checked == nil || until != nil else {
            throw ValidationError("report a check with --id from blocked --status")
        }
        var interval: Int?
        if let every {
            guard until != nil, let unit = every.last, let multiplier = ["m": 60, "h": 3600, "d": 86400][String(unit)],
                  let amount = Int(every.dropLast()), (1...(2_592_000 / multiplier)).contains(amount) else {
                throw ValidationError("use --until CONDITION and --every 15m, 2h or 1d (maximum 30 days)")
            }
            interval = amount * multiplier
        }
        return .block(reason: until, interval: interval, checked: checked)
    }

    func run() throws { try WorktreeQueueCommand.send(target, action()) }
}

struct WorktreeUnblocked: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "unblocked", abstract: "Clear a worktree's blocker and stop recurring checks.")
    @Argument(help: "Worktree name, absolute path, or .") var target: String?
    @Option(help: "Only clear this blocker UUID, then continue in the calling agent") var id: String?
    @Option(help: "Why the work can proceed") var reason: String?

    func run() throws {
        let expected = try id.map { text in
            guard let uuid = UUID(uuidString: text) else { throw ValidationError("expected --id UUID") }
            return uuid
        }
        try WorktreeQueueCommand.send(target, .unblock(id: expected, reason: reason))
    }
}

private enum WorktreeQueueCommand {
    static func send(_ target: String?, _ action: WorktreeQueueAction?) throws {
        let path = try WorktreePinCommand.resolve(target: target, stateDirectory: AppState.defaultDirectory,
                                                  resolveCurrent: { try CLIEnv.resolveWorktree() })
        let owner = TeamMessageInput.currentAgentID(worktreePath: path)
        let response = try CLIEnv.sendRequest(.worktreeQueue(path: path, action: action, agentID: owner))
        guard case .worktreeQueue(let queue) = response else {
            try CLIEnv.expectOk(response, for: "worktree queue")
            return
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        if let blocker = queue?.blocker {
            print(String(decoding: try encoder.encode(blocker), as: UTF8.self))
        } else {
            print(queue == .archived ? "archived" : "unblocked")
        }
    }
}
