import Foundation
import GrafttyProtocol

public struct PreparedWorktreeAgentLaunch {
    public let command: String?
    public let promptFile: URL?
    public let historyPrompt: WorktreeHistory.LaunchPrompt?

    public init(command: String?, promptFile: URL?, historyPrompt: WorktreeHistory.LaunchPrompt? = nil) {
        self.command = command
        self.promptFile = promptFile
        self.historyPrompt = historyPrompt
    }

    public func discardPromptFile(fileManager: FileManager = .default) {
        guard let promptFile else { return }
        try? fileManager.removeItem(at: promptFile)
    }
}

public enum WorktreeAgentLaunchCommand {
    static func validConversationID(_ id: String) -> Bool {
        !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !id.utf8.contains(0) && !id.hasPrefix("-")
    }

    /// Structured wire prompts and bare runtime fallbacks use host-owned
    /// staging. Preserve older clients' explicit launch commands when they do
    /// not supply a structured prompt.
    public static func shouldStagePrompt(agent: TeamHookRuntime?, command: String?, prompt: String?) -> Bool {
        guard let agent else { return false }
        return prompt != nil || command == nil || command == agent.rawValue || command == agent.executable
    }

    /// Leave ample room below macOS's process-wide argv + environment limit.
    /// The interactive runtimes take their initial prompt as one
    /// argv element, so larger tasks must be sent after the session starts.
    // 128 KiB also keeps worst-case JSON escaping below the control socket's
    // 1 MiB request cap (a one-byte control scalar expands to six JSON bytes).
    public static let maximumPromptBytes = 128 * 1_024

    public static var oversizedPromptError: String {
        "agent prompts cannot exceed \(maximumPromptBytes) UTF-8 bytes; start with a shorter task and send follow-up context after launch"
    }

    /// An agent launched with no user task still gets one initial turn so it
    /// reviews messages queued before it started and reports that it is
    /// ready, rather than sitting idle at an empty prompt.
    public static let bootstrapPrompt = WorktreePromptContent.bootstrapPrompt

    public static func initialPrompt(_ prompt: String?) -> String {
        prompt.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? bootstrapPrompt
    }

