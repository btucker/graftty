#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// Another process's arguments and environment, as the kernel recorded them at exec.
/// macOS withholds the environment of its own programs, such as `/bin/sh`.
struct ProcessArguments: Equatable {
    var arguments: [String]
    var environment: [String: String]

    static func read(pid: pid_t) -> Self? {
        #if os(Linux)
        func strings(_ file: String) -> [String]? {
            guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/\(file)") else { return nil }
            return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        }
        guard let arguments = strings("cmdline") else { return nil }
        return Self(arguments: arguments, environment: parseEnvironment(strings("environ") ?? []))
        #else
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard pid > 0, sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return parse(procArgs: buffer.prefix(size))
        #endif
    }

    /// `KERN_PROCARGS2`: the argument count, the executable's path, NUL padding,
    /// the arguments, then the environment up to an empty string.
    static func parse(procArgs bytes: ArraySlice<UInt8>) -> Self? {
        let countSize = MemoryLayout<Int32>.size
        guard bytes.count > countSize else { return nil }
        let count = bytes.prefix(countSize).withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var rest = bytes.dropFirst(countSize).drop { $0 != 0 }.drop { $0 == 0 }
        func next() -> String? {
            guard let end = rest.firstIndex(of: 0) else { return nil }
            defer { rest = rest[(end + 1)...] }
            return String(decoding: rest[..<end], as: UTF8.self)
        }
        var arguments: [String] = []
        while arguments.count < count, let argument = next() { arguments.append(argument) }
        var environment: [String] = []
        while let entry = next(), !entry.isEmpty { environment.append(entry) }
        return Self(arguments: arguments, environment: parseEnvironment(environment))
    }

    private static func parseEnvironment(_ entries: [String]) -> [String: String] {
        Dictionary(entries.compactMap { entry in
            entry.firstIndex(of: "=").map { (String(entry[..<$0]), String(entry[entry.index(after: $0)...])) }
        }, uniquingKeysWith: { first, _ in first })
    }
}
