import Foundation
import GrafttyProtocol

/// Paths and listening endpoints of a headless host. zmx sockets live in the
/// state directory so logout and runtime-directory cleanup do not end panes.
public struct HostConfiguration: Codable, Sendable, Equatable {
    public var bindAddress: String
    public var httpPort: Int
    public var sshPort: Int
    public var stateDirectory: URL
    public var runtimeDirectory: URL
    public var zmxExecutable: URL
    public var shell: String
    public var computeProvider: String?

    public init(
        bindAddress: String = "127.0.0.1",
        httpPort: Int = 8800,
        sshPort: Int = 8801,
        stateDirectory: URL = Self.defaultStateDirectory(),
        runtimeDirectory: URL = Self.defaultRuntimeDirectory(),
        zmxExecutable: URL = Self.defaultZmxExecutable(),
        shell: String = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/bash",
        computeProvider: String? = nil
    ) {
        self.bindAddress = bindAddress
        self.httpPort = httpPort
        self.sshPort = sshPort
        self.stateDirectory = stateDirectory
        self.runtimeDirectory = runtimeDirectory
        self.zmxExecutable = zmxExecutable
        self.shell = shell
        self.computeProvider = computeProvider
    }

    public var socketPath: String { runtimeDirectory.appendingPathComponent("graftty.sock").path }
    public var zmxDirectory: URL { stateDirectory.appendingPathComponent("zmx", isDirectory: true) }
    public var identityDirectory: URL { stateDirectory.appendingPathComponent("Remote", isDirectory: true) }
    var claudeProfileDirectory: URL { stateDirectory.appendingPathComponent("claude-profiles", isDirectory: true) }
    public var hooksDirectory: URL { stateDirectory.appendingPathComponent("agent-hooks", isDirectory: true) }
    public var teamEventRoutingPreferencesURL: URL { stateDirectory.appendingPathComponent("team-event-routing-preferences.json") }

    public static func loadTeamEventRoutingPreferences(stateDirectory: URL) -> TeamEventRoutingPreferences {
        let url = stateDirectory.appendingPathComponent("team-event-routing-preferences.json")
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(TeamEventRoutingPreferences.self, from: data) else {
            return TeamEventRoutingPreferences()
        }
        return decoded
    }

    public static func defaultStateDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let override = environment["GRAFTTY_STATE_DIR"], override.hasPrefix("/") { return URL(fileURLWithPath: override, isDirectory: true) }
        let base = environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? $0 : nil }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share").path
        return URL(fileURLWithPath: base).appendingPathComponent("graftty", isDirectory: true)
    }

    public static func defaultRuntimeDirectory(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        let base = environment["XDG_RUNTIME_DIR"].flatMap { $0.hasPrefix("/") ? $0 : nil }
        return base.map { URL(fileURLWithPath: $0).appendingPathComponent("graftty", isDirectory: true) }
            ?? defaultStateDirectory(environment: environment)
    }

    public static func defaultZmxExecutable() -> URL {
        let sibling = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            .deletingLastPathComponent().appendingPathComponent("zmx")
        if FileManager.default.isExecutableFile(atPath: sibling.path) { return sibling }
        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/usr/bin:/bin").split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(directory)).appendingPathComponent("zmx")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return sibling
    }

    /// `prepareDirectories()` owns the state directory's creation and 0700 mode.
    private static func file(in stateDirectory: URL) -> JSONFileStore<HostConfiguration> {
        JSONFileStore(fileURL: stateDirectory.appendingPathComponent("host-config.json"), createsDirectory: false)
    }

    public func save() throws {
        try Self.file(in: stateDirectory).save(self)
    }

    public static func load(stateDirectory: URL) throws -> HostConfiguration? {
        try file(in: stateDirectory).load()
    }

    public static func loadForDiagnosis(stateDirectory: URL) throws -> HostConfiguration? {
        do {
            let directory = try LocalIPC.openOwnedDirectory(stateDirectory.path)
            defer { close(directory) }
            let data = try LocalIPC.readRegularFile(directoryFD: directory,
                name: file(in: stateDirectory).fileURL.lastPathComponent, limit: 1_048_576)
            return try JSONDecoder().decode(Self.self, from: data)
        } catch let error as POSIXError where error.code == .ENOENT {
            return nil
        }
    }

    public func prepareDirectories() throws {
        guard !bindAddress.isEmpty, (0...65535).contains(httpPort), (0...65535).contains(sshPort) else {
            throw HostRuntimeError.invalid("invalid bind address or port")
        }
        guard socketPath.utf8.count <= SocketServer.maxPathBytes,
              HostAdministrationServer.socketPath(configuration: self).utf8.count <= SocketServer.maxPathBytes else {
            throw HostRuntimeError.invalid("Unix socket path is too long; choose a shorter --runtime-directory")
        }
        for directory in [stateDirectory, runtimeDirectory, zmxDirectory, identityDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: NSNumber(value: 0o700)])
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: directory.path)
        }
    }
}

public enum HostRuntimeError: Error, CustomStringConvertible {
    case invalid(String)
    case notFound(String)
    case busy(String)
    public var description: String {
        switch self {
        case .invalid(let message), .notFound(let message), .busy(let message): return message
        }
    }
}
