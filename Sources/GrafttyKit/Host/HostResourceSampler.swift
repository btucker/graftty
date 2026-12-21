import Foundation
import GrafttyProtocol
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Sampling runs off the main actor and does not launch subprocesses.
public actor HostResourceSampler {
    #if os(macOS)
    private var previousTicks: [UInt32]?

    private func cpuLoad() -> Double? {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: load) / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &load) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let ticks = [load.cpu_ticks.0, load.cpu_ticks.1, load.cpu_ticks.2, load.cpu_ticks.3]
        defer { previousTicks = ticks }
        guard let previousTicks else { return nil }
        let delta = zip(ticks, previousTicks).map { Double($0 &- $1) }
        let total = delta.reduce(0, +)
        return total > 0 ? 1 - delta[Int(CPU_STATE_IDLE)] / total : nil
    }

    public nonisolated static var memoryPressure: Bool {
        var level: Int32 = 0
        var size = MemoryLayout.size(ofValue: level)
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 && level > 1
    }
    #endif
    private var linux = LinuxHostResourceMeasurements()
    private var lastSampleInstant: ContinuousClock.Instant?
    public init() {}
    public func sample(diskPath: String, activeWorktrees: Int, pendingOperations: Int) -> HostResourceSnapshot {
        let now = ContinuousClock.now
        let elapsedSeconds: Double? = lastSampleInstant.map { previous in
            let delta = previous.duration(to: now)
            return Double(delta.components.seconds) + Double(delta.components.attoseconds) / 1e18
        }
        lastSampleInstant = now
        #if os(Linux)
        let operatingSystem = "linux"
        let cgroup = LinuxCgroupV2Readings.readCurrent()
        let measurements = linux.sample(
            stat: try? String(contentsOfFile: "/proc/stat", encoding: .utf8),
            meminfo: try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8),
            cgroup: cgroup,
            elapsedSeconds: elapsedSeconds
        )
        #else
        let operatingSystem = "macos"
        let measurements = LinuxHostResourceMeasurements.Measurements(cpuCount: ProcessInfo.processInfo.activeProcessorCount,
            cpuUtilization: cpuLoad(), memoryTotalBytes: Int64(exactly: ProcessInfo.processInfo.physicalMemory),
            memoryAvailableBytes: nil)
        #endif
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture: String? = nil
        #endif
        return HostResourceSnapshot(sampledAt: Date().timeIntervalSince1970, architecture: architecture, operatingSystem: operatingSystem,
            cpuCount: measurements.cpuCount, cpuUtilization: measurements.cpuUtilization,
            memoryTotalBytes: measurements.memoryTotalBytes, memoryAvailableBytes: measurements.memoryAvailableBytes,
            diskPath: diskPath, diskAvailableBytes: Self.availableDiskBytes(at: diskPath), activeWorktrees: activeWorktrees,
            pendingWorktreeOperations: pendingOperations)
    }

    nonisolated static func availableDiskBytes(at path: String) -> Int64? {
        var info = statvfs()
        guard statvfs(path, &info) == 0 else { return nil }
        let (bytes, overflow) = UInt64(info.f_bavail).multipliedReportingOverflow(by: UInt64(info.f_frsize))
        return overflow ? nil : Int64(exactly: bytes)
    }
}

struct LinuxCgroupV2Readings: Sendable {
    var cpuMax: String?
    var cpuStat: String?
    var memoryMax: String?
    var memoryCurrent: String?
    var memoryStat: String?

