import Foundation
@testable import GrafttyKit
import GrafttyTestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct ExclusiveFileLockTests {
    /// Another thread can get the descriptor's number as soon as it is closed.
    @Test func aLockThatIsTakenClosesItsFileOnce() async throws {
        let folder = try makeTempDir(prefix: "file-lock")
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("lock")
        let held = try ExclusiveFileLock(url: url)
        let lost = await withTaskGroup(of: Int.self) { group in
            group.addTask {
                for _ in 0..<40_000 where !Task.isCancelled { _ = try? ExclusiveFileLock(url: url, wait: false) }
                return 0
            }
            for _ in 0..<3 {
                group.addTask {
                    while !Task.isCancelled {
                        let other = open("/dev/null", O_RDONLY | O_CLOEXEC)
                        guard other >= 0 else { continue }
                        usleep(20)
                        if close(other) != 0 { return 1 }
                    }
                    return 0
                }
            }
            let first = await group.next() ?? 0
            group.cancelAll()
            return await group.reduce(first, +)
        }
        withExtendedLifetime(held) {}
        #expect(lost == 0)
    }
}
