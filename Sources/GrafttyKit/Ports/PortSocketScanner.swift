import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Platform socket enumeration; the shared PortScanner owns pane attribution,
/// process-tree traversal, polling, and snapshot deduplication.
public protocol PortSocketScanning: Sendable {
    func listeningSockets(pids: Set<pid_t>) async -> [LsofOutputParser.Row]?
}

public struct LsofPortSocketScanner: PortSocketScanning {
    let runner: any LsofRunner
    public init(runner: any LsofRunner = SystemLsofRunner()) { self.runner = runner }
    public func listeningSockets(pids: Set<pid_t>) async -> [LsofOutputParser.Row]? {
        guard let output = await runner.run(pids: pids.sorted().map(String.init).joined(separator: ",")) else { return nil }
        return LsofOutputParser.parse(output)
    }
}

#if canImport(Darwin)
/// In-process macOS listening TCP socket scanner backed by Darwin `libproc`
/// (`proc_pidinfo(PROC_PIDLISTFDS)` + `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`),
/// mirroring `LinuxProcSocketScanner` without spawning `lsof`.
public struct DarwinLibprocSocketScanner: PortSocketScanning {
    private static let maximumDescriptorCapacity = 1_048_576

    private struct ListenerKey: Hashable {
        let address: String
        let port: UInt16
        let isIPv6: Bool
    }

    public init() {}

    public func listeningSockets(pids: Set<pid_t>) async -> [LsofOutputParser.Row]? {
        guard !pids.isEmpty else { return [] }
        // Run libproc syscalls off the scanner actor so actor isolation stays responsive.
        return await Task.detached(priority: .utility) {
            Self.scan(pids: pids)
        }.value
    }

    static func scan(pids: Set<pid_t>) -> [LsofOutputParser.Row] {
        var result: [LsofOutputParser.Row] = []
        for pid in pids where pid > 0 {
            result.append(contentsOf: listeningSockets(forPID: pid))
        }
        return result
    }

    /// Visits every TCP `LISTEN` socket descriptor owned by `pid` with a nonzero
    /// local port. Shared with `ProcessListeningPortReader` so Darwin socket
    /// enumeration stays in one place.
    static func enumerateListeningTCPSockets(
        forPID pid: pid_t,
        _ body: (_ port: UInt16, _ info: socket_fdinfo) -> Void
    ) {
        guard pid > 0, let descriptors = listFileDescriptors(forPID: pid) else { return }
        let socketSize = Int32(MemoryLayout<socket_fdinfo>.stride)
        for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let read = withUnsafeMutablePointer(to: &info) {
                proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, $0, socketSize)
            }
            guard read == socketSize,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP),
                  info.psi.soi_proto.pri_tcp.tcpsi_state == Int32(TSI_S_LISTEN) else { continue }
            // The kernel reports the port in network byte order in the low 16 bits.
            let port = UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_tcp.tcpsi_ini.insi_lport).bigEndian
            guard port > 0 else { continue }
            body(port, info)
        }
    }

    static func listeningSockets(forPID pid: pid_t) -> [LsofOutputParser.Row] {
        var resolvedName: String?
        var lookupAttempted = false
        var seen: Set<ListenerKey> = []
        var rows: [LsofOutputParser.Row] = []
        enumerateListeningTCPSockets(forPID: pid) { port, info in
            guard let (address, isIPv6) = formatLocalAddress(ini: info.psi.soi_proto.pri_tcp.tcpsi_ini) else { return }
            guard seen.insert(ListenerKey(address: address, port: port, isIPv6: isIPv6)).inserted else { return }
            if !lookupAttempted {
                lookupAttempted = true
                resolvedName = processName(forPID: pid)
            }
            guard let name = resolvedName else { return }
            rows.append(.init(processName: name, pid: pid, address: address, port: port, isIPv6: isIPv6))
        }
        return rows
    }

    private static func listFileDescriptors(forPID pid: pid_t) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        // Descriptors can open between the sizing call and the listing call;
        // retry once with a doubled buffer if the first fill saturates.
        var capacity = min(maximumDescriptorCapacity, Int(needed) / stride + 32)
        var descriptors: [proc_fdinfo] = []
        var count = 0
        for attempt in 0..<2 {
            descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
            let byteCount = Int32(capacity * stride)
            let used = descriptors.withUnsafeMutableBytes { buffer in
                proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, byteCount)
            }
            guard used > 0 else { return nil }
            count = min(capacity, Int(used) / stride)
            if count < capacity || attempt == 1 || capacity == maximumDescriptorCapacity { break }
            capacity = min(maximumDescriptorCapacity, capacity * 2)
        }
        return Array(descriptors.prefix(count))
    }

    private static func formatLocalAddress(ini: in_sockinfo) -> (address: String, isIPv6: Bool)? {
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        // Check INI_IPV6 before INI_IPV4 so dual-stack `::` sockets (vflag = INI_IPV4 | INI_IPV6)
        // format as IPv6 `::`, while IPv4-mapped IPv6 sockets (vflag = INI_IPV4) format as IPv4.
        if (ini.insi_vflag & UInt8(INI_IPV6)) != 0 {
            var addr = ini.insi_laddr.ina_6
            // Strip KAME embedded interface index from link-local IPv6 addresses (fe80::/10).
            withUnsafeMutableBytes(of: &addr) { bytes in
                if bytes.count >= 4, bytes[0] == 0xfe, (bytes[1] & 0xc0) == 0x80 {
                    bytes[2] = 0
                    bytes[3] = 0
                }
            }
            guard inet_ntop(AF_INET6, &addr, &output, socklen_t(output.count)) != nil else { return nil }
            return (String(cString: output), true)
        }
        if (ini.insi_vflag & UInt8(INI_IPV4)) != 0 {
            var addr = ini.insi_laddr.ina_46.i46a_addr4
            guard inet_ntop(AF_INET, &addr, &output, socklen_t(output.count)) != nil else { return nil }
            return (String(cString: output), false)
        }
        return nil
    }

    private static func processName(forPID pid: pid_t) -> String? {
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, size) == size else { return nil }
        let name = decodeFixedCString(bsd.pbi_name)
        if !name.isEmpty { return name }
        return decodeFixedCString(bsd.pbi_comm)
    }

    private static func decodeFixedCString<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { raw in
            let length = raw.firstIndex(of: 0) ?? raw.count
            return String(decoding: raw.prefix(length), as: UTF8.self)
        }
    }
}
#endif

