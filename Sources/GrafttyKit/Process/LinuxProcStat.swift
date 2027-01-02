#if os(Linux)
import Foundation

enum LinuxProcStat {
    static func read(path: String = "/proc/stat") -> String? {
        // procfs reports size zero. Foundation's String(contentsOfFile:) can trap
        // while decoding /proc/stat when its contents span multiple pages.
        guard let file = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.readToEnd() else { return nil }
        return String(validating: bytes, as: UTF8.self)
    }
}
#endif
