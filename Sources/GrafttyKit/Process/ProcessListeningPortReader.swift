#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Kernel-backed list of the IPv4 loopback ports one process is listening on. Used to
/// find a provider's local server when the provider exposes no way to choose
/// or report its port.
public enum ProcessListeningPortReader {
    public static func listeningLoopbackTCPPorts(ofPID pid: pid_t) -> [Int] {
        #if os(Linux)
        let descriptors = (try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/fd")) ?? []
        let inodes = Set(descriptors.compactMap { descriptor -> String? in
            guard let target = try? FileManager.default.destinationOfSymbolicLink(
                atPath: "/proc/\(pid)/fd/\(descriptor)"
            ), target.hasPrefix("socket:["), target.hasSuffix("]") else { return nil }
            return String(target.dropFirst("socket:[".count).dropLast())
        })
        guard !inodes.isEmpty else { return [] }
        guard let table = try? String(contentsOfFile: "/proc/net/tcp", encoding: .utf8) else { return [] }
        return listeningPorts(inProcNetTCP: table, socketInodes: inodes)
        #else
        var ports: Set<Int> = []
        DarwinLibprocSocketScanner.enumerateListeningTCPSockets(forPID: pid) { port, socket in
            let info = socket.psi.soi_proto.pri_tcp.tcpsi_ini
            if socket.psi.soi_family == AF_INET,
               info.insi_laddr.ina_46.i46a_addr4.s_addr == UInt32(0x7f00_0001).bigEndian {
                ports.insert(Int(port))
            }
        }
        return ports.sorted()
        #endif
    }

    /// Ports of the `LISTEN` rows in `/proc/net/tcp` text whose socket
    /// inode belongs to `socketInodes`.
    static func listeningPorts(inProcNetTCP table: String, socketInodes: Set<String>) -> [Int] {
        var ports: Set<Int> = []
        for line in table.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            // sl local_address rem_address st tx_queue rx_queue tr:tm->when retrnsmt uid timeout inode
            guard fields.count > 9, fields[3] == "0A", socketInodes.contains(String(fields[9])),
                  fields[1].hasPrefix("0100007F:"),
                  let port = Int(fields[1].dropFirst(9), radix: 16), port > 0 else { continue }
            ports.insert(port)
        }
        return ports.sorted()
    }
}
