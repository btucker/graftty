import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct RemotePlacement: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "placement", abstract: "Admit a workload and create a worktree on a paired Linux host",
        discussion: "Requires an already registered repository. Creation returns a preparing operation while the host continues setup; query status with the same UUID. Use --dev-container on create to prepare an image or Dockerfile environment and open its shell. Use --skill-revision to install already-synced skills and --agent to start its native executable in an isolated container home. Managed profiles persist on the host across container removal; session replication and plugin/settings parity remain pending. Agent login and AWS instance launch are not automatic. Reuse the same operation UUID when retrying, including after a lost reply. No credentials are copied.",
        subcommands: [RemotePlacementCreate.self, RemotePlacementStatus.self])
}

struct RemotePlacementResources: ParsableArguments {
    @Option(help: "Required architecture: arm64 or x86_64") var architecture: String
    @Option(help: "Required CPU capacity in vCPUs") var cpus: Double = 1
    @Option(help: "Required memory in MiB") var memoryMib: Int64 = 1024
    @Option(help: "Required disk space in MiB") var diskMib: Int64 = 1024
    func demand() throws -> HostPlacementDemand {
        .init(architecture: architecture, cpus: cpus, memoryBytes: try Self.bytes(memoryMib), diskBytes: try Self.bytes(diskMib))
    }
    static func bytes(_ mib: Int64) throws -> Int64 {
        let (bytes, overflow) = mib.multipliedReportingOverflow(by: 1024 * 1024)
        guard !overflow, mib >= 0 else { throw ValidationError("Memory and disk amounts must be non-negative MiB values within range.") }
        return bytes
    }
}

struct RemotePlacementTarget: ParsableArguments {
    @Option(help: "Exact paired host name or device ID from remote hosts") var host: String
    @Option(name: .customLong("operation-id"), help: "Stable UUID for this placement; reuse it on retries") var operationID: String
    @Flag(help: "Print the retained operation as JSON") var json = false
    func validate() throws {
        guard !host.isEmpty, UUID(uuidString: operationID) != nil else { throw ValidationError("Provide a paired host and a valid operation UUID.") }
    }
    func uuid() throws -> UUID {
        guard let value = UUID(uuidString: operationID) else { throw ValidationError("Provide a valid operation UUID.") }
        return value
    }
    static func resolve(_ target: String, hosts: [RemoteMacConnectionSummary]) throws -> RemoteMacConnectionSummary.ID {
        let ids = hosts.filter { $0.deviceID.value == target }
        let matches = ids.isEmpty ? hosts.filter { $0.label == target } : ids
        guard matches.count == 1, let host = matches.first else {
            throw ValidationError("Host is unknown or ambiguous. Use a unique paired device ID from remote hosts.")
        }
        guard host.state == .connected else { throw ValidationError("Host is not connected. Reconnect it with graftty remote reconnect.") }
        return host.id
    }
    func run(_ request: HostPlacementRequest) throws {
        let identity = try Self.resolve(host, hosts: RemoteHosts.fetch())
        let response: ResponseMessage
        do { response = try CLIEnv.sendRequest(.remotePlacement(host: identity, request: request)) }
        catch {
            CLIEnv.printError("The placement outcome may be unknown. Query remote placement status with the same host and operation UUID before retrying.")
            throw error
        }
        guard case .placement(let record) = response else {
            try CLIEnv.expectOk(response, for: "remote placement")
            throw ValidationError("The running Graftty version did not return a placement result.")
        }
        guard record.operationID == (try uuid()) else { throw ValidationError("Host returned a different placement operation.") }
        switch request {
        case .create(_, let intent), .createInDevContainer(_, let intent), .createWithAgentSkills(_, let intent), .createWithMCP(_, let intent):
            guard record.intent == intent, intent.devContainer == nil || record.state != .created || record.environment != nil,
                  intent.devContainer?.skills == nil || record.state != .created || record.environment?.agentSkillHome != nil,
                  intent.devContainer?.mcpGrants == nil || record.state != .created || record.environment?.mcpConfigured == true else {
                throw ValidationError("Host returned a different placement configuration. Inspect the retained operation before retrying.")
            }
        case .status: break
        }
        if json {
            let encoder = JSONEncoder.iso8601(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(record), as: UTF8.self))
        } else {
            print("\(record.operationID.uuidString): \(record.state.rawValue)")
            if let path = record.worktreeID { print(String(reflecting: path)) }
            if let environment = record.environment { print("Container: \(environment.containerID); agent authentication not checked") }
            if record.environment?.mcpConfigured == true { print("Parent MCP configuration installed; live access requires a current grant and parent connection") }
            if let message = record.message { print(String(reflecting: message)) }
        }
        if record.state == .outcomeUnknown { throw ExitCode(1) }
    }
}

