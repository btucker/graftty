import Foundation
import GrafttyProtocol

public struct HostToolAvailability: Codable, Equatable, Sendable {
    public let hasPath: Bool
    public let git: Bool
    public let zmx: Bool
    public let shell: Bool
    public let forgeCLIs: Set<String>
    public let providers: Set<TeamHookRuntime>

    public init(configuration: HostConfiguration) {
        let environment = ProcessInfo.processInfo.environment
        self.init(configuration: configuration, path: environment["PATH"], home: NSHomeDirectory(),
            gitPath: CLIRunner.enrichedEnvironment()["PATH"] ?? "", inheritedProfile: environment["GRAFTTY_CLAUDE_PROFILE"])
    }

    package init(configuration: HostConfiguration, path: String?, home: String, gitPath: String,
                 inheritedProfile: String? = nil) {
        let inherited = path ?? "/usr/local/bin:/usr/bin:/bin"
        #if os(Linux)
        let panePath = HostAgentEnvironment.path(inheritedPath: inherited, home: home)
        #else
        let panePath = inherited
        #endif
        hasPath = path?.split(separator: ":").contains { $0.hasPrefix("/") } == true
        let resolver = ExecutablePathResolver(path: Self.absoluteEntries(gitPath))
        forgeCLIs = Set(["gh", "glab"].filter { resolver.resolve(command: $0, directory: home) != nil })
        git = resolver.resolve(command: "git", directory: home) != nil
        zmx = configuration.zmxExecutable.isFileURL &&
            ExecutablePathResolver.isExecutableRegularFile(configuration.zmxExecutable.path)
        let searchPath = inheritedProfile.map { profile in
            panePath.components(separatedBy: ":").filter { $0 != profile + "/bin" }.joined(separator: ":")
        } ?? panePath
        let wrapper = AgentHookInstaller.loginSpawnPositionalShell(rawUserShell: configuration.shell,
            hooksEnabled: true, rootDirectory: configuration.hooksDirectory)
        let shells = ExecutablePathResolver(path: Self.absoluteEntries(searchPath))
        shell = [configuration.shell, wrapper].compactMap { $0 }.allSatisfy { command in
            if command.hasPrefix("/") { return ExecutablePathResolver.isExecutableRegularFile(command) }
            return !command.contains("/") && shells.resolve(command: command, directory: home) != nil
        }
        providers = InstalledAgents.scan(path: searchPath, home: home)
    }

    private static func absoluteEntries(_ path: String) -> String {
        path.split(separator: ":").filter { $0.hasPrefix("/") }.joined(separator: ":")
    }
}
