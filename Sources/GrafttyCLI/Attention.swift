import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Attention: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Report, inspect, answer, or dismiss Attention items across worktrees",
        subcommands: [AttentionReport.self, AttentionDirectory.self, AttentionList.self, AttentionAnswer.self, AttentionDismiss.self]
    )
}

struct AttentionDirectory: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "directory",
        abstract: "Print the effective Attention handoff directory"
    )

    func run() { print(AttentionFileHandoff.defaultRootDirectory.path) }
}

struct AttentionReport: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "report",
        abstract: "Publish an agent recap before finishing its turn"
    )

    @Flag(name: .long, help: "Read recap JSON with title, completed, next, emoji, and optional context, need, catchUp (what the user needs to answer need), options (2 to 4 choices answering need, each with label, optional cost, and optional suggested), emojiAlternatives, icon (an SVG worktree drawing), iconDescription (a few words naming the drawing), purposeChanged, historyEntry (headline and optional detail), legacy checkpoint, and decisions")
    var stdin = false

    func run() throws {
        guard stdin else { throw ValidationError("pass --stdin with a recap JSON object") }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        let recap = try Self.decodeRecap(data)
        let worktree = try CLIEnv.resolveWorktree()
        let handoff = AttentionFileHandoff()
        guard let agentID = AttentionReportIdentity.currentAgentID(worktreePath: worktree)
            ?? AttentionReportIdentity.unmanagedAgent(environment: ProcessInfo.processInfo.environment)?.agentID else {
            throw ValidationError("an active agent session is required")
        }
        try handoff.publish(recap, worktree: worktree, agentID: agentID)
    }

    static func decodeRecap(_ data: Data) throws -> AttentionRecap {
        var recap: AttentionRecap
        do {
            recap = try JSONDecoder().decode(AttentionRecap.self, from: data)
        } catch {
            throw ValidationError("expected recap JSON with title, completed, next, emoji, and optional context, need, catchUp, options, emojiAlternatives, icon, iconDescription, purposeChanged, historyEntry (headline and optional detail), legacy checkpoint, and decisions")
        }
        // Checked first so an oversized drawing reports its own reason, not the brief-text error.
        if let icon = recap.icon {
            do { recap.icon = try WorktreeDrawingSVG.validate(icon) } catch {
                throw ValidationError("the worktree drawing in \"icon\" was rejected: \(error)")
            }
        }
        guard recap.hasValidOptions else {
            throw ValidationError("\"options\" needs a \"need\" and 2 to 4 choices, each with a distinct label of at most 40 characters that does not start with ! or /, an optional cost of at most 80, and at most one suggested")
        }
        guard recap.isValid else {
            throw ValidationError("recap fields must be brief text, and emoji choices must be single glyphs")
        }
        guard recap.emoji != nil else {
            throw ValidationError("include a task-specific \"emoji\" in the recap JSON and retry; optionally add up to three distinct \"emojiAlternatives\". Older cached skills may omit this requirement.")
        }
        return recap
    }
}