    /// Returns candidate cgroup v2 directories ordered from the process's leaf
    /// cgroup up through its ancestors to `cgroupRoot` so hierarchical limits
    /// (systemd slices, pod/container parents) and bind-mounted roots are found.
    static func cgroupDirectories(procSelfCgroup: String?, cgroupRoot: String = "/sys/fs/cgroup") -> [String] {
        guard let procSelfCgroup else { return [] }
        for line in procSelfCgroup.split(separator: "\n") {
            // Unified cgroup v2 hierarchy line: `0::<path>`
            guard line.hasPrefix("0::") else { continue }
            let relative = String(line.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard relative.hasPrefix("/") else { return [] }
            let normalizedRoot = cgroupRoot.hasSuffix("/") && cgroupRoot.count > 1
                ? String(cgroupRoot.dropLast()) : cgroupRoot
            var directories: [String] = []
            let components = relative.split(separator: "/")
            var depth = components.count
            while depth > 0 {
                let subpath = "/" + components.prefix(depth).joined(separator: "/")
                directories.append(normalizedRoot + subpath)
                depth -= 1
            }
            directories.append(normalizedRoot)
            return directories
        }
        return []
    }

    static func cgroupDirectory(procSelfCgroup: String?, cgroupRoot: String = "/sys/fs/cgroup") -> String? {
        cgroupDirectories(procSelfCgroup: procSelfCgroup, cgroupRoot: cgroupRoot).first
    }

    static func readCurrent(procSelfCgroupPath: String = "/proc/self/cgroup", cgroupRoot: String = "/sys/fs/cgroup") -> Self? {
        let candidates = cgroupDirectories(
            procSelfCgroup: try? String(contentsOfFile: procSelfCgroupPath, encoding: .utf8),
            cgroupRoot: cgroupRoot
        )
        guard !candidates.isEmpty else { return nil }
        return readHierarchy(directories: candidates)
    }

    static func readHierarchy(directories: [String]) -> Self? {
        var bestCPUQuota: Double?
        var bestCPUMax: String?
        var bestCPUStat: String?
        var bestMemLimit: Int64?
        var bestMemMax: String?
        var bestMemCurrent: String?
        var bestMemStat: String?

        for directory in directories {
            if let cpuMax = try? String(contentsOfFile: directory + "/cpu.max", encoding: .utf8),
               let quota = LinuxHostResourceMeasurements.parseCPUQuotaCPUs(cpuMax),
               bestCPUQuota.map({ quota < $0 }) ?? true {
                bestCPUQuota = quota
                bestCPUMax = cpuMax
                bestCPUStat = try? String(contentsOfFile: directory + "/cpu.stat", encoding: .utf8)
            }
            if let memMax = try? String(contentsOfFile: directory + "/memory.max", encoding: .utf8),
               let limit = LinuxHostResourceMeasurements.parsePositiveInt64(memMax),
               bestMemLimit.map({ limit < $0 }) ?? true {
                bestMemLimit = limit
                bestMemMax = memMax
                bestMemCurrent = try? String(contentsOfFile: directory + "/memory.current", encoding: .utf8)
                bestMemStat = try? String(contentsOfFile: directory + "/memory.stat", encoding: .utf8)
            }
        }
        guard bestCPUMax != nil || bestMemMax != nil else { return nil }
        return Self(
            cpuMax: bestCPUMax,
            cpuStat: bestCPUStat,
            memoryMax: bestMemMax,
            memoryCurrent: bestMemCurrent,
            memoryStat: bestMemStat
        )
    }
}

struct LinuxHostResourceMeasurements {
    struct Measurements {
        var cpuCount: Int?
        var cpuUtilization: Double?
        var memoryTotalBytes: Int64?
        var memoryAvailableBytes: Int64?
    }
    private var previous: [UInt64]?
    private var previousCgroupUsageUsec: UInt64?