    public static func pruneUnreferencedImages(state: AppState, stateDirectory: URL = AppState.defaultDirectory) {
        // The user may still recover agent records from a corrupt state backup.
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: stateDirectory.path),
              files.contains("state.json"),
              !files.contains(where: { $0.hasPrefix("state.json.corrupt.") }) else { return }
        WorktreePromptImageSet.pruneUnreferenced(
            in: stateDirectory.appendingPathComponent("agent-launch-prompts", isDirectory: true), state: state
        )
    }

    public static func modelError(_ model: String?) -> String? {
        WorktreeAgentConfiguration.modelError(model)
    }

    public static func validationError(prompt: String?) -> String? {
        guard let prompt else { return nil }
        if prompt.utf8.contains(0) {
            return "agent prompts cannot contain NUL bytes"
        }
        if prompt.utf8.count > maximumPromptBytes {
            return oversizedPromptError
        }
        return nil
    }

    /// Saved initial tasks for `runtime` that no agent has taken yet.
    public static func pendingInitialPrompts(
        runtime: TeamHookRuntime,
        repo: RepoEntry,
        worktreePath: String,
        inbox: TeamInbox
    ) throws -> [TeamInboxMessage] {
        try inbox.worktreePendingMessages(
            teamID: repo.path, recipientWorktree: worktreePath
        ).filter { $0.kind == "agent_initial_prompt" && $0.to.runtime == runtime.rawValue }
    }

    /// Keep the task independently of the short-lived shell loader file.
    /// Runtime addressing allows a manually launched replacement session to
    /// recover it without tying the task to an agent that has not started yet.
    /// Returns the saved row, or nil for a blank prompt.
    @discardableResult
    public static func saveInitialPrompt(
        _ prompt: String?,
        runtime: TeamHookRuntime,
        repo: RepoEntry,
        worktreePath: String,
        branchName: String,
        inbox: TeamInbox
    ) throws -> TeamInboxMessage? {
        guard let prompt,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let obsolete = try pendingInitialPrompts(
            runtime: runtime, repo: repo, worktreePath: worktreePath, inbox: inbox
        )
        let message = try inbox.appendMessage(
            teamID: repo.path,
            teamName: repo.displayName,
            repoPath: repo.path,
            from: .system(repoPath: repo.path),
            to: TeamInboxEndpoint(member: WorktreeNameSanitizer.sanitize(branchName),
                worktree: worktreePath, runtime: runtime.rawValue),
            priority: .normal,
            kind: "agent_initial_prompt",
            body: prompt,
            agentPrompt: """
            This is the saved initial prompt for this worktree's agent. If your launch prompt already contains this task, treat this as its recovery copy and carry out the task once. If you were launched later without it, use this as your task.

            \(prompt)
            """
        )
        // Commit the replacement before superseding recovery tasks left by a
        // failed creation. Preserve history and unrelated pending messages.
        try inbox.acknowledgeMessages(
            teamID: repo.path, worktree: worktreePath, messageIDs: obsolete.map(\.id)
        )
        return message
    }

    public static func prepare(
        agent: TeamHookRuntime?,
        prompt: String?,
        exactCommand: String?,
        managedAgent: ManagedAgent? = nil,
        newWorktreePath: String? = nil,
        promptDirectory: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-launch-prompts", isDirectory: true),
        fileManager: FileManager = .default
    ) throws -> PreparedWorktreeAgentLaunch {
        if let exactCommand {
            return PreparedWorktreeAgentLaunch(command: exactCommand, promptFile: nil)
        }
        guard let agent else {
            return PreparedWorktreeAgentLaunch(command: nil, promptFile: nil)
        }
        if let error = validationError(prompt: prompt) {
            throw NSError(
                domain: "WorktreeAgentLaunchCommand",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: error]
            )
        }

        try securePromptDirectory(promptDirectory, fileManager: fileManager)

        let promptFile: URL?
        let historyPrompt: WorktreeHistory.LaunchPrompt?
        let loader: String
        if let conversation = managedAgent?.resumingSessionID {
            guard validConversationID(conversation) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // Resume the saved conversation without adding a synthetic user turn.
            promptFile = nil
            historyPrompt = nil
            let argument = shellLiteral(conversation)
            loader = switch agent {
            case .claude: "claude --resume \(argument)"
            case .codex: "codex resume \(argument)"
            case .antigravity: "agy \"$@\" --conversation=\(argument)"
            }
        } else {
            if let error = modelError(managedAgent?.launchModel) {
                throw WorktreePromptImageSet.StagingError.invalid(error)
            }
            var modelArgument = managedAgent?.launchModel.map { " --model " + shellLiteral($0) } ?? ""
            if let effort = managedAgent?.launchEffort {
                let arguments = try AgentDelegationPreferences.effortArguments(provider: agent, effort: effort)
                modelArgument += arguments.map { " " + shellLiteral($0) }.joined()
            }
            let providerCommand: String
            if agent == .antigravity, let newWorktreePath {
                // Give Antigravity the same logical path for cwd lookup and session trust, even through a symlink.
                let settings = try JSONEncoder().encode(["trustedWorkspaces": [newWorktreePath]])
                let workingDirectory = shellArgumentForTerminalInput("PWD=" + newWorktreePath)
                let override = shellArgumentForTerminalInput("--settings=" + String(decoding: settings, as: UTF8.self))
                providerCommand = "/usr/bin/env \(workingDirectory) \(agent.executable) \"$@\" \(override)"
            } else {
                providerCommand = agent.executable + (agent == .antigravity ? " \"$@\"" : "")
            }
            let file = promptDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("prompt")
            let imageFiles = managedAgent?.promptImageSet?.files(in: promptDirectory) ?? []
            let documents = try managedAgent?.promptImageSet?.documents(in: promptDirectory) ?? []
            let attachments = imageFiles + documents
            guard managedAgent?.promptImageSet == nil || (!attachments.isEmpty && attachments.allSatisfy({
                fileManager.isReadableFile(atPath: $0.path)
            })) else {
                throw WorktreePromptImageSet.StagingError.invalid("The initial prompt attachments are no longer available.")
            }
            // Codex splits --image values on commas even if the shell quotes them.
            let usesImageArguments = agent == .codex && !imageFiles.contains { $0.path.contains(",") }
            let imageReferences = !usesImageArguments && !imageFiles.isEmpty
                ? "\n\nRead the following attached images before working on this task:\n"
                    + imageFiles.map { "- " + $0.path }.joined(separator: "\n")
                : ""
            let fileReferences = documents.isEmpty ? "" : "\n\nAttached files:\n"
                + documents.map { "- " + $0.path }.joined(separator: "\n")
            let task = initialPrompt(prompt) + imageReferences + fileReferences
            if let error = validationError(prompt: task) {
                throw WorktreePromptImageSet.StagingError.invalid(error)
            }
            let contextualTask = managedAgent?.launchPrompt(task) ?? task
            // Lifecycle identity also arrives through SessionStart. Preserve the task's full budget.
            let initialTask = contextualTask.utf8.count <= maximumPromptBytes ? contextualTask : task
            guard fileManager.createFile(atPath: file.path, contents: Data(initialTask.utf8),
                attributes: [.posixPermissions: NSNumber(value: Int16(0o600))]) else {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: file.path])
            }
            do {
                try fileManager.setAttributes([.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: file.path)
            } catch {
                try? fileManager.removeItem(at: file)
                throw error
            }
            promptFile = file
            historyPrompt = .init(initialTask, runtime: agent.rawValue)
            let imageArguments = usesImageArguments
                ? imageFiles.map { " --image " + shellLiteral($0.path) }.joined()
                : ""
            let promptArgument = agent == .antigravity ? "--prompt-interactive=" : "-- "
            let invocation = (managedAgent?.paneSessionID == nil ? "exec " : "")
                + "\(providerCommand)\(modelArgument)\(imageArguments) \(promptArgument)\"$_graftty_agent_prompt\""
            // The sentinel preserves trailing newlines stripped by command substitution.
            loader = "_graftty_agent_prompt_file=\(shellLiteral(file.path)); _graftty_agent_prompt=\"$(/bin/cat \"$_graftty_agent_prompt_file\"; _graftty_status=$?; /usr/bin/printf x; exit \"$_graftty_status\")\" && /bin/rm -f \"$_graftty_agent_prompt_file\" && _graftty_agent_prompt=\"${_graftty_agent_prompt%x}\" && \(invocation)"
        }
        // Keep a foreground observer even if the provider exits into a surviving interactive shell.
        let observer: String
        if let managedAgent, let session = managedAgent.paneSessionID {
            let report: String
            do {
                report = try AgentLifecycleHandoff(directory: promptDirectory.appendingPathComponent("lifecycle"))
                    .shellExitReport(agentID: managedAgent.id, assignmentID: managedAgent.assignmentID, sessionID: session)
            } catch {
                if let promptFile { try? fileManager.removeItem(at: promptFile) }
                throw error
            }
            observer = "trap \(shellLiteral("_graftty_exit=$?; \(report); exit \"$_graftty_exit\"")) EXIT; "
        } else { observer = "" }
        let identity = managedAgent.map {
            "export GRAFTTY_MANAGED_AGENT_ID=\(shellLiteral($0.id)) GRAFTTY_ASSIGNMENT_ID=\(shellLiteral($0.assignmentID.uuidString)); "
        } ?? ""
        // Resolve on the execution host after login PATH setup. Keep the
        // observer armed even when the provider cannot start.
        let cleanup = promptFile.map { "/bin/rm -f \(shellLiteral($0.path)); " } ?? ""
        let check = "command -v \(agent.executable) >/dev/null 2>&1 || { echo 'Cannot find \(agent.executable) on PATH.' >&2; \(cleanup)exit 127; }; "
        let server = agent == .antigravity ? antigravityOwnServer(
            resuming: managedAgent?.resumingSessionID != nil, answer: promptDirectory.appendingPathComponent(UUID().uuidString + ".agy")) : ""
        let command = "/bin/sh -c \(shellLiteral(identity + observer + check + server + loader))"
        return PreparedWorktreeAgentLaunch(command: command, promptFile: promptFile, historyPrompt: historyPrompt)
    }

    /// Chat can't see a session in the shared server of agy. A version without that server refuses the flag, and a
    /// conversation that may still run in that server must not run a second time.
    private static func antigravityOwnServer(resuming: Bool, answer: URL) -> String {
        let file = shellLiteral(answer.path)
        // A file, because a process that agy leaves behind would keep a pipe open.
        let ask = "_graftty_agy_says() { _graftty_words=$1; shift; ( agy \"$@\" </dev/null >\(file) 2>&1 & _graftty_asked=$!; "
            + "{ /bin/sleep 2; kill -9 $_graftty_asked; } >/dev/null 2>&1 & _graftty_limit=$!; "
            + "wait $_graftty_asked; _graftty_status=$?; kill $_graftty_limit; exit $_graftty_status ) 2>/dev/null "
            + "&& case \"$(/bin/cat \(file))\" in *\"$_graftty_words\"*) ;; *) false ;; esac; }; "
        let isFree = resuming ? " && _graftty_agy_says 'Status: inactive' server status" : ""
        return ask + "set --; if _graftty_agy_says --no-server --help\(isFree); then set -- --no-server; fi; /bin/rm -f \(file); "
    }

    public static func shellLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Rebuild control bytes inside the shell so terminal line editing can't consume them.
    /// The worktree path and JSON arguments both end in printable characters.
    private static func shellArgumentForTerminalInput(_ value: String) -> String {
        guard value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7f }) else {
            return shellLiteral(value)
        }
        let escaped = value.unicodeScalars.map { scalar in
            switch scalar.value {
            case 0..<0x20, 0x5c, 0x7f: String(format: "\\0%03o", scalar.value)
            default: String(scalar)
            }
        }.joined()
        return "\"$(/usr/bin/printf '%b' \(shellLiteral(escaped)))\""
    }

    /// Recovery for files orphaned by an app crash. Call this during app
    /// startup, when no in-memory worktree creation operation can still own an
    /// old prompt; pruning from a second CLI process could race a long Git hook.
    public static func pruneStalePromptFiles(
        in directory: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-launch-prompts", isDirectory: true),
        fileManager: FileManager = .default,
        now: Date = Date()
    ) {
        let cutoff = now.addingTimeInterval(-24 * 60 * 60)
        for file in recoveryPromptFiles(in: directory, fileManager: fileManager) {
            guard let values = try? file.resourceValues(
                forKeys: [.contentModificationDateKey]
            ),
                  let modified = values.contentModificationDate,
                  modified < cutoff else { continue }
            try? fileManager.removeItem(at: file)
        }
    }

    /// Snapshot files that predate the current app process. Startup recovery
    /// retains this exact list so its delayed pass cannot touch prompts created
    /// by live operations in the new process.
    public static func recoveryPromptFiles(
        in directory: URL = AppState.defaultDirectory
            .appendingPathComponent("agent-launch-prompts", isDirectory: true),
        fileManager: FileManager = .default
    ) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey]
        guard let files = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return files.filter { file in
            guard file.pathExtension == "prompt",
                  let values = try? file.resourceValues(forKeys: keys) else { return false }
            return values.isRegularFile == true
        }
    }

    public static func discardRecoveryPromptFiles(
        _ files: [URL],
        fileManager: FileManager = .default
    ) {
        for file in files {
            try? fileManager.removeItem(at: file)
        }
    }

    private static func securePromptDirectory(
        _ directory: URL,
        fileManager: FileManager
    ) throws {
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: Int16(0o700))]
        )
        let attributes = try fileManager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw CocoaError(
                .fileWriteUnknown,
                userInfo: [NSFilePathErrorKey: directory.path]
            )
        }
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o700))],
            ofItemAtPath: directory.path
        )
    }
}