struct AttentionList: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List pending Attention asks and unread notices across worktrees"
    )

    @Option(name: .long, help: "Filter to one worktree by name, path, or graftty-mac:// address")
    var worktree: String?

    @Option(name: .long, help: "Filter to one project by name or path")
    var project: String?

    @Option(name: .long, help: "Filter to one paired remote host by name or device ID")
    var remote: String?

    @Flag(name: .long, help: "Query only local worktrees without paired remote hosts")
    var localOnly: Bool = false

    @Flag(name: .long, help: "Print Attention items as JSON")
    var json: Bool = false

    func validate() throws {
        if localOnly, (remote != nil
            || worktree?.hasPrefix(WorktreeReference.remotePrefix) == true
            || project?.hasPrefix(WorktreeReference.remotePrefix) == true) {
            throw ValidationError("--local-only cannot be combined with a remote target")
        }
        for (flag, value) in [("--worktree", worktree), ("--project", project), ("--remote", remote)] {
            if let value, value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError("\(flag) must not be empty")
            }
        }
    }

    func run() throws {
        try execute()
    }

    func execute(
        workingDirectory: String = FileManager.default.currentDirectoryPath,
        resolveCurrentWorktree: () -> String? = { try? WorktreeResolver.resolve() },
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        try CapabilityProbe.require([.attentionControl], send: send)
        let currentWorktree = resolveCurrentWorktree()
        if worktree == "." && remote == nil && currentWorktree == nil {
            CLIEnv.printError("Not inside a tracked worktree")
            throw ExitCode(1)
        }
        let resolvedWorktree = (worktree == "." && remote == nil) ? currentWorktree : worktree
        let resolvedProject: String?
        if let project {
            if remote == nil, (project.contains("/") || project == "." || project == "..") {
                let candidate = project.hasPrefix("/") ? project : workingDirectory + "/" + project
                resolvedProject = CanonicalPath.canonicalizeExisting(candidate) ?? project
            } else {
                resolvedProject = project
            }
        } else if resolvedWorktree == nil && remote == nil {
            resolvedProject = currentWorktree
        } else {
            resolvedProject = nil
        }
        let response = try CLIEnv.sendRequest(
            .listAttention(worktree: resolvedWorktree, project: resolvedProject, remote: remote, localOnly: localOnly),
            using: send,
            writeError: CLIEnv.printError
        )
        let items = try CLIEnv.expect(response, for: "attention list") {
            if case .attentionList(let items) = $0 { items } else { nil }
        }
        if json {
            let encoder = JSONEncoder.iso8601()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            writeLine(String(decoding: try encoder.encode(items), as: UTF8.self))
        } else if items.isEmpty {
            writeLine("No pending Attention items.")
        } else {
            for item in items {
                let kindLabel: String
                switch item.kind {
                case .ask: kindLabel = "ASK"
                case .notice: kindLabel = "NOTICE"
                case .userNotify: kindLabel = "NOTIFY"
                }
                let hostTag = item.isLocal ? "local" : item.hostLabel
                let paneTag = item.paneID.map { "  pane=\($0)" } ?? ""
                writeLine("[\(kindLabel)] \(item.worktreeName) (\(hostTag))  occurrence=\(item.occurrenceID)\(paneTag)  \(item.text)")
                if let options = item.options, !options.isEmpty {
                    writeLine("  options: " + options.map(\.label).joined(separator: " | "))
                }
            }
        }
    }
}

struct AttentionAnswer: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "answer",
        abstract: "Answer a stopped agent's pending Attention ask with agent provenance"
    )

    @Argument(help: "Target worktree name, path, or graftty-mac:// address")
    var target: String

    @Option(name: .long, help: "Paired remote host name or device ID")
    var remote: String?

    @Option(name: .long, help: "Exact occurrence ID from `graftty attention list` or `graftty worktree list`")
    var occurrence: String

    @Option(name: .long, help: "Exact option label validated against the ask's live options")
    var option: String?

    @Option(name: .long, help: "Free-form answer text")
    var text: String?

    @Flag(name: .long, help: "Read the answer text from standard input")
    var stdin: Bool = false

    @Option(name: .long, help: "Specific pane session name (defaults to the asking agent's pane)")
    var pane: String?

    func validate() throws {
        if target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("target worktree must not be empty")
        }
        if occurrence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--occurrence must not be empty")
        }
        if let remote, remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--remote must not be empty")
        }
        if let pane, pane.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--pane must not be empty")
        }
        let sources = [option != nil, text != nil, stdin].filter { $0 }.count
        guard sources == 1 else {
            throw ValidationError("specify exactly one of --option, --text, or --stdin")
        }
        if let option, option.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--option must not be empty")
        }
        if let text, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--text must not be empty")
        }
    }

    func run() throws {
        try execute()
    }

    static func readAnswerFromStdin(fileHandle: FileHandle = .standardInput) throws -> String {
        let maximumBytes = 64 * 1024
        var data = Data()
        while data.count <= maximumBytes {
            let remaining = maximumBytes + 1 - data.count
            guard let chunk = try fileHandle.read(upToCount: min(16 * 1024, remaining)),
                  !chunk.isEmpty else { break }
            data.append(chunk)
        }
        if data.count > maximumBytes {
            throw ValidationError("answer read from --stdin exceeds 64 KiB")
        }
        guard let text = String(data: data, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ValidationError("--stdin requires a non-empty UTF-8 answer")
        }
        return text
    }

    func execute(
        readStdin: () throws -> String = { try Self.readAnswerFromStdin() },
        resolveCurrentWorktree: () -> String? = { try? WorktreeResolver.resolve() },
        resolveCallerAgentID: ((String?) -> String?)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        let body: String
        if let option {
            body = option
        } else if let text {
            body = text
        } else {
            body = try readStdin()
        }
        try CapabilityProbe.require([.attentionControl], send: send)
        let callerWorktree = resolveCurrentWorktree()
        if target == "." && remote == nil && callerWorktree == nil {
            CLIEnv.printError("Not inside a tracked worktree")
            throw ExitCode(1)
        }
        let callerAgentID: String?
        if let resolveCallerAgentID {
            callerAgentID = resolveCallerAgentID(callerWorktree)
        } else {
            let explicitEnvAgent = environment["GRAFTTY_AGENT_ID"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            callerAgentID = callerWorktree.flatMap { AttentionReportIdentity.currentAgentID(worktreePath: $0) }
                ?? AttentionReportIdentity.unmanagedAgent(environment: environment)?.agentID
                ?? (explicitEnvAgent?.isEmpty == false ? explicitEnvAgent : nil)
        }
        let resolvedTarget = (target == "." && remote == nil) ? (callerWorktree ?? target) : target
        let response = try CLIEnv.sendRequest(
            .answerAttention(
                target: resolvedTarget,
                remote: remote,
                paneID: pane,
                occurrence: occurrence,
                text: body,
                option: option,
                callerWorktree: callerWorktree,
                callerAgentID: callerAgentID
            ),
            using: send,
            writeError: CLIEnv.printError
        )
        try CLIEnv.expectOk(response, for: "attention answer")
        writeLine("answered worktree=\(WorktreeAgentLaunchCommand.shellLiteral(resolvedTarget))  occurrence=\(occurrence)")
    }
}

