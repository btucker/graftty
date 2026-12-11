import Foundation
import GrafttyTestSupport
import Testing
@testable import GrafttyKit

struct WorktreeChatChangesTests {
    @Test func includesStagedAndUntrackedFilesBeforeTheFirstCommit() async throws {
        let root = try makeTempDir(prefix: "chat-changes")
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try shellInRepo("git init && touch untracked && echo original > 'with space' && git add 'with space'", at: root) == 0)
        let initial = try await WorktreeChatChanges.read(in: root.path)
        #expect(initial["with space"]?.contains("+original") == true)
        #expect(initial["untracked"] == "")
        #expect(try shellInRepo("git commit -m initial && echo modified > 'with space'", at: root) == 0)
        let changed = try await WorktreeChatChanges.read(in: root.path)
        #expect(changed["with space"]?.contains("-original") == true)
        #expect(changed["with space"]?.contains("+modified") == true)
        let large = String(repeating: "a long line for the bounded diff test\n", count: 1000)
        try Data(large.utf8).write(to: root.appendingPathComponent("with space"))
        let truncated = try await WorktreeChatChanges.read(in: root.path)
        #expect(truncated["with space"]?.contains("+a long line") == true)
        #expect(truncated["with space"]?.contains("Diff truncated") == true)
    }
}
