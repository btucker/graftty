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
        let race = Race()
        // Loops that never suspend would keep other tasks from running.
        let (ended, end) = AsyncStream<Void>.makeStream()
        Thread.detachNewThread {
            for _ in 0..<40_000 where !race.isOver { _ = try? ExclusiveFileLock(url: url, wait: false) }
            race.finish()
            end.yield()
        }
        for _ in 0..<3 {
            Thread.detachNewThread {
                for _ in 0..<200_000 where !race.isOver {
                    let other = open("/dev/null", O_RDONLY | O_CLOEXEC)
                    guard other >= 0 else { continue }
                    usleep(20)
                    if close(other) != 0 { race.finish(lostFile: true) }
                }
                end.yield()
            }
        }
        var threads = ended.makeAsyncIterator()
        for _ in 0..<4 { await threads.next() }
        withExtendedLifetime(held) {}
        #expect(!race.lostFile)
    }
}

private final class Race: @unchecked Sendable {
    private let lock = NSLock()
    private var over = false, lost = false

    var isOver: Bool { lock.withLock { over } }
    var lostFile: Bool { lock.withLock { lost } }

    func finish(lostFile: Bool = false) {
        lock.withLock {
            over = true
            lost = lost || lostFile
        }
    }
}
