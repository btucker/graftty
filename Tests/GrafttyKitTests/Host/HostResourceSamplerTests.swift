import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct HostResourceSamplerTests {
    #if os(Linux)
    @Test("@spec REMOTE-31.21: When Linux reports a zero file size for /proc/stat, the host shall read through EOF so CPU counters and boot time remain available across multiple pages.")
    func readsLinuxKernelStatThroughEOF() throws {
        let live = try #require(LinuxProcStat.read())
        #expect(live.hasPrefix("cpu "))
        #expect(live.contains("\nbtime "))

        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(LinuxProcStat.read(path: file.path) == nil)
        let stat = "cpu 1 2 3 4 5 6 7 8\ncpu0 1\nintr " + String(repeating: "0 ", count: 65536) + "\nbtime 123\n"
        try Data(stat.utf8).write(to: file)
        #expect(LinuxProcStat.read(path: file.path) == stat)
        try Data([0xff]).write(to: file)
        #expect(LinuxProcStat.read(path: file.path) == nil)
    }
    #endif

    @Test("@spec REMOTE-31.13: While a Linux host runs, the host shall periodically measure CPU utilization from successive kernel counters, available memory from MemAvailable, and unprivileged filesystem headroom, reporting unreadable or invalid measurements as unknown rather than zero.")
    func samplesLinuxCountersWithoutDoubleCountingGuestTime() throws {
        var sampler = LinuxHostResourceMeasurements()
        let first = sampler.sample(stat: "cpu 100 0 100 800 0 0 0 0 50 0\ncpu0 1\ncpu1 1\n", meminfo: "MemTotal: 1000 kB\nMemAvailable: 400 kB\n")
        #expect(first.cpuUtilization == nil)
        #expect(first.cpuCount == 2)
        #expect(first.memoryTotalBytes == 1024000)
        #expect(first.memoryAvailableBytes == 409600)
        let second = sampler.sample(stat: "cpu 150 0 150 900 0 0 0 0 75 0\ncpu0 1\ncpu1 1\n", meminfo: nil)
        #expect(second.cpuUtilization == 0.5)
        #expect(second.memoryAvailableBytes == nil)
        let reset = sampler.sample(stat: "cpu 1 0 0 1 0 0 0 0\n", meminfo: "MemFree: 200 kB\n")
        #expect(reset.cpuUtilization == nil)
        #expect(reset.memoryAvailableBytes == nil)
        #expect(sampler.sample(stat: nil, meminfo: nil).cpuUtilization == nil)
        #expect(sampler.sample(stat: "cpu 2 0 0 2 0 0 0 0\n", meminfo: nil).cpuUtilization == nil)
    }

    @Test func hostListSocketMessagesRoundTrip() throws {
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(NotificationMessage.listRemoteHosts)) == .listRemoteHosts)
        #expect(try JSONDecoder().decode(ResponseMessage.self, from: JSONEncoder().encode(ResponseMessage.remoteHosts([]))) == .remoteHosts([]))
    }

    @MainActor @Test func headlessSnapshotIncludesItsResourceSample() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = try HeadlessHostRuntime(configuration: HostConfiguration(stateDirectory: root,
            runtimeDirectory: root.appendingPathComponent("run"), zmxExecutable: URL(fileURLWithPath: "/bin/true")), initialState: AppState())
        let sample = HostResourceSnapshot(sampledAt: 100, cpuCount: 4, diskPath: root.path)
        runtime.hostResources = sample
        guard case .snapshot(_, let sidebar, _) = runtime.panesMessage() else { return }
        #expect(sidebar?.hostResources == sample)
    }

    @Test func invalidMemoryAndCountersStayUnknown() {
        var sampler = LinuxHostResourceMeasurements()
        let result = sampler.sample(stat: "cpu -1 0 0 1\n", meminfo: "MemTotal: 1 kB\nMemAvailable: 2 kB\n")
        #expect(result.cpuUtilization == nil)
        #expect(result.memoryAvailableBytes == nil)
        #expect(sampler.sample(stat: nil, meminfo: "MemTotal: 9223372036854775807 kB\n").memoryTotalBytes == nil)
    }

    @Test func diskProbeDistinguishesUnknownFromFull() async throws {
        let sampler = HostResourceSampler()
        let missing = await sampler.sample(diskPath: "/nonexistent-graftty-\(UUID().uuidString)", activeWorktrees: 2, pendingOperations: 1)
        #expect(missing.diskAvailableBytes == nil)
        #expect(missing.activeWorktrees == 2)
        #expect(missing.pendingWorktreeOperations == 1)
        #expect(missing.pendingPlacements == nil)
        let existing = await sampler.sample(diskPath: FileManager.default.temporaryDirectory.path, activeWorktrees: 0, pendingOperations: 0)
        #expect(try #require(existing.diskAvailableBytes) >= 0)
        #expect(existing.isValid)
    }

    @Test func cgroupV2LimitsOverrideHostMeasurementsWhenBounded() {
        var sampler = LinuxHostResourceMeasurements()
        let hostStat = "cpu 100 0 100 800 0 0 0 0\ncpu0 1\ncpu1 1\ncpu2 1\ncpu3 1\ncpu4 1\ncpu5 1\ncpu6 1\ncpu7 1\n"
        let hostMem = "MemTotal: 16777216 kB\nMemAvailable: 8388608 kB\n"
        let firstCgroup = LinuxCgroupV2Readings(
            cpuMax: "200000 100000\n",
            cpuStat: "usage_usec 1000000\nuser_usec 700000\n",
            memoryMax: "2147483648\n",
            memoryCurrent: "1073741824\n",
            memoryStat: "anon 536870912\ninactive_file 268435456\n"
        )
        let first = sampler.sample(stat: hostStat, meminfo: hostMem, cgroup: firstCgroup, elapsedSeconds: nil)
        #expect(first.cpuCount == 2)
        #expect(first.cpuUtilization == nil)
        #expect(first.memoryTotalBytes == 2_147_483_648)
        // workingSet = 1 GiB - 256 MiB = 768 MiB; available = 2 GiB - 768 MiB = 1280 MiB.
        #expect(first.memoryAvailableBytes == 1_342_177_280)

        let secondCgroup = LinuxCgroupV2Readings(
            cpuMax: "200000 100000\n",
            cpuStat: "usage_usec 6000000\n",
            memoryMax: "2147483648\n",
            memoryCurrent: "1073741824\n",
            memoryStat: "inactive_file 0\n"
        )
        // +5_000_000 usec over 5s on 2 CPUs = 0.5 utilization.
        let second = sampler.sample(stat: hostStat, meminfo: hostMem, cgroup: secondCgroup, elapsedSeconds: 5.0)
        #expect(second.cpuCount == 2)
        #expect(second.cpuUtilization == 0.5)
        #expect(second.memoryAvailableBytes == 1_073_741_824)
    }

    @Test func cgroupV2UnlimitedFallsBackToHostCounters() {
        var sampler = LinuxHostResourceMeasurements()
        let cgroup = LinuxCgroupV2Readings(
            cpuMax: "max 100000\n",
            cpuStat: "usage_usec 500000\n",
            memoryMax: "max\n",
            memoryCurrent: "100000\n",
            memoryStat: "inactive_file 0\n"
        )
        let first = sampler.sample(stat: "cpu 100 0 100 800 0 0 0 0\ncpu0 1\ncpu1 1\n",
                                   meminfo: "MemTotal: 1000 kB\nMemAvailable: 400 kB\n",
                                   cgroup: cgroup, elapsedSeconds: nil)
        #expect(first.cpuCount == 2)
        #expect(first.memoryTotalBytes == 1_024_000)
        #expect(first.memoryAvailableBytes == 409_600)
        let second = sampler.sample(stat: "cpu 150 0 150 900 0 0 0 0\ncpu0 1\ncpu1 1\n",
                                    meminfo: "MemTotal: 1000 kB\nMemAvailable: 400 kB\n",
                                    cgroup: cgroup, elapsedSeconds: 5.0)
        #expect(second.cpuUtilization == 0.5)
    }

    @Test func cgroupV2ParsesUnifiedHierarchyPath() {
        #expect(LinuxCgroupV2Readings.cgroupDirectory(procSelfCgroup: "0::/\n") == "/sys/fs/cgroup")
        #expect(LinuxCgroupV2Readings.cgroupDirectories(procSelfCgroup: "0::/docker/abc123\n") == [
            "/sys/fs/cgroup/docker/abc123",
            "/sys/fs/cgroup/docker",
            "/sys/fs/cgroup",
        ])
        #expect(LinuxCgroupV2Readings.cgroupDirectory(procSelfCgroup: "1:name=systemd:/user.slice\n") == nil)
    }

    @Test func cgroupV2LargeNumericQuotaDoesNotTrapAndHierarchyUsesTightestAncestor() throws {
        var sampler = LinuxHostResourceMeasurements()
        let huge = LinuxCgroupV2Readings(cpuMax: "9223372036854775807 1\n", cpuStat: "usage_usec 100\n")
        let boundedByHost = sampler.sample(stat: "cpu 10 0 10 80 0 0 0 0\ncpu0 1\ncpu1 1\n", meminfo: nil, cgroup: huge)
        #expect(boundedByHost.cpuCount == 2)
        let withoutHost = sampler.sample(stat: nil, meminfo: nil, cgroup: huge)
        #expect(withoutHost.cpuCount == nil)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cgroup-hier-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let leaf = root.appendingPathComponent("system.slice/graftty-runner.service")
        try FileManager.default.createDirectory(at: leaf, withIntermediateDirectories: true)
        // Ancestor root holds container limits; leaf holds "max".
        try Data("200000 100000\n".utf8).write(to: root.appendingPathComponent("cpu.max"))
        try Data("usage_usec 12345\n".utf8).write(to: root.appendingPathComponent("cpu.stat"))
        try Data("1073741824\n".utf8).write(to: root.appendingPathComponent("memory.max"))
        try Data("536870912\n".utf8).write(to: root.appendingPathComponent("memory.current"))
        try Data("max 100000\n".utf8).write(to: leaf.appendingPathComponent("cpu.max"))
        try Data("max\n".utf8).write(to: leaf.appendingPathComponent("memory.max"))
        let dirs = LinuxCgroupV2Readings.cgroupDirectories(
            procSelfCgroup: "0::/system.slice/graftty-runner.service\n",
            cgroupRoot: root.path
        )
        let readings = try #require(LinuxCgroupV2Readings.readHierarchy(directories: dirs))
        #expect(readings.cpuMax == "200000 100000\n")
        #expect(readings.memoryMax == "1073741824\n")
    }
}
