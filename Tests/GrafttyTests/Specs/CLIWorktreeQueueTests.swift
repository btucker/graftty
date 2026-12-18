import ArgumentParser
import Foundation
import Testing
import GrafttyKit
import GrafttyProtocol
@testable import GrafttyCLI

struct CLIWorktreeQueueTests {
    @Test func scheduleAndReport() throws {
        let schedule = try WorktreeBlocked.parse([".", "--until", "PR #482 merges", "--every", "15m", "--checked", "Open"])
        #expect(try schedule.action() == .block(reason: "PR #482 merges", interval: 900, checked: "Open"))
        let id = UUID()
        let check = try WorktreeBlocked.parse(["--id", id.uuidString, "--check-failed", "Offline"])
        #expect(try check.action() == .checked(id: id, result: "Offline", failed: true))
        let read = try WorktreeBlocked.parse(["--status"])
        #expect(try read.action() == nil)
        let resume = try WorktreeUnblocked.parse([".", "--id", id.uuidString])
        #expect(resume.id == id.uuidString)
    }

    @Test(arguments: [["--every", "1h"], ["--until", "Review", "--every", "0m"], ["--checked", "Open"],
                      ["--status", "--until", "Merge"], ["--id", "bad", "--checked", "Open"]])
    func rejectsInvalidInputs(_ arguments: [String]) throws {
        let command = try WorktreeBlocked.parse(arguments)
        #expect(throws: (any Error).self) { _ = try command.action() }
    }
}