public struct LinuxProcSocketScanner: PortSocketScanning {
    let procRoot: URL
    public init(procRoot: URL = URL(fileURLWithPath: "/proc")) { self.procRoot = procRoot }
    public func listeningSockets(pids: Set<pid_t>) async -> [LsofOutputParser.Row]? {
        // Procfs reads can block independently of the main actor or scanner actor.
        await Task.detached(priority: .utility) { scan(pids: pids) }.value
    }

    private func scan(pids: Set<pid_t>) -> [LsofOutputParser.Row]? {
        var owners: [UInt64: [(pid_t, String)]] = [:]
        for pid in pids where pid > 0 {
            let process = procRoot.appendingPathComponent(String(pid))
            guard let descriptors = try? FileManager.default.contentsOfDirectory(atPath: process.appendingPathComponent("fd").path),
                  let name = try? String(contentsOf: process.appendingPathComponent("comm"), encoding: .utf8) else { continue }
            var inodes: Set<UInt64> = []
            for descriptor in descriptors {
                guard let link = try? FileManager.default.destinationOfSymbolicLink(atPath: process.appendingPathComponent("fd/" + descriptor).path),
                      link.hasPrefix("socket:["), link.hasSuffix("]"),
                      let inode = UInt64(link.dropFirst(8).dropLast()) else { continue }
                inodes.insert(inode)
            }
            for inode in inodes { owners[inode, default: []].append((pid, name.trimmingCharacters(in: .newlines))) }
        }
        guard !owners.isEmpty else { return [] }
        var result: [LsofOutputParser.Row] = []
        var readable = false
        // Use this host's network namespace; sockets in nested namespaces are
        // not reachable through the host loopback tunnel.
        for table in ["tcp", "tcp6"] {
            guard let text = try? String(contentsOf: procRoot.appendingPathComponent("net/" + table), encoding: .utf8) else { continue }
            readable = true
            for line in text.split(separator: "\n") {
                let fields = line.split(whereSeparator: \.isWhitespace)
                guard fields.count > 9, fields[3] == "0A", let inode = UInt64(fields[9]),
                      let processes = owners[inode] else { continue }
                let local = fields[1].split(separator: ":")
                guard local.count == 2, let port = UInt16(local[1], radix: 16), port > 0,
                      let address = Self.address(String(local[0]), ipv6: table == "tcp6") else { continue }
                for (pid, name) in processes {
                    result.append(.init(processName: name, pid: pid, address: address, port: port, isIPv6: table == "tcp6"))
                }
            }
        }
        return readable ? result : nil
    }

    private static func address(_ text: String, ipv6: Bool) -> String? {
        guard text.count == (ipv6 ? 32 : 8) else { return nil }
        let characters = Array(text)
        var bytes: [UInt8] = []
        for index in stride(from: 0, to: characters.count, by: 8) {
            guard let word = UInt32(String(characters[index..<index + 8]), radix: 16) else { return nil }
            // procfs prints each native-endian 32-bit word in hexadecimal.
            withUnsafeBytes(of: word) { bytes.append(contentsOf: $0) }
        }
        var output = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let succeeded = bytes.withUnsafeBytes { pointer in
            inet_ntop(ipv6 ? AF_INET6 : AF_INET, pointer.baseAddress, &output, socklen_t(output.count)) != nil
        }
        return succeeded ? String(cString: output) : nil
    }
}