struct RemotePlacementCreate: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "create", abstract: "Reserve host resources and create a new branch and worktree")
    @OptionGroup var target: RemotePlacementTarget
    @OptionGroup var resources: RemotePlacementResources
    @Option(help: "Exact registered repository path on the remote host") var repository: String
    @Option(help: "New worktree name") var name: String
    @Option(help: "New branch name; defaults to the worktree name") var branch: String?
    @Flag(help: "Prepare a Dev Container and open its shell; requires compatible Git on the host and in the container") var devContainer = false
    @Option(help: "Selected Dev Container JSON path relative to the new worktree; requires --dev-container") var devContainerConfig: String?
    @Option(help: "Staged runtime:revision, e.g. codex:<sha256>; repeat for claude. Requires --dev-container") var skillRevision: [String] = []
    @Option(help: "Start codex or claude in the container; requires its skill revision and an installed native executable") var agent: String?
    @Option(help: "JSON array of current MCPProxyScope grant addresses; requires --dev-container and --skill-revision") var mcpGrants: String?
    func grants() throws -> [MCPProxyScope]? {
        guard let mcpGrants else { return nil }
        guard devContainer, !skillRevision.isEmpty else { throw ValidationError("--mcp-grants requires --dev-container and --skill-revision") }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: mcpGrants))
        guard bytes.count <= 128 * 1024 else { throw ValidationError("MCP grant selection exceeds 128 KiB") }
        let scopes = try JSONDecoder().decode([MCPProxyScope].self, from: bytes)
        try MCPProfileMount.validate(scopes, worktree: (repository as NSString).appendingPathComponent(".worktrees/" + name))
        return scopes
    }
    func skills() throws -> [HostAgentSkillRevision]? {
        guard !skillRevision.isEmpty else { return nil }
        guard devContainer else { throw ValidationError("--skill-revision requires --dev-container") }
        let selections = try skillRevision.map { value in
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { throw ValidationError("Use runtime:revision for each --skill-revision") }
            return HostAgentSkillRevision(runtime: String(parts[0]), revision: String(parts[1]))
        }
        try RemoteSkillTransferReceiver.validate(selections)
        return selections.sorted { $0.runtime < $1.runtime }
    }
    func validate() throws {
        guard devContainer || devContainerConfig == nil else { throw ValidationError("--dev-container-config requires --dev-container") }
        let selected = try skills()
        _ = try grants()
        if let agent {
            guard TeamHookRuntime(rawValue: agent) != nil, selected?.contains(where: { $0.runtime == agent }) == true else {
                throw ValidationError("--agent requires a matching --skill-revision and --dev-container")
            }
        }
        guard repository.hasPrefix("/") else { throw ValidationError("Provide the registered absolute repository path on the remote host.") }
        if let error = WorktreeCreationInput.validationError(worktreeName: name, branchName: branch ?? name) { throw ValidationError(error) }
        try HostPlacementPlanner.validate(demand: resources.demand(), policy: .init())
    }
    func run() throws {
        let id = try target.uuid()
        let intent = HostPlacementIntent(repositoryID: repository, worktreeName: name, branchName: branch ?? name,
            demand: try resources.demand(), devContainer: devContainer ? .init(configuration: devContainerConfig, skills: try skills(), agentRuntime: agent, mcpGrants: try grants()) : nil)
        if intent.devContainer?.mcpGrants != nil { try target.run(.createWithMCP(operationID: id, intent: intent)) }
        else if intent.devContainer?.skills != nil { try target.run(.createWithAgentSkills(operationID: id, intent: intent)) }
        else { try target.run(devContainer ? .createInDevContainer(operationID: id, intent: intent) : .create(operationID: id, intent: intent)) }
    }
}

struct RemotePlacementStatus: ParsableCommand {
    static let configuration = CommandConfiguration(commandName: "status", abstract: "Query a retained placement operation on its host")
    @OptionGroup var target: RemotePlacementTarget
    func run() throws { try target.run(.status(operationID: target.uuid())) }
}