    mutating func sample(
        stat: String?,
        meminfo: String?,
        cgroup: LinuxCgroupV2Readings? = nil,
        elapsedSeconds: Double? = nil
    ) -> Measurements {
        let rows = stat?.split(separator: "\n") ?? []
        let fields = rows.first(where: { $0.hasPrefix("cpu ") })?.split(whereSeparator: \.isWhitespace).dropFirst()
        // guest and guest_nice are already included in user and nice; only sum the first eight counters.
        let counters = fields.map { Array($0.prefix(8)).compactMap { UInt64($0) } }
        let current = counters.flatMap { $0.count == 8 ? $0 : nil }
        defer { previous = current }
        var hostUtilization: Double?
        if let previous, let current, zip(previous, current).allSatisfy({ $0 <= $1 }) {
            let deltas = zip(previous, current).map { Double($1 - $0) }
            let total = deltas.reduce(0, +)
            if total > 0 { hostUtilization = (total - deltas[3] - deltas[4]) / total }
        }
        let hostCount = rows.filter { row in
            let key = row.split(whereSeparator: \.isWhitespace).first ?? ""
            return key.hasPrefix("cpu") && !key.dropFirst(3).isEmpty && key.dropFirst(3).allSatisfy(\.isNumber)
        }.count
        let resolvedHostCount: Int? = hostCount > 0 ? hostCount : nil

        let cgroupQuotaCPUs = cgroup?.cpuMax.flatMap(Self.parseCPUQuotaCPUs)
        let currentCgroupUsage = cgroup?.cpuStat.flatMap(Self.parseCPUUsageUsec)
        let priorCgroupUsage = previousCgroupUsageUsec
        previousCgroupUsageUsec = currentCgroupUsage

        let cpuCount: Int?
        let cpuUtilization: Double?
        if let quotaCPUs = cgroupQuotaCPUs, quotaCPUs.isFinite, quotaCPUs > 0 {
            let effectiveCPUs: Double
            if let host = resolvedHostCount {
                effectiveCPUs = min(Double(host), quotaCPUs)
                cpuCount = max(1, min(host, Int(ceil(effectiveCPUs))))
            } else if quotaCPUs < Double(Int.max) {
                effectiveCPUs = quotaCPUs
                cpuCount = max(1, Int(ceil(quotaCPUs)))
            } else {
                effectiveCPUs = quotaCPUs
                cpuCount = nil
            }
            if let priorCgroupUsage, let currentCgroupUsage, currentCgroupUsage >= priorCgroupUsage,
               let elapsedSeconds, elapsedSeconds > 0, effectiveCPUs > 0 {
                let raw = Double(currentCgroupUsage - priorCgroupUsage) / (elapsedSeconds * 1_000_000.0 * effectiveCPUs)
                cpuUtilization = min(1.0, max(0.0, raw))
            } else {
                cpuUtilization = nil
            }
        } else {
            cpuCount = resolvedHostCount
            cpuUtilization = hostUtilization
        }

        let memory = meminfo?.split(separator: "\n").reduce(into: [String: Int64]()) { values, row in
            let parts = row.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3, parts[2] == "kB", let amount = Int64(parts[1]), amount >= 0 else { return }
            let (bytes, overflow) = amount.multipliedReportingOverflow(by: 1024)
            if !overflow { values[String(parts[0])] = bytes }
        } ?? [:]
        let hostTotal = memory["MemTotal:"]
        let hostAvailable = memory["MemAvailable:"].flatMap { value in hostTotal.map { value <= $0 ? value : nil } ?? nil }

        let total: Int64?
        let available: Int64?
        if let cgroupLimit = cgroup?.memoryMax.flatMap(Self.parsePositiveInt64),
           hostTotal.map({ cgroupLimit < $0 }) ?? true {
            total = cgroupLimit
            if let currentBytes = cgroup?.memoryCurrent.flatMap(Self.parseNonNegativeInt64) {
                let inactiveFile = cgroup?.memoryStat.flatMap { Self.parseMemoryStatField("inactive_file", in: $0) } ?? 0
                let reclaimable = min(currentBytes, max(0, inactiveFile))
                let workingSet = currentBytes - reclaimable
                let cgroupAvailable = max(0, cgroupLimit - workingSet)
                let clamped = min(cgroupLimit, cgroupAvailable)
                available = hostAvailable.map { min($0, clamped) } ?? clamped
            } else {
                available = nil
            }
        } else {
            total = hostTotal
            available = hostAvailable
        }
        return Measurements(cpuCount: cpuCount, cpuUtilization: cpuUtilization,
            memoryTotalBytes: total, memoryAvailableBytes: available)
    }

    static func parseCPUQuotaCPUs(_ text: String) -> Double? {
        let parts = text.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, parts[0] != "max",
              let quota = UInt64(parts[0]), quota > 0,
              let period = UInt64(parts[1]), period > 0 else { return nil }
        return Double(quota) / Double(period)
    }

    static func parseCPUUsageUsec(_ text: String) -> UInt64? {
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == "usage_usec", let value = UInt64(parts[1]) {
                return value
            }
        }
        return nil
    }

    static func parsePositiveInt64(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != "max", let value = Int64(trimmed), value > 0 else { return nil }
        return value
    }

    static func parseNonNegativeInt64(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int64(trimmed), value >= 0 else { return nil }
        return value
    }

    static func parseMemoryStatField(_ key: String, in text: String) -> Int64? {
        for line in text.split(separator: "\n") {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, parts[0] == key, let value = Int64(parts[1]), value >= 0 {
                return value
            }
        }
        return nil
    }
}
