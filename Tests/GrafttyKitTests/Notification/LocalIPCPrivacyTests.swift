import Foundation
import Testing
@testable import GrafttyKit
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct LocalIPCPrivacyTests {
    @Test("@spec ATTN-2.29: When the control socket starts, the application shall require a private user-owned parent directory, publish the socket with mode 0600, and accept only peers with its effective user ID.")
    func socketRequiresPrivateParent() throws {
        let directory = URL(fileURLWithPath: "/tmp/graftty-ipc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])
        defer { try? files.removeItem(at: directory) }
        let socket = directory.appendingPathComponent("s")
        let server = SocketServer(socketPath: socket.path)
        defer { server.stop() }
        #expect(throws: (any Error).self) { try server.start() }
        server.stop()

        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try server.start()
        let mode = try files.attributesOfItem(atPath: socket.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test("@spec REMOTE-30.26: When the host loads an MCP proxy policy, it shall read a private, single-link regular file of at most 1 MiB from a user-owned directory that only the owner can write.")
    func policyRequiresPrivateFileAndTrustedParent() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: directory) }
        let policy = MCPProxyPolicy(servers: [:], grants: [])
        let file = directory.appendingPathComponent("policy.json")
        try JSONEncoder().encode(policy).write(to: file)
        try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        #expect(throws: (any Error).self) { try MCPProxyPolicy.load(from: file) }

        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        #expect(try MCPProxyPolicy.load(from: file).servers.isEmpty)

        let aliasFile = directory.appendingPathComponent("alias.json")
        try files.linkItem(at: file, to: aliasFile)
        #expect(throws: (any Error).self) { try MCPProxyPolicy.load(from: file) }

        try files.removeItem(at: aliasFile)
        try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: directory.path)
        #expect(throws: (any Error).self) { try MCPProxyPolicy.load(from: file) }
    }
    @Test("@spec REMOTE-22.71: While the host administration socket is at its client limit, the application shall promptly reject new clients and release idle or stalled connections at their I/O deadlines.")
    func administrationLimitsClientsAndExpiresIdleConnections() async throws {
        let root = URL(fileURLWithPath: "/tmp/graftty-admin-\(UUID().uuidString.prefix(8))")
        let configuration = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"))
        try configuration.prepareDirectories()
        defer { try? FileManager.default.removeItem(at: root) }

        let path = HostAdministrationServer.socketPath(configuration: configuration)
        let server = HostAdministrationServer(configuration: configuration, maxClients: 1, readTimeout: .seconds(2)) {
            _ in .ok
        }
        try server.start()
        defer { server.stop() }

        let silent = try connectAdmin(path)
        defer { close(silent) }
        let excess = try connectAdmin(path)
        defer { close(excess) }
        try expectClosed(excess, withinMilliseconds: 1_000)
        try expectClosed(silent, withinMilliseconds: 3_000)
        #expect(try await HostAdministrationServer.request(.status, configuration: configuration) == .ok)
    }

    @Test("Stopping HostAdministrationServer right after a response does not schedule on a shut-down EventLoop or leak deadline promises")
    func administrationImmediateStopAfterResponseDoesNotLeakPromises() async throws {
        let root = URL(fileURLWithPath: "/tmp/graftty-admin-stop-\(UUID().uuidString.prefix(8))")
        let configuration = HostConfiguration(stateDirectory: root, runtimeDirectory: root.appendingPathComponent("run"))
        try configuration.prepareDirectories()
        defer { try? FileManager.default.removeItem(at: root) }

        for _ in 0..<25 {
            let server = HostAdministrationServer(configuration: configuration, maxClients: 2, readTimeout: .seconds(2)) {
                _ in .ok
            }
            try server.start()
            #expect(try await HostAdministrationServer.request(.status, configuration: configuration) == .ok)
            server.stop()
        }
    }

    private func connectAdmin(_ path: String) throws -> Int32 {
        var address = try LocalIPC.unixAddress(path)
        let fd = GrafttyPOSIX.socket(AF_UNIX, GrafttyPOSIX.streamSocket, 0)
        try #require(fd >= 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                GrafttyPOSIX.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = LocalIPC.posixError()
            close(fd)
            throw error
        }
        return fd
    }

    private func expectClosed(_ fd: Int32, withinMilliseconds timeout: Int32) throws {
        var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        try #require(GrafttyPOSIX.poll(&descriptor, 1, timeout) > 0)
        var byte: UInt8 = 0
        #expect(GrafttyPOSIX.recv(fd, &byte, 1, Int32(MSG_DONTWAIT)) == 0)
    }
}
