import Foundation
@testable import GhosttyTerminal

/// Points ``TerminalFileStaging/directory`` at a test's own folder for the
/// length of `body`, one test at a time. The directory is process-wide and
/// tests in different suites run in parallel: a test that restored its
/// saved value while another was mid-drop sent that drop's file to the
/// default folder.
@MainActor
enum StagingDirectoryOverride {
    private static var busy = false
    private static var waiters: [CheckedContinuation<Void, Never>] = []

    static func with<T>(_ directory: URL, _ body: () async throws -> T) async rethrows -> T {
        while busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        let previous = TerminalFileStaging.directory
        TerminalFileStaging.directory = directory
        defer {
            TerminalFileStaging.directory = previous
            busy = false
            if !waiters.isEmpty { waiters.removeFirst().resume() }
        }
        return try await body()
    }
}
