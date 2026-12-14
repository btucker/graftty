import Foundation
import GrafttyProtocol

public struct LinuxHostDestination: Codable, Sendable, Hashable {
    public let value: String
    public init(_ value: String) throws {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("-"), !value.contains("://"),
              !value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }),
              !value.contains("/"), !value.contains("\\") else {
            throw LinuxHostSetupError.invalidPlan("Enter an SSH config alias, hostname, or user@hostname, without SSH options.")
        }
        self.value = value
    }

    public init(from decoder: Decoder) throws {
        try self.init(decoder.singleValueContainer().decode(String.self))
    }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

public struct LinuxHostResolvedSSH: Codable, Sendable, Equatable {
    public let hostname: String
    public let user: String
    public let port: Int

    public static func parse(_ configuration: String) throws -> Self {
        var values: [String: String] = [:]
        for line in configuration.split(separator: "\n") {
            let pair = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            if pair.count == 2 { values[String(pair[0])] = String(pair[1]) }
        }
        guard let hostname = values["hostname"], !hostname.isEmpty,
              let user = values["user"], !user.isEmpty,
              let port = values["port"].flatMap(Int.init), (1...65535).contains(port) else {
            throw LinuxHostSetupError.invalidPlan("System SSH could not resolve this destination's hostname, user, and port.")
        }
        return Self(hostname: hostname, user: user, port: port)
    }
}

public struct LinuxHostPlatform: Sendable, Equatable {
    public let architecture: String
    public let homeDirectory: String
    public let dataDirectory: String

    public static func parse(_ output: String) throws -> Self {
        let lines = output.split(separator: "\n").map(String.init)
        guard lines.count == 5,
              ["x86_64", "aarch64"].contains(lines[2]),
              lines[3...4].allSatisfy({ path in
                  path.hasPrefix("/") && !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
              }) else {
            let reported = lines.prefix(3).joined(separator: " ")
            throw LinuxHostSetupError.invalidPlan("Linux auto-setup requires x86_64 or ARM64 and absolute home and data directories. The destination reported \(reported.isEmpty ? "an unknown platform" : reported). Check the host architecture, home directory, and XDG_DATA_HOME before retrying; no installation changes were made.")
        }
        return Self(architecture: lines[2], homeDirectory: lines[3], dataDirectory: lines[4])
    }
}

public struct LinuxHostProject: Sendable, Equatable, Hashable {
    public var localPath: String
    public var branch: String
    public var directoryName: String

    public init(localPath: String, branch: String, directoryName: String) {
        self.localPath = localPath
        self.branch = branch
        self.directoryName = directoryName
    }
}

public enum LinuxHostArchive: Sendable, Equatable {
    case release(version: String)
    /// The newest stable release that publishes an archive for the host's CPU.
    case latestRelease
    /// A trusted developer-built archive with the same layout as a release.
    case local(URL)

    /// A typed release version, or the latest published release when blank.
    public init(version: String) {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        self = trimmed.isEmpty ? .latestRelease : .release(version: trimmed)
    }
}

public struct LinuxHostSetupPlan: Sendable, Equatable {
    public let destination: LinuxHostDestination
    public let destinationRoot: String
    public let projects: [LinuxHostProject]
    public let archive: LinuxHostArchive
    public let client: LinuxHostTrustRequest
    public let agentTools: [LinuxHostComponent]
    public let requireAgentTools: Bool
    public let overwriteExistingSkills: Bool

    public init(destination: LinuxHostDestination, destinationRoot: String, projects: [LinuxHostProject], archive: LinuxHostArchive, client: LinuxHostTrustRequest, agentTools: [LinuxHostComponent] = [], requireAgentTools: Bool = false, overwriteExistingSkills: Bool = false) {
        self.destination = destination
        self.destinationRoot = destinationRoot
        self.projects = projects
        self.archive = archive
        self.client = client
        self.agentTools = agentTools.filter { $0 != .graftty }
        self.requireAgentTools = requireAgentTools
        self.overwriteExistingSkills = overwriteExistingSkills
    }
}

