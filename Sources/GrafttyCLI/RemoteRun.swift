import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct RemoteRun: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "run",
        abstract: "Offer independent work to Compute Expansion when this Mac is busy",
        discussion: """
        From a Graftty pane, use graftty remote run [--system macos|linux] -- <program> [args].
        A paired host works on a copy, then Graftty reports completion to the requesting managed agent.
        Keep edits, secrets, live services and interactive work local. No local command runs on refusal.
        Use --status <id> to read the retained output and exit status.
        """)
    @Option(help: "Required operating system") var system: String?
    @Option(help: "Required CPU architecture") var architecture: String?
    @Option(help: "Read a previously submitted job") var status: String?
    @Argument(parsing: .postTerminator, help: "Program and arguments") var program: [String] = []

    func validate() throws {
        if let status {
            guard UUID(uuidString: status) != nil, system == nil, architecture == nil, program.isEmpty else {
                throw ValidationError("Use --status <job UUID> alone.")
            }
            return
        }
        guard let name = program.first, !name.isEmpty, !name.hasPrefix("-"), !name.contains("=") else {
            throw ValidationError("Supply a program after --.")
        }
        if let system, !["macos", "linux"].contains(system) { throw ValidationError("Use macos or linux.") }
        if let architecture, !["arm64", "x86_64"].contains(architecture) { throw ValidationError("Use arm64 or x86_64.") }
    }

    func run() throws {
        let offer: ComputeOffer
        if let status, let id = UUID(uuidString: status) {
            offer = .status(id)
        } else {
            let worktree = try CLIEnv.resolveWorktree()
            offer = .run(directory: FileManager.default.currentDirectoryPath, arguments: program,
                         system: system, architecture: architecture,
                         agentID: TeamMessageInput.currentAgentID(worktreePath: worktree))
        }
        let response: ResponseMessage
        do { response = try CLIEnv.sendRequest(.compute(offer)) }
        catch {
            if status == nil { CLIEnv.printError("Compute outcome unknown. Do not retry automatically.") }
            throw error
        }
        let reply: ComputeReply = try CLIEnv.expect(response, for: "remote run") {
            if case .compute(let reply) = $0 { return reply }
            return nil
        }
        switch reply {
        case .reserved(let id): print("Submitted. Read output with graftty remote run --status \(id).")
        case .running: print("Awaiting completion.")
        case .finished(let result):
            FileHandle.standardOutput.write(result.stdout)
            FileHandle.standardError.write(result.stderr)
            if result.exitCode != 0 { throw ExitCode(result.exitCode) }
        case .unavailable(let reason): throw CLIEnv.fail(reason)
        case .available: throw CLIEnv.fail("Unexpected compute response.")
        }
    }
}
