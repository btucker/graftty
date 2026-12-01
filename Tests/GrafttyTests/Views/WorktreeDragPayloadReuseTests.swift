import AppKit
import Foundation
import Testing
@testable import Graftty

@MainActor
struct WorktreeDragPayloadReuseTests {
    @Test("@spec PERF-1.32: When a sidebar row is laid out again with an unchanged drag payload, the application shall reuse the row's encoded pasteboard data instead of encoding it again.")
    func unchangedPayloadKeepsItsWriter() throws {
        let view = WorktreeDragSourceView()
        let move = TransferableWorktreeMove(repoID: UUID(), worktreeID: UUID())
        view.payload = move
        let first = try #require(view.pasteboardWriter as? WorktreeDragPasteboardWriter)
        view.payload = move
        #expect(view.pasteboardWriter as? WorktreeDragPasteboardWriter === first)

        view.payload = TransferableWorktreeMove(repoID: UUID(), worktreeID: UUID())
        #expect(view.pasteboardWriter as? WorktreeDragPasteboardWriter !== first)
        view.payload = nil
        #expect(view.pasteboardWriter == nil)
    }
}
