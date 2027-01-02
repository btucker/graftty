import Foundation
import GrafttyKit
import Testing
@testable import GrafttyRunner

struct RunnerDoctorTests {
    private let root = URL(fileURLWithPath: "/tmp/doctor-" + UUID().uuidString)
    private var config: HostConfiguration {
        HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"),
            zmxExecutable: root.appendingPathComponent("zmx-bin"), shell: "/bin/sh")
    }

    @Test("@spec REMOTE-22.74: When doctor reaches a matching runner, the application shall report its executable checks without disclosing paths or inferring provider sign-in.")
    func healthy() async throws {
        let host = config
        defer { try? FileManager.default.removeItem(at: root) }
        try host.prepareDirectories()
        try host.save()
        for tool in ["git", "zmx-bin", "agy"] {
            try Data("fixture".utf8).write(to: root.appendingPathComponent(tool))
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                ofItemAtPath: root.appendingPathComponent(tool).path)
        }
        let tools = HostToolAvailability(configuration: host, path: root.path, home: root.path, gitPath: root.path)
        let admin = HostAdministrationServer(configuration: host) { request in
            switch request {
            case .status: return .status(HostStatus(running: true, configuration: host, repositoryCount: 0, paneCount: 0))
            case .doctor: return .doctor(tools)
            default: return .error("unexpected")
            }
        }
        let socket = SocketServer(socketPath: host.socketPath)
        try socket.start()
        defer { socket.stop() }
        try admin.start()
        defer { admin.stop() }
        let reply = try await HostAdministrationServer.requestWithPeer(.status, configuration: host)
        #expect(reply.pid == getpid())
        let command = try Doctor.parse(["--state-directory", root.path, "--json"])
        let report = await command.inspect()
        #expect(report.ready, "\(report.text)")
        #expect(report.environment == "service")
        #expect(report.checks.contains { $0.id == "agy" && $0.status == .ok })
        #expect(report.checks.contains { $0.id == "codex" && $0.status == .optional })
        #expect(report.checks.contains { $0.id == "gh" && $0.status == .optional })
        #expect(report.text.contains("sign-in: unknown"))
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        #expect(!json.contains(root.path))
        #expect(!json.contains(root.lastPathComponent))
        #expect(!report.text.contains(root.path))
        socket.stop()
        let degraded = await command.inspect()
        #expect(!degraded.ready)
        #expect(degraded.checks.contains { $0.id == "control" && $0.status == .blocked })
    }

    @Test("@spec REMOTE-22.75: If runner directories are absent or unsafe, then doctor shall report blockers and recovery steps without creating or repairing files.")
    func degraded() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let command = try Doctor.parse(["--state-directory", root.path, "--runtime-directory", config.runtimeDirectory.path])
        let missing = await command.inspect()
        #expect(!missing.ready)
        #expect(missing.environment == "local")
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try config.prepareDirectories()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: config.runtimeDirectory.path)
        let file = root.appendingPathComponent("host-config.json")
        try Data("private-marker".utf8).write(to: file)
        let report = await command.inspect()
        for id in ["configuration", "runtime", "service", "control"] {
            #expect(report.checks.contains { $0.id == id && $0.status == .blocked && !$0.message.isEmpty })
        }
        #expect(!report.text.contains("private-marker"))
        #expect(try Data(contentsOf: file) == Data("private-marker".utf8))
        let attributes = try FileManager.default.attributesOfItem(atPath: config.runtimeDirectory.path)
        #expect(attributes[.posixPermissions] as? Int == 0o755)
    }

    @Test func shellLauncherAndRelativeGit() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var host = config
        host.shell = "bash"
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        for tool in ["bash", "git"] {
            try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent(tool).path,
                withDestinationPath: "/bin/sh")
        }
        func probe() -> HostToolAvailability {
            HostToolAvailability(configuration: host, path: bin.path, home: root.path, gitPath: "bin")
        }
        #expect(!probe().git)
        #expect(!probe().shell)
        let wrapper = URL(fileURLWithPath: AgentHookInstaller.wrappedUserShell(host.shell, rootDirectory: host.hooksDirectory))
        try FileManager.default.createDirectory(at: wrapper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: wrapper.path, withDestinationPath: "/bin/sh")
        #expect(probe().shell)
    }

    @Test func longSessionSocketWithShortRuntime() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var host = config
        host.stateDirectory = root.appendingPathComponent(String(repeating: "x", count: 70))
        try host.prepareDirectories()
        try host.save()
        let command = try Doctor.parse(["--state-directory", host.stateDirectory.path])
        let report = await command.inspect()
        #expect(report.checks.contains { $0.id == "zmx.socket" && $0.status == .blocked })
        #expect(report.checks.contains { $0.id == "runtime" && $0.status == .ok })
    }

    @Test func mismatchedState() async throws {
        let host = config
        defer { try? FileManager.default.removeItem(at: root) }
        try host.prepareDirectories()
        try host.save()
        let admin = HostAdministrationServer(configuration: host) { _ in
            var other = host
            other.stateDirectory = host.stateDirectory.appendingPathComponent("other")
            return .status(HostStatus(running: true, configuration: other, repositoryCount: 0, paneCount: 0))
        }
        try admin.start()
        defer { admin.stop() }
        let command = try Doctor.parse(["--state-directory", root.path])
        let report = await command.inspect()
        #expect(report.environment == "local")
        #expect(report.checks.contains { $0.id == "service" && $0.message.contains("different runner") }, "\(report.text)")
    }

    @Test("@spec REMOTE-22.76: If Git or all provider executables are missing, then doctor shall flag launch blockers and exclude agent wrappers.")
    func absentTools() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = config.hooksDirectory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("codex").path,
            withDestinationPath: bin.appendingPathComponent("tool").path)
        try Data().write(to: bin.appendingPathComponent("tool"))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bin.appendingPathComponent("tool").path)
        let tools = HostToolAvailability(configuration: config, path: bin.path, home: root.path, gitPath: bin.path)
        let checks = Doctor.toolChecks(tools)
        for id in ["git", "providers", "zmx"] {
            #expect(checks.contains { $0.id == id && $0.status == .blocked })
        }
    }
}
