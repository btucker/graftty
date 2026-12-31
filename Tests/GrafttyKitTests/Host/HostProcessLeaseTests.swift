import Foundation
import GrafttyTestSupport
import Testing
@testable import GrafttyKit

struct HostProcessLeaseTests {
    /// A lock belongs to a process, so another one has to hold it.
    @Test("@spec REMOTE-22.73: If another process already holds the host lease, then the application shall report the host as busy and close only its own lock file descriptor.")
    func busyLeaseClosesItsDescriptorOnce() async throws {
        let shortRootForUnixSockets = URL(fileURLWithPath: "/tmp/gl-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: shortRootForUnixSockets) }
        let configuration = HostConfiguration(stateDirectory: shortRootForUnixSockets.appendingPathComponent("state"),
                                              runtimeDirectory: shortRootForUnixSockets.appendingPathComponent("run"))
        try configuration.prepareDirectories()
        let holder = Process(), input = Pipe(), output = Pipe()
        holder.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        holder.arguments = ["-c", "import fcntl,sys; f=open(sys.argv[1],'w'); fcntl.lockf(f,fcntl.LOCK_EX); print('held',flush=True); sys.stdin.read()",
                            configuration.stateDirectory.appendingPathComponent("host.lock").path]
        holder.standardInput = input
        holder.standardOutput = output
        try holder.run()
        defer { try? input.fileHandleForWriting.close(); holder.waitUntilExit() }
        try #require(output.fileHandleForReading.availableData == Data("held\n".utf8))

        var closed: [Int32] = []
        #expect(throws: HostRuntimeError.self) {
            _ = try HostProcessLease(configuration: configuration) { closed.append($0); return close($0) }
        }
        #expect(closed.count == 1)
    }
}
