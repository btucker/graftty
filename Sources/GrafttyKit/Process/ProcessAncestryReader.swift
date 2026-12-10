#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Kernel-backed parent and controlling-terminal lookup for one process,
/// used to walk from a tool shell with no tty up to the pane that owns it.
public enum ProcessAncestryReader {
    public struct Entry: Equatable {
        public let parentPID: pid_t
        /// `/dev/ttysNNN` when the process has a controlling terminal.
        public let ttyPath: String?
        /// Kernel-retained process name (`pbi_name` / `comm`), which survives
        /// executable replacement or unlinking during in-place auto-updates.
        public let processName: String?

        public init(parentPID: pid_t, ttyPath: String?, processName: String? = nil) {
            self.parentPID = parentPID
            self.ttyPath = ttyPath
            self.processName = processName
        }
    }

    public static func entry(forPID pid: pid_t) -> Entry? {
        #if os(Linux)
        guard let info = LinuxProcessStat.read(pid: pid) else { return nil }
        // Linux encodes the tty device in stat; /proc/PID/fd/0 can be redirected.
        let device = info.terminalDevice
        let major = (device >> 8) & 0xfff
        let minor = (device & 0xff) | ((device >> 12) & 0xfff00)
        let tty: String?
        if (136...143).contains(major) {
            tty = "/dev/pts/\((major - 136) * 256 + minor)"
        } else if major == 4 {
            tty = minor < 64 ? "/dev/tty\(minor)" : "/dev/ttyS\(minor - 64)"
        } else {
            tty = nil
        }
        return Entry(parentPID: info.parentPID, ttyPath: tty, processName: info.commandName.isEmpty ? nil : info.commandName)
        #else
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, size)
        }
        guard rc == size else { return nil }
        var ttyPath: String?
        // e_tdev is NODEV (all bits set) when there is no controlling tty.
        if info.e_tdev != UInt32.max,
           let name = devname(dev_t(bitPattern: info.e_tdev), mode_t(S_IFCHR)) {
            ttyPath = "/dev/" + String(cString: name)
        }
        let processName = decodeCString(info.pbi_name) ?? decodeCString(info.pbi_comm)
        return Entry(parentPID: pid_t(info.pbi_ppid), ttyPath: ttyPath, processName: processName)
        #endif
    }

    /// Kernel-retained process name without resolving the controlling terminal.
    static func processName(forPID pid: pid_t) -> String? {
        #if os(Linux)
        guard let name = LinuxProcessStat.read(pid: pid)?.commandName, !name.isEmpty else { return nil }
        return name
        #else
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let rc = withUnsafeMutablePointer(to: &info) { ptr -> Int32 in
            proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ptr, size)
        }
        guard rc == size else { return nil }
        return decodeCString(info.pbi_name) ?? decodeCString(info.pbi_comm)
        #endif
    }

    #if !os(Linux)
    private static func decodeCString<T>(_ buffer: T) -> String? {
        withUnsafeBytes(of: buffer) { raw in
            let bytes = raw.prefix { $0 != 0 }
            guard !bytes.isEmpty else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }
    #endif
}
