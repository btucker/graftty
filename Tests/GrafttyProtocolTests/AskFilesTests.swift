import Foundation
import Testing
import GrafttyProtocol

@Suite("@spec CONTEXT-109: When an ask names files, the application shall accept at most four paths of at most 200 characters each and carry them with the question.")
struct AskFilesTests {
    private func ask(files: [String]?) -> WorktreeContextUpdate {
        WorktreeContextUpdate(attention: .init(kind: .ask, question: "Which file first?", files: files))
    }

    @Test func acceptsFourFiles() {
        #expect(ask(files: ["a.swift", "b.swift", "c.swift", "d.swift"]).isValid)
        #expect(ask(files: nil).isValid)
    }

    @Test func rejectsFiveFiles() {
        #expect(!ask(files: ["a", "b", "c", "d", "e"]).isValid)
    }

    @Test func rejectsAnEmptyFileList() {
        #expect(!ask(files: []).isValid)
    }

    @Test func rejectsOverlongOrBlankPaths() {
        #expect(ask(files: [String(repeating: "a", count: 200)]).isValid)
        #expect(!ask(files: [String(repeating: "a", count: 201)]).isValid)
        #expect(!ask(files: ["  "]).isValid)
    }

    @Test func rejectsFilesOnANotice() {
        let notice = WorktreeContextUpdate(attention: .init(kind: .notice, message: "Done.", files: ["a.swift"]))
        #expect(!notice.isValid)
    }

    @Test func mappedRecapCarriesFilesAndDecodesWithout() throws {
        let recap = AttentionRecap(update: ask(files: ["Sources/A.swift", "B.md"]))
        #expect(recap.files == ["Sources/A.swift", "B.md"])
        #expect(recap.isValid)
        let decoded = try JSONDecoder().decode(AttentionRecap.self, from: JSONEncoder().encode(recap))
        #expect(decoded.files == ["Sources/A.swift", "B.md"])
        let bare = AttentionRecap(update: ask(files: nil))
        #expect(bare.files == nil)
    }
}
