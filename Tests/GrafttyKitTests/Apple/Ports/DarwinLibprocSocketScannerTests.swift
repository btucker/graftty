import Darwin
import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("DarwinLibprocSocketScanner")
struct DarwinLibprocSocketScannerTests {
    @Test("@spec PORTS-1.8: While scanning macOS panes, the application shall discover TCP IPv4 and IPv6 listening sockets owned by the requested process subtree in-process via libproc without spawning lsof, excluding non-listening, non-TCP, and port-zero sockets and ignoring inaccessible or exited PIDs.")
    func discoversIPv4AndIPv6ListenersAndExcludesNonListenersAndRestrictedPIDs() async throws {
        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        listener.arguments = ["-c", """
        import json, socket, time

        socks = []
        ports = {}

        s4 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s4.bind(('127.0.0.1', 0))
        s4.listen(5)
        socks.append(s4)
        ports['v4_loopback'] = s4.getsockname()[1]

        s4_any = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s4_any.bind(('0.0.0.0', 0))
        s4_any.listen(5)
        socks.append(s4_any)
        ports['v4_any'] = s4_any.getsockname()[1]

        s6 = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s6.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
        s6.bind(('::1', 0))
        s6.listen(5)
        socks.append(s6)
        ports['v6_loopback'] = s6.getsockname()[1]

        s6_any = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s6_any.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        s6_any.bind(('::', 0))
        s6_any.listen(5)
        socks.append(s6_any)
        ports['v6_any'] = s6_any.getsockname()[1]

        s6_mapped = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
        s6_mapped.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        s6_mapped.bind(('::ffff:127.0.0.1', 0))
        s6_mapped.listen(5)
        socks.append(s6_mapped)
        ports['v6_mapped'] = s6_mapped.getsockname()[1]

        udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        udp.bind(('127.0.0.1', 0))
        socks.append(udp)
        ports['udp'] = udp.getsockname()[1]

        client = socket.create_connection(('127.0.0.1', ports['v4_loopback']))
        accepted, _ = s4.accept()
        socks.extend([client, accepted])

        unbound = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        socks.append(unbound)

        print(json.dumps(ports), flush=True)
        time.sleep(30)
        """]
        let stdout = Pipe()
        listener.standardOutput = stdout
        listener.standardError = FileHandle.nullDevice
        try listener.run()
        defer {
            listener.terminate()
            listener.waitUntilExit()
        }

        let line = try #require(String(data: stdout.fileHandleForReading.availableData, encoding: .utf8))
        let ports = try JSONDecoder().decode([String: UInt16].self, from: Data(line.utf8))
        let pid = listener.processIdentifier

        // Include PID 1 (root-owned, EPERM under normal non-root macOS inspection) and a nonexistent PID.
        let scanner = DarwinLibprocSocketScanner()
        let inspectablePIDs: Set<pid_t> = geteuid() == 0 ? [pid, 999_999] : [pid, 1, 999_999]
        let rows = try #require(await scanner.listeningSockets(pids: inspectablePIDs))

        #expect(rows.allSatisfy { $0.pid == pid && !$0.processName.isEmpty && $0.port > 0 })
        #expect(rows.contains { $0.port == ports["v4_loopback"] && $0.address == "127.0.0.1" && !$0.isIPv6 })
        #expect(rows.contains { $0.port == ports["v4_any"] && $0.address == "0.0.0.0" && !$0.isIPv6 })
        #expect(rows.contains { $0.port == ports["v6_loopback"] && $0.address == "::1" && $0.isIPv6 })
        #expect(rows.contains { $0.port == ports["v6_any"] && $0.address == "::" && $0.isIPv6 })
        #expect(rows.contains { $0.port == ports["v6_mapped"] && $0.address == "127.0.0.1" && !$0.isIPv6 })
        #expect(!rows.contains { $0.port == ports["udp"] })
        #expect(rows.count == 5)

        // Restricted-only or missing-only PID sets return empty rather than nil.
        let uninspectablePIDs: Set<pid_t> = geteuid() == 0 ? [999_999] : [1, 999_999]
        #expect(await scanner.listeningSockets(pids: uninspectablePIDs) == [])
        #expect(await scanner.listeningSockets(pids: []) == [])

        // Default PortScanner on macOS discovers listeners via libproc and collapses scopes accurately.
        let portScanner = PortScanner()
        let pane = PaneSlotID()
        await portScanner.registerPane(pane, shellPID: pid)
        await portScanner.tick()
        let bindings = await portScanner.bindings(for: pane)
        #expect(bindings.first { $0.port == ports["v4_loopback"] }?.scope == .loopback)
        #expect(bindings.first { $0.port == ports["v4_any"] }?.scope == .lan)
        #expect(bindings.first { $0.port == ports["v6_loopback"] }?.host == "::1")
        #expect(bindings.first { $0.port == ports["v6_any"] }?.host == "::1")
        #expect(bindings.first { $0.port == ports["v6_mapped"] }?.host == "127.0.0.1")
    }

    @Test("Process exit clears listeners and fresh replacement process is discovered cleanly")
    func handlesProcessExitAndReplacement() async throws {
        func spawnLoopbackListener() throws -> (Process, UInt16) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", """
            import socket, time
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.bind(('127.0.0.1', 0))
            s.listen(5)
            print(s.getsockname()[1], flush=True)
            time.sleep(30)
            """]
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let text = String(data: stdout.fileHandleForReading.availableData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let port = UInt16(text) else {
                process.terminate()
                process.waitUntilExit()
                throw CancellationError()
            }
            return (process, port)
        }

        let scanner = PortScanner()
        let pane = PaneSlotID()
        let (first, firstPort) = try spawnLoopbackListener()
        defer {
            if first.isRunning {
                first.terminate()
                first.waitUntilExit()
            }
        }
        await scanner.registerPane(pane, shellPID: first.processIdentifier)
        await scanner.tick()
        #expect(await scanner.bindings(for: pane).map(\.port) == [firstPort])

        first.terminate()
        first.waitUntilExit()
        await scanner.tick()
        #expect(await scanner.bindings(for: pane).isEmpty)

        let (second, secondPort) = try spawnLoopbackListener()
        defer {
            second.terminate()
            second.waitUntilExit()
        }
        await scanner.registerPane(pane, shellPID: second.processIdentifier)
        await scanner.tick()
        #expect(await scanner.bindings(for: pane).map(\.port) == [secondPort])
    }
}
