import AppKit
import GrafttyTestSupport
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite(.serialized)
struct WorktreeListenersMacTests {
    private func window() -> NSWindow {
        let window = UnanimatedTestWindow(contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 300),
                                          styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    private func ask(on window: NSWindow) async throws -> (answer: Task<SheetAlert.Response, Never>, sheet: NSWindow) {
        let question = WorktreeListeners.networkServerQuestion(device: "phone", worktree: "board")
        let answer = Task { await WorktreeListeners.answer(to: question, on: window) }
        for _ in 0..<250 where window.attachedSheet == nil { try await Task.sleep(for: .milliseconds(20)) }
        return (answer, try #require(window.attachedSheet))
    }

    @Test func answersTheQuestion() async throws {
        let window = window()
        defer { window.orderOut(nil) }
        let (answer, sheet) = try await ask(on: window)
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        #expect(await answer.value == .primary)
    }

    @Test func withdrawnQuestionLeavesTheWindow() async throws {
        let window = window()
        defer { window.orderOut(nil) }
        let (answer, sheet) = try await ask(on: window)
        answer.cancel()
        for _ in 0..<250 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(window.attachedSheet == nil)
        if window.attachedSheet != nil { window.endSheet(sheet, returnCode: .cancel) }
        #expect(await answer.value == .cancelled)
    }
}