public struct LinuxHostSetupProgress: Sendable, Equatable {
    public let message: String
    public let completed: Int
    public let total: Int

    public init(message: String, completed: Int, total: Int) {
        self.message = message
        self.completed = completed
        self.total = total
    }
}

public struct LinuxHostSetupResult: Codable, Sendable, Equatable {
    public let identity: LinuxHostIdentity
    public let openSSH: LinuxHostResolvedSSH
    public let destination: LinuxHostDestination
    public let projectPaths: [String]
    public var toolOutcomes: [LinuxHostComponentOutcome] = []

    /// This result without the runner's Tailcat endpoint, a secret, for output.
    public var withoutTailcatEndpoint: LinuxHostSetupResult {
        LinuxHostSetupResult(identity: LinuxHostIdentity(deviceID: identity.deviceID, displayName: identity.displayName,
                                                         publicKey: identity.publicKey, port: identity.port,
                                                         supportsTailcat: identity.supportsTailcat),
                             openSSH: openSSH, destination: destination, projectPaths: projectPaths, toolOutcomes: toolOutcomes)
    }
}

public enum LinuxHostSetupError: Error, LocalizedError, Sendable, Equatable {
    case invalidPlan(String)
    case remoteFailure(String)

    public static func message(for error: any Error) -> String {
        guard let error = error as? CLIError else { return error.localizedDescription }
        switch error {
        case .notFound(let command): return "Install \(command), then retry setup."
        case .timedOut(let command, _): return "\(command) timed out. Check the network or repository size, then retry setup."
        case .launchFailed(let command, let message): return "Could not launch \(command). \(message)"
        case .nonZeroExit(let command, _, let stderr): return "\(command) failed. Check the selected branch and repository, then retry.\n\(stderr)"
        }
    }

    public var errorDescription: String? {
        switch self {
        case .invalidPlan(let message): return message
        case .remoteFailure(let stderr):
            if stderr.contains("GRAFTTY_LINGER_REQUIRED:") {
                return "The Linux user service must stay running after SSH disconnects. Graftty could not enable lingering automatically. Ask the host administrator to run the command below, then retry; the installation was not changed.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_ARCHIVE_PREDATES_RUNNER") {
                return "The Linux archive predates graftty-runner and cannot be installed by this version of Graftty. Choose a newer release. The existing installation was not changed.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_RELEASE_DOWNLOAD_FAILED") {
                return "Could not download the Linux release archive. This version may have no published Linux archive for the host's CPU, or the host cannot reach GitHub. Choose another release, such as the latest published release, and check the host's network access.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_INCOMPATIBLE:") {
                return "The Linux archive cannot run on this host. Check its CPU architecture and runtime library requirements. The existing installation was not changed.\n\(stderr)"
            }
            if stderr.contains("Host key verification failed") || stderr.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") {
                return "OpenSSH could not verify the host key. Run ssh to this destination in Terminal, verify its fingerprint, and resolve the known_hosts entry before retrying.\n\(stderr)"
            }
            if stderr.contains("Permission denied") || stderr.contains("Too many authentication failures") {
                return "OpenSSH authentication failed. Test ssh to this destination in Terminal and load your key into ssh-agent before retrying.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_MISSING:") {
                return "The Linux host is missing a dependency or an active systemd user session. Install the named tool or enable the user's systemd session, then retry.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_REPOSITORY_CONFLICT") {
                return "The destination repository is unrelated, dirty, or has changed since import. Choose another destination directory or resolve its changes before retrying.\n\(stderr)"
            }
            if stderr.contains("GRAFTTY_IMPORT_LOCKED") {
                return "Another import may be running. Wait for it to finish. After an interrupted import, inspect and remove the named .graftty-import-lock directory before retrying.\n\(stderr)"
            }
            return "Linux setup failed. Check the destination, network, and error below, then retry.\n\(stderr)"
        }
    }
}
