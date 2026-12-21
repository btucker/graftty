import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Context: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Read retained context and publish only what changed",
        subcommands: [ContextUpdate.self, ContextShow.self])
}

struct ContextUpdate: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "update", abstract: "Publish changed context groups or explicit attention")
    @Flag(name: .long, help: "Read JSON with optional purpose, now, decisions, historyEntry, revisions, attention, emoji, icon, worktreeName with icon, or unchanged")
    var stdin = false

    func run() throws {
        guard stdin else { throw ValidationError("pass --stdin with a context update JSON object") }
        let recap = try Self.decodeUpdate(FileHandle.standardInput.readDataToEndOfFile())
        let worktree = try CLIEnv.resolveWorktree()
        let handoff = AttentionFileHandoff()
        guard let agentID = AttentionReportIdentity.currentAgentID(worktreePath: worktree)
            ?? AttentionReportIdentity.unmanagedAgent(environment: ProcessInfo.processInfo.environment)?.agentID else {
            throw ValidationError("an active agent session is required")
        }
        try Self.publish(recap, worktree: worktree, agentID: agentID, handoff: handoff)
    }

    static func publish(_ recap: AttentionRecap, worktree: String, agentID: String, handoff: AttentionFileHandoff) throws {
        let snapshot = try ContextShow.read(worktree: worktree, handoff: handoff)
        if snapshot.brief == nil && !(recap.contextUpdate?.purpose != nil && recap.contextUpdate?.now != nil)
            && !Self.setsOnlyRole(recap.contextUpdate) {
            // The host may consume initialization between the first read and the queue scan.
            let queued = try handoff.hasQueuedContextInitialization(worktree: worktree, agentID: agentID)
            guard try queued || ContextShow.read(worktree: worktree, handoff: handoff).brief != nil else {
                throw ValidationError("the first context update needs purpose (title and context) and now (summary and optional next)")
            }
        }
        try handoff.publish(recap, worktree: worktree, agentID: agentID)
    }

    /// A role describes the reporting agent, so it needs no worktree context first (CONTEXT-97).
    static func setsOnlyRole(_ update: WorktreeContextUpdate?) -> Bool {
        guard var update, update.role != nil else { return false }
        var empty = WorktreeContextUpdate()
        update.role = nil; update.receiptID = nil; empty.receiptID = nil
        return update == empty
    }

    static func decodeUpdate(_ data: Data) throws -> AttentionRecap {
        let allowed: Set<String> = ["purpose", "now", "decisions", "historyEntry", "attention", "unchanged",
                                    "emoji", "emojiAlternatives", "icon", "iconDescription", "worktreeName", "role", "revisions"]
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ValidationError("expected a context update JSON object")
        }
        if let unknown = object.keys.sorted().first(where: { !allowed.contains($0) }) {
            throw ValidationError("unknown context update field: \(unknown)")
        }
        var update = try JSONDecoder().decode(WorktreeContextUpdate.self, from: data)
        update.receiptID = UUID()
        if let icon = update.icon {
            // An oversized suggestion should never cost the agent its entire first report.
            if let name = update.worktreeName, name.utf8.count > WorktreeContextUpdate.maximumNameBytes {
                update.worktreeName = nil
            }
            do { update.icon = try WorktreeDrawingSVG.validate(icon) } catch {
                throw ValidationError("the worktree drawing in \"icon\" was rejected: \(error)")
            }
        }
        if let illustration = update.attention?.illustration, !illustration.isValid {
            throw ValidationError("attention.illustration needs a valid 96 by 64 worktree SVG and a one-line description of up to 300 characters")
        }
        guard update.isValid else {
            throw ValidationError("supply changed context groups, an ask (question and optional background, options, and up to four files of at most 200 characters), a notice (message), or unchanged: true by itself; fields must be brief and valid")
        }
        return AttentionRecap(update: update)
    }
}

