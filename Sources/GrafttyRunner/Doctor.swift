import ArgumentParser
import Foundation
import GrafttyKit
import GrafttyProtocol

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Check local runner and agent prerequisites without making changes.")
    @OptionGroup var paths: HostOptions
    @Flag(help: "Print the report as JSON.") var json = false

    struct Check: Encodable {
        enum Status: String, Encodable { case ok, blocked, optional, unknown }
        let id: String
        let status: Status
        let message: String

        init(_ id: String, _ status: Status, _ message: String) {
            self.id = id
            self.status = status
            self.message = message
        }
    }

    struct Report: Encodable {
        let ready: Bool
        let environment: String
        let checks: [Check]

        init(environment: String, checks: [Check]) {
            self.environment = environment
            self.checks = checks
            ready = environment == "service" && !checks.contains { $0.status == .blocked }
        }

        var text: String {
            let title = ready ? "Prerequisites met" : "Prerequisites incomplete"
            return (["\(title) (\(environment) environment)"] + checks.map {
                "[\($0.status.rawValue)] \($0.id): \($0.message)"
            }).joined(separator: "\n")
        }
    }

    func run() async throws {
        let report = await inspect()
        if json { try printJSON(report) } else { print(report.text) }
        if !report.ready { throw ExitCode.failure }
    }

    func inspect() async -> Report {
        var checks = [Self.directory("state", paths.stateURL)]
        let config: HostConfiguration
        do {
            let saved = try HostConfiguration.loadForDiagnosis(stateDirectory: paths.stateURL)
            config = paths.applyingOverrides(to: saved)
            checks.append(Check("configuration", .ok, saved == nil
                ? "No saved configuration. Using runner defaults and command options."
                : "Using saved settings and command options."))
        } catch {
            checks.append(Check("configuration", .blocked, "Check host-config.json permissions and JSON. Restore a valid backup."))
            config = paths.applyingOverrides(to: nil)
        }
        checks.append(Self.directory("state/zmx", config.zmxDirectory))
        let session = ZmxLauncher.sessionName(for: PaneSessionID())
        let sessionPath = config.zmxDirectory.appendingPathComponent(session).path
        if sessionPath.utf8.count >= MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
            checks.append(Check("zmx.socket", .blocked, "Session socket path too long. Use a shorter --state-directory."))
        }
        let runtime = Self.directory("runtime", config.runtimeDirectory)
        checks.append(runtime)
        let admin = HostAdministrationServer.socketPath(configuration: config)
        let fits = admin.utf8.count <= SocketServer.maxPathBytes
        let canConnect = runtime.status == .ok && fits
        var live: HostToolAvailability?
        var servicePID: pid_t?
        if canConnect, let reply = try? await HostAdministrationServer.requestWithPeer(.status, configuration: config),
           case .status(let status) = reply.response, status.running, let pid = reply.pid, pid > 0 {
            servicePID = pid
            if status.stateDirectory != config.stateDirectory.path || status.socketPath != config.socketPath {
                checks.append(Check("service", .blocked, "A different runner answered. Match serve's state and runtime options."))
            } else {
                checks.append(Check("service", .ok, "Runner answered on the administration socket."))
                if status.drain != nil {
                    checks.append(Check("drain", .blocked, "Runner is draining. Use another host for new agents."))
                }
                if let probe = try? await HostAdministrationServer.requestWithPeer(.doctor, configuration: config),
                   probe.pid == pid, case .doctor(let tools) = probe.response {
                    live = tools
                }
            }
        } else {
            checks.append(Check("service", .blocked, fits
                ? "No matching response. Check the user service or foreground serve process and directory options."
                : "Socket path too long. Choose a shorter --runtime-directory."))
        }
        let controlPID = canConnect ? HostAdministrationServer.controlSocketPeer(configuration: config) : nil
        let control = controlPID != nil && (servicePID == nil || controlPID == servicePID)
        checks.append(Check("control", control ? .ok : .blocked, control
            ? "Control socket accepts connections." : "Check graftty.sock and ensure only one runner uses this runtime directory."))
        if live == nil {
            checks.append(Check("environment", .unknown, "Local estimates only. Start or update the runner to verify its PATH."))
        }
        checks += Self.toolChecks(live ?? HostToolAvailability(configuration: config))
        return Report(environment: live == nil ? "local" : "service", checks: checks)
    }

    private static func directory(_ id: String, _ url: URL) -> Check {
        var info = stat()
        guard url.isFileURL, !url.path.utf8.contains(0), lstat(url.path, &info) == 0 else {
            return Check(id, .blocked, "Missing or inaccessible. Check directory options and run setup as the runner user.")
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            return Check(id, .blocked, "Choose a directory without a final symlink.")
        }
        guard info.st_uid == geteuid() else {
            return Check(id, .blocked, "Wrong owner. Run as the runner account and verify the directory options.")
        }
        guard info.st_mode & 0o777 == 0o700, access(url.path, R_OK | W_OK | X_OK) == 0 else {
            return Check(id, .blocked, "Verify this is a writable private directory and set its mode to 0700.")
        }
        return Check(id, .ok, "Private directory owned by this user.")
    }

    static func toolChecks(_ tools: HostToolAvailability) -> [Check] {
        var checks = [
            Check("PATH", tools.hasPath ? .ok : .blocked, tools.hasPath
                ? "Contains absolute entries." : "Set an absolute search path in the runner's launch environment."),
            Check("git", tools.git ? .ok : .blocked, tools.git
                ? "Executable found." : "Install Git and make git executable on the runner PATH."),
            Check("zmx", tools.zmx ? .ok : .blocked, tools.zmx
                ? "Executable found." : "Restore bundled zmx or set serve --zmx to the patched executable."),
            Check("shell", tools.shell ? .ok : .blocked, tools.shell
                ? "Executable found." : "Check serve --shell and restore the Bash launcher with setup if needed."),
            Check("providers", tools.providers.isEmpty ? .blocked : .ok, tools.providers.isEmpty
                ? "Install at least one agent CLI on the pane PATH." : "At least one agent CLI found.")
        ]
        for provider in TeamHookRuntime.allCases {
            let found = tools.providers.contains(provider)
            checks.append(Check(provider.executable, found ? .ok : .optional, found
                ? "\(provider.displayName) executable found."
                : "\(provider.displayName) missing from pane PATH. Install if needed."))
            if found {
                checks.append(Check("\(provider.executable).sign-in", .unknown, "sign-in: unknown. Verify separately as the runner user."))
            }
        }
        for tool in ["gh", "glab"] {
            let found = tools.forgeCLIs.contains(tool)
            checks.append(Check(tool, found ? .ok : .optional, found
                ? "Executable found." : "Missing. Install if needed for forge badges."))
        }
        return checks
    }
}