struct AttentionDismiss: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dismiss",
        abstract: "Dismiss a specific Attention item or all unread notices on a worktree"
    )

    @Argument(help: "Target worktree name, path, or graftty-mac:// address")
    var target: String

    @Option(name: .long, help: "Paired remote host name or device ID")
    var remote: String?

    @Option(name: .long, help: "Specific occurrence ID to dismiss")
    var occurrence: String?

    @Flag(name: .long, help: "Dismiss all unread notices on the target worktree")
    var allNotices: Bool = false

    @Option(name: .long, help: "Specific pane session name (for pane-scoped attention)")
    var pane: String?

    func validate() throws {
        if target.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("target worktree must not be empty")
        }
        if let remote, remote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--remote must not be empty")
        }
        if let occurrence, occurrence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--occurrence must not be empty")
        }
        if let pane, pane.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw ValidationError("--pane must not be empty")
        }
        guard (occurrence != nil) != allNotices else {
            throw ValidationError("specify exactly one of --occurrence or --all-notices")
        }
        if allNotices && pane != nil {
            throw ValidationError("--pane cannot be combined with --all-notices")
        }
    }

    func run() throws {
        try execute()
    }

    func execute(
        resolveCurrentWorktree: () -> String? = { try? WorktreeResolver.resolve() },
        send: (NotificationMessage) throws -> ResponseMessage = { try SocketClient.sendExpectingResponse($0) },
        writeLine: (String) -> Void = { print($0) }
    ) throws {
        try CapabilityProbe.require([.attentionControl], send: send)
        let currentWorktree = resolveCurrentWorktree()
        if target == "." && remote == nil && currentWorktree == nil {
            CLIEnv.printError("Not inside a tracked worktree")
            throw ExitCode(1)
        }
        let resolvedTarget = (target == "." && remote == nil) ? (currentWorktree ?? target) : target
        let response = try CLIEnv.sendRequest(
            .dismissAttention(
                target: resolvedTarget,
                remote: remote,
                paneID: pane,
                occurrence: occurrence,
                allNotices: allNotices
            ),
            using: send,
            writeError: CLIEnv.printError
        )
        try CLIEnv.expectOk(response, for: "attention dismiss")
        writeLine("dismissed worktree=\(WorktreeAgentLaunchCommand.shellLiteral(resolvedTarget))")
    }
}