struct ContextShow: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "show", abstract: "Read retained context for the current or another worktree")

    @Option(name: .long, help: "Target worktree name, path, or graftty-mac:// address")
    var worktree: String?

    @Option(name: .long, help: "Paired remote host name or device ID (requires --worktree)")
    var remote: String?

    @Flag(name: .long, help: "Print the retained context snapshot as JSON")
    var json = false

    func validate() throws {
        if let worktree, worktree.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--worktree must not be empty")
        }
        if let remote, remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--remote must not be empty")
        }
        if remote != nil && worktree == nil {
            throw ValidationError("--remote requires --worktree")
        }
    }

    func run() throws {
        try execute()
    }

    func execute(
        handoff: AttentionFileHandoff = AttentionFileHandoff(),
        resolveCurrentWorktree: () throws -> String = { try CLIEnv.resolveWorktree() },
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        // Omitting both --worktree and --remote preserves the fast private-file-handoff path.
        guard let worktree else {
            let snapshot = try Self.read(worktree: resolveCurrentWorktree(), handoff: handoff)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if json {
                writeLine(String(decoding: try encoder.encode(snapshot), as: UTF8.self))
            } else if let brief = snapshot.brief {
                writeLine(brief.title)
                if let context = brief.context { writeLine(context) }
                writeLine(brief.completed)
                if !brief.next.isEmpty { writeLine("Next: \(brief.next)") }
                for decision in brief.decisions { writeLine("Decision: \(decision)") }
            } else {
                writeLine("No context yet. The first update needs purpose and now.")
            }
            return
        }

        try CapabilityProbe.require([.worktreeList], send: send)
        let resolvedTarget = (worktree == "." && remote == nil) ? try resolveCurrentWorktree() : worktree
        let response = try CLIEnv.sendRequest(
            .showWorktreeContext(target: resolvedTarget, remote: remote),
            using: send,
            writeError: CLIEnv.printError
        )
        let result = try CLIEnv.expect(response, for: "context show") {
            if case .worktreeContext(let result) = $0 { result } else { nil }
        }
        if json {
            let encoder = JSONEncoder.iso8601()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            writeLine(String(decoding: try encoder.encode(result), as: UTF8.self))
        } else {
            for line in Self.formatHuman(result) {
                writeLine(line)
            }
        }
    }

    static func formatHuman(_ result: WorktreeContextShowResult) -> [String] {
        var lines: [String] = []
        lines.append("\(result.worktreeName) (\(result.branch)) — \(result.projectName) [\(result.hostLabel)]")
        if let brief = result.brief {
            lines.append(brief.title)
            if let context = brief.context { lines.append(context) }
            lines.append(brief.completed)
            if !brief.next.isEmpty { lines.append("Next: \(brief.next)") }
            for decision in brief.decisions { lines.append("Decision: \(decision)") }
            if let changes = brief.purposeChanges, changes.count > 1 {
                lines.append("Purpose evolution: " + changes.map(\.title).joined(separator: " -> "))
            }
            if !brief.history.isEmpty {
                lines.append("Milestones:")
                for checkpoint in brief.history.suffix(5) {
                    let detail = checkpoint.completed.isEmpty ? "" : " — \(checkpoint.completed)"
                    lines.append("  - \(checkpoint.title)\(detail)")
                }
            }
        } else {
            lines.append("No context yet.")
        }
        if !result.revisions.isEmpty {
            lines.append("Revisions:")
            for rev in result.revisions {
                let previous = rev.was.map { " (was: \($0))" } ?? ""
                lines.append("  - [\(rev.kind.rawValue)] \(rev.subject): \(rev.now)\(previous)")
            }
        }
        if let ask = result.attention.pendingAsk {
            lines.append("Pending ask [occurrence=\(ask.occurrenceID)]: \(ask.question)")
            if let options = ask.options, !options.isEmpty {
                lines.append("  Options: " + options.map(\.label).joined(separator: " | "))
            }
        }
        for notice in result.attention.unreadNotices {
            lines.append("Notice [occurrence=\(notice.occurrenceID)]: \(notice.message)")
        }
        if let notify = result.attention.userNotify {
            lines.append("Notify [occurrence=\(notify.occurrenceID)]: \(notify.text)")
        }
        return lines
    }

    static func read(worktree: String, handoff: AttentionFileHandoff) throws -> WorktreeContextSnapshot {
        do { return try handoff.context(worktree: worktree) } catch {
            throw ValidationError("the owning host has not published context-update support; relaunch the updated Graftty app and start a turn, then retry")
        }
    }
}
