import Foundation
import Testing
@testable import GrafttyKit

struct AgentLaunchObserverTests {
    @Test("@spec AGENT-6.247: When the execution shell cannot find a provider, the application shall report the missing executable and assignment exit before reading the task.")
    func missingProvider() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ManagedAgent(name: "Missing", provider: .codex, parent: nil)
        agent.paneSessionID = PaneSessionID()
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: "private task", exactCommand: nil,
            managedAgent: agent, promptDirectory: root)
        let prompt = try #require(launch.promptFile)
        try FileManager.default.removeItem(at: prompt)
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardError = errors
        try process.run()
        process.waitUntilExit()
        let diagnostic = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(diagnostic.contains("codex"))
        #expect(!diagnostic.contains(prompt.path))
        let event = try #require(AgentLifecycleHandoff(directory: root.appendingPathComponent("lifecycle")).pending().first?.1)
        #expect(event.exitCode == 127)
        #expect(event.assignmentID == agent.assignmentID)
    }

    @Test("@spec AGENT-6.166: When a user launches an Antigravity agent, the application shall start agy interactively with the exact initial task, and when reopening that conversation, it shall pass the saved conversation ID without resubmitting the task.", arguments: [false, true])
    func launchesAntigravityConversation(resuming: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        try "#!/bin/sh\nprintf '%s\\0' \"$@\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        let provider = try #require(TeamHookRuntime(rawValue: "antigravity"))
        let task = "- Review $(false) and 'quotes'\nThen report.\n"
        let conversation = UUID().uuidString
        var agent = ManagedAgent(name: "Antigravity", provider: provider, parent: nil,
            status: resuming ? .closed : .starting)
        agent.paneSessionID = PaneSessionID()
        if resuming {
            agent.providerSessionID = conversation
            try agent.restartConversation()
        }
        let launch = try WorktreeAgentLaunchCommand.prepare(
            agent: provider, prompt: task, exactCommand: nil, managedAgent: resuming ? agent : nil,
            promptDirectory: root.appendingPathComponent("prompts")
        )
        let process = Process()
        let stdout = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardOutput = stdout
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        #expect(process.terminationStatus == 0)
        let arguments = output.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #expect(arguments == (resuming ? ["--conversation=\(conversation)"] : ["--prompt-interactive=\(task)"]))
        if resuming {
            #expect(launch.promptFile == nil)
        } else {
            let stagedPrompt = try #require(launch.promptFile)
            #expect(!FileManager.default.fileExists(atPath: stagedPrompt.path))
        }
    }

    @Test("@spec AGENT-6.549: When Graftty launches an Antigravity agent, if the installed agy can run without its shared server, then the application shall start it without that server, and otherwise start it as before. While the shared server may run, a resumed conversation starts as before.",
          arguments: [(true, false, "inactive"), (true, true, "inactive"), (false, false, ""), (false, true, ""), (true, false, "active"), (true, true, "active"), (true, true, "")])
    func antigravityKeepsItsSessionToItself(hasFlag: Bool, resuming: Bool, server: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        // Like agy, it prints its usage as an error, and refuses a flag that it does not know.
        try """
        #!/bin/sh
        case " $* " in
          *" --help "*) echo 'Usage of agy:\(hasFlag ? "\n  --no-server   Run with an embedded language server" : "")' >&2; exit 0 ;;
          *" server status "*) echo 'Status: \(server)'; exit 0 ;;
          *" --no-server "*) \(hasFlag ? ":" : "echo 'flags provided but not defined: -no-server' >&2; exit 2") ;;
        esac
        printf '%s\\0' "$@"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)

        var agent = ManagedAgent(name: "Antigravity", provider: .antigravity, parent: nil, status: resuming ? .closed : .starting)
        agent.paneSessionID = PaneSessionID()
        if resuming {
            agent.providerSessionID = "conversation"
            try agent.restartConversation()
        }
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .antigravity, prompt: "Go", exactCommand: nil, managedAgent: resuming ? agent : nil,
                                                            newWorktreePath: resuming ? nil : root.path, promptDirectory: root.appendingPathComponent("prompts"))
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardOutput = output
        try process.run()
        let arguments = output.fileHandleForReading.readDataToEndOfFile().split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        #expect(arguments.contains("--no-server") == (hasFlag && (!resuming || server == "inactive")))
        #expect(arguments.last == (resuming ? "--conversation=conversation" : "--prompt-interactive=Go"))
        #expect(arguments.contains { $0.hasPrefix("--settings=") } == !resuming)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("prompts").path).filter { $0.hasSuffix(".agy") }.isEmpty)
    }

    @Test(arguments: [("exec /bin/sleep 20", false), ("/bin/sleep 20", false), ("echo ' --no-server'; exit 1", false), ("echo ' --no-server'; /bin/sleep 20 & exit 0", true)])
    func antigravityStartsSoonWhateverItsHelpDoes(help: String, hasFlag: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-agy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("agy")
        try "#!/bin/sh\n[ \"$1\" != --help ] || { \(help); }\nprintf '%s\\0' \"$@\"\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .antigravity, prompt: "Go", exactCommand: nil, promptDirectory: root.appendingPathComponent("prompts"))
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardOutput = output
        let start = ContinuousClock.now
        try process.run()
        let arguments = output.fileHandleForReading.readDataToEndOfFile().split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        process.waitUntilExit()
        #expect(arguments == (hasFlag ? ["--no-server"] : []) + ["--prompt-interactive=Go"])
        #expect(ContinuousClock.now - start < .seconds(15))
    }

    @Test("@spec AGENT-6.136: When a saved Claude or Codex conversation restarts, the launcher shall pass its exact conversation ID as one argument, publish the new assignment environment, omit synthetic user prompts and bounded finish instructions, and report exits for that new launch.", arguments: [TeamHookRuntime.claude, .codex])
    func resumedProviderReceivesExactConversation(provider: TeamHookRuntime) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent(provider.rawValue)
        try "#!/bin/sh\nprintf '%s\\n' \"$GRAFTTY_ASSIGNMENT_ID\" \"$@\" > \"$RESUME_ARGS\"\nexit 9\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var agent = ManagedAgent(name: "Resume", provider: provider, parent: nil, launchOrigin: .cliAgentAdd, isPrimary: false)
        agent.paneSessionID = PaneSessionID()
        agent.providerSessionID = "exact conversation's ID"
        let completion = try agent.finish(assignment: agent.assignmentID, result: "First result")
        try agent.beginClose(completion: completion.id)
        agent.didClose()
        try agent.restartConversation()
        let prompts = root.appendingPathComponent("prompts")
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: provider, prompt: "Continue", exactCommand: nil,
            managedAgent: agent, promptDirectory: prompts)
        let args = root.appendingPathComponent("args")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path, "RESUME_ARGS": args.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(launch.promptFile == nil)
        #expect(!agent.sessionInstructions.contains("graftty agent finish"))
        let received = try String(contentsOf: args, encoding: .utf8).components(separatedBy: "\n")
        #expect(Array(received.dropLast()) == [agent.assignmentID.uuidString, provider == .claude ? "--resume" : "resume", "exact conversation's ID"])
        let event = try #require(AgentLifecycleHandoff(directory: prompts.appendingPathComponent("lifecycle")).pending().first?.1)
        #expect(event.assignmentID == agent.launchAssignmentID)
        #expect(event.exitCode == 9)
    }

    @Test("@spec AGENT-6.118: When a UI-launched provider exits with graftty absent from its shell PATH, the application shall durably observe its exit without requiring a CLI helper lookup.")
    func observesExitWithoutHelperOnPath() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-no-helper-\(UUID().uuidString)")
        let providerBin = root.appendingPathComponent("provider-bin")
        try FileManager.default.createDirectory(at: providerBin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let provider = providerBin.appendingPathComponent("codex")
        try "#!/bin/sh\nexit 23\n".write(to: provider, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: provider.path)
        var agent = ManagedAgent(name: "No CLI on PATH", provider: .codex, parent: nil, status: .starting)
        agent.paneSessionID = PaneSessionID()
        let prompts = root.appendingPathComponent("prompts with 'quotes'")
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: "Task", exactCommand: nil,
            managedAgent: agent, promptDirectory: prompts)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        // No executable graftty exists anywhere in this environment, including the stale override.
        process.environment = ["PATH": providerBin.path, "GRAFTTY_AGENT_CLI": root.appendingPathComponent("missing-helper").path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let started = Date()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 23)
        let pending = try AgentLifecycleHandoff(directory: prompts.appendingPathComponent("lifecycle")).pending()
        let (file, event) = try #require(pending.first)
        #expect(event.agentID == agent.id && event.assignmentID == agent.assignmentID)
        #expect(event.sessionID == agent.paneSessionID && event.exitCode == 23)
        #expect(try #require(event.recordedAt) >= started.addingTimeInterval(-0.1))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(permissions?.intValue == 0o600)
    }
    @Test("@spec AGENT-6.98: When a managed provider is missing or exits, the launch observer shall report its actual exit code and exact reserved identities from the provider's launch environment.", arguments: [false, true])
    func observesActualLaunchEnvironment(providerExists: Bool) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-observer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        if providerExists {
            let provider = root.appendingPathComponent("codex")
            try "#!/bin/sh\nexit 7\n".write(to: provider, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: provider.path)
        }
        var agent = ManagedAgent(name: "Test", provider: .codex, parent: nil, status: .starting)
        agent.paneSessionID = PaneSessionID()
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: "Task", exactCommand: nil,
            managedAgent: agent, promptDirectory: root.appendingPathComponent("prompts"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", try #require(launch.command)]
        process.environment = ["PATH": root.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == (providerExists ? 7 : 127))
        let events = try AgentLifecycleHandoff(directory: root.appendingPathComponent("prompts/lifecycle")).pending()
        let event = try #require(events.first?.1)
        #expect(event.agentID == agent.id)
        #expect(event.assignmentID == agent.assignmentID)
        #expect(event.sessionID == agent.paneSessionID)
        #expect(event.exitCode == (providerExists ? 7 : 127))

    }

    @Test("@spec AGENT-6.99: When a managed task uses the advertised maximum prompt budget, the application shall preserve the whole task and carry lifecycle identity separately without rejecting the staged launch.")
    func maximumTaskKeepsItsBudget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-budget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        var agent = ManagedAgent(name: "Test", provider: .codex, parent: nil, status: .starting)
        agent.paneSessionID = PaneSessionID()
        let task = String(repeating: "x", count: WorktreeAgentLaunchCommand.maximumPromptBytes)
        let launch = try WorktreeAgentLaunchCommand.prepare(agent: .codex, prompt: task, exactCommand: nil,
            managedAgent: agent, promptDirectory: root)
        let staged = try String(contentsOf: #require(launch.promptFile), encoding: .utf8)
        #expect(staged == task)
        #expect(launch.command?.contains("GRAFTTY_MANAGED_AGENT_ID") == true)
    }
}
