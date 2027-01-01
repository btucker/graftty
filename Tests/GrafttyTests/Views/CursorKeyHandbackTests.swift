import AppKit
import GrafttyProtocol
import Testing
import WebKit
@testable import Graftty

@MainActor
@Suite("Cursor key hand-back", .timeLimit(.minutes(1)))
struct CursorKeyHandbackTests {
    @Test("@spec KBD-6.5: While a web page or an editable text field that contains text has keyboard focus in any window, the application shall apply Command and the arrow keys to its cursor instead of moving between worktrees, except that Command+Up and Command+Down shall keep moving between worktrees within 2 seconds of the last step. While a web page has keyboard focus and no text field in it does, the application shall scroll the page to its beginning on Command+Up and to its end on Command+Down.")
    func editableTextKeepsCursorKeys() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "one two"
        let textWindow = hostWindow(textView)
        #expect(textWindow.makeFirstResponder(textView))
        try expectCursorKeys(on: textView, in: textWindow)

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.stringValue = "one two"
        let fieldWindow = hostWindow(field)
        #expect(fieldWindow.makeFirstResponder(field))
        let editor = try #require(fieldWindow.firstResponder as? NSTextView)
        #expect(editor !== textView)
        try expectCursorKeys(on: editor, in: fieldWindow)
    }

    /// Opening a chat focuses its composer, and an empty one has no cursor to move.
    @Test func emptyEditorNavigates() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = hostWindow(textView)
        #expect(window.makeFirstResponder(textView))
        #expect(try navigations(in: window, isStepping: false) == WorktreeArrowCommand.allCases)
    }

    /// A chat can open with a restored draft, which must not stop a held key.
    @Test func editorWithTextGivesUpOnlyPreviousAndNextDuringAStep() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "one two"
        let window = hostWindow(textView)
        #expect(window.makeFirstResponder(textView))
        #expect(try navigations(in: window, isStepping: false).isEmpty)
        #expect(try Set(navigations(in: window, isStepping: true)) == [.previous, .next])
    }

    @Test func webPageGivesUpOnlyPreviousAndNextDuringAStep() throws {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = hostWindow(web)
        #expect(window.makeFirstResponder(web))
        #expect(try navigations(in: window, isStepping: false).isEmpty)
        #expect(try Set(navigations(in: window, isStepping: true)) == [.previous, .next])
    }

    @Test func readOnlyTextDoesNotTakeKeys() {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "one two"
        textView.isEditable = false
        textView.isSelectable = true
        let window = hostWindow(textView)
        #expect(window.makeFirstResponder(textView))
        #expect(!CursorKeyHandback.perform(.back, in: window))
    }

    @Test func webPageTakesKeys() {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = hostWindow(web)
        #expect(window.makeFirstResponder(web))
        #expect(CursorKeyHandback.perform(.back, in: window))
    }

    @Test func viewInsideAWebPageTakesKeys() {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let child = FocusableView(frame: web.bounds)
        web.addSubview(child)
        let window = hostWindow(web)
        #expect(window.makeFirstResponder(child))
        #expect(CursorKeyHandback.perform(.back, in: window))
    }

    @Test("@spec KBD-6.10: While a sheet has keyboard focus, the application shall not move between worktrees when the user presses Command and an arrow key.")
    func sheetKeepsKeysFromTheWindowBehindIt() throws {
        let parent = hostWindow(FocusableView())
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100)), button = FocusableView()
        let sheet = hostWindow(editor)
        sheet.contentView?.addSubview(button)
        parent.beginSheet(sheet)
        defer { parent.endSheet(sheet); parent.orderOut(nil) }
        #expect(sheet.isSheet)
        for isStepping in [false, true] {
            for responder in [button, editor] {
                #expect(sheet.makeFirstResponder(responder))
                #expect(try navigations(in: sheet, isStepping: isStepping).isEmpty)
            }
        }
        // A step in progress is behind the sheet, so the editor gets even those keys.
        editor.string = "one two"
        editor.setSelectedRange(NSRange(location: 3, length: 0))
        #expect(try navigations(in: sheet, isStepping: true).isEmpty)
        #expect(editor.selectedRange().location == 7)
    }

    @Test func cursorKeysReachAFieldInAWebPage() async throws {
        let (web, window) = try await loadPage()
        defer { window.orderOut(nil) }
        _ = try await web.evaluateJavaScript("i.focus(); i.setSelectionRange(3, 3)")

        for (command, caret) in [(WorktreeArrowCommand.back, 0), (.forward, 7), (.previous, 0), (.next, 7)] {
            #expect(CursorKeyHandback.perform(command, in: window))
            try await expect("i.selectionStart", in: web, equals: caret)
        }
        // Moving a field's cursor must not also scroll the page under it.
        for field in ["i", "t", "e"] {
            _ = try await web.evaluateJavaScript("\(field).focus()")
            try await expect("document.activeElement.id", in: web, equals: field)
            #expect(CursorKeyHandback.perform(.next, in: window))
            try await Task.sleep(for: .milliseconds(500))
            #expect(try await web.evaluateJavaScript("window.scrollY") as? Int == 0, "\(field)")
        }
    }

    /// A checkbox is an input too, but has no cursor.
    @Test func upAndDownScrollAWebPageWhoseCheckboxHasFocus() async throws {
        let (web, window) = try await loadPage()
        defer { window.orderOut(nil) }
        _ = try await web.evaluateJavaScript("c.focus()")
        try await expect("document.activeElement.id", in: web, equals: "c")
        #expect(CursorKeyHandback.perform(.next, in: window))
        try await expect("window.scrollY + window.innerHeight >= document.body.scrollHeight", in: web, equals: true)
    }

    @Test func upAndDownScrollAReadOnlyWebPage() async throws {
        let (web, window) = try await loadPage()
        defer { window.orderOut(nil) }

        #expect(CursorKeyHandback.perform(.next, in: window))
        try await expect("window.scrollY + window.innerHeight >= document.body.scrollHeight", in: web, equals: true)
        #expect(CursorKeyHandback.perform(.previous, in: window))
        try await expect("window.scrollY", in: web, equals: 0)
    }

    @Test func otherResponderDoesNotTakeKeys() {
        let view = FocusableView()
        let window = hostWindow(view)
        #expect(window.makeFirstResponder(view))
        #expect(!CursorKeyHandback.perform(.back, in: window))
        #expect(!CursorKeyHandback.perform(.back, in: nil))
    }

    @Test func terminalDoesNotTakeKeys() {
        let terminal = SurfaceNSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let window = hostWindow(terminal)
        #expect(window.makeFirstResponder(terminal))
        #expect(WorktreeArrowCommand.allCases.allSatisfy { !CursorKeyHandback.perform($0, in: window) })
    }

    @Test func onlyAKeyPressGoesToTheFocusedEditor() throws {
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        textView.string = "one two"
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        let window = hostWindow(textView)
        #expect(window.makeFirstResponder(textView))
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        let press = try keyPress()

        var navigations = 0
        CursorKeyHandback.route(.back, triggeredBy: click, in: window, isStepping: false) { _ in navigations += 1 }
        #expect(navigations == 1)
        #expect(textView.selectedRange().location == 7)
        CursorKeyHandback.route(.back, triggeredBy: press, in: window, isStepping: false) { _ in navigations += 1 }
        #expect(navigations == 1)
        #expect(textView.selectedRange().location == 0)
    }

    @Test func onlyAHeldKeyIsARepeat() throws {
        let window = hostWindow(FocusableView())
        let click = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 0
        ))
        var repeats: [Bool] = []
        for event in [click, try keyPress(), try keyPress(isRepeat: true), nil] {
            CursorKeyHandback.route(.next, triggeredBy: event, in: window, isStepping: false) { repeats.append($0) }
        }
        #expect(repeats == [false, false, true, false])
    }

    private func keyPress(isRepeat: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: isRepeat, keyCode: 123
        ))
    }

    /// The commands that navigate when each key is pressed once.
    private func navigations(in window: NSWindow, isStepping: Bool) throws -> [WorktreeArrowCommand] {
        let press = try keyPress()
        return WorktreeArrowCommand.allCases.filter { command in
            var navigated = false
            CursorKeyHandback.route(command, triggeredBy: press, in: window, isStepping: isStepping) { _ in navigated = true }
            return navigated
        }
    }

    private func expectCursorKeys(on textView: NSTextView, in window: NSWindow) throws {
        textView.setSelectedRange(NSRange(location: 7, length: 0))
        for (command, caret) in [(WorktreeArrowCommand.back, 0), (.forward, 7), (.previous, 0), (.next, 7)] {
            #expect(CursorKeyHandback.perform(command, in: window))
            #expect(textView.selectedRange() == NSRange(location: caret, length: 0))
        }
    }

    private func hostWindow(_ view: NSView, as type: NSWindow.Type = NSWindow.self) -> NSWindow {
        _ = NSApplication.shared
        let window = type.init(contentRect: NSRect(x: -5000, y: -5000, width: 400, height: 300),
                               styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    /// A tall page with a text field, a text area, editable text and a checkbox, shown so that WebKit scrolls it.
    private func loadPage() async throws -> (WKWebView, NSWindow) {
        let configuration = WKWebViewConfiguration()
        // As in file previews.
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        let window = hostWindow(web, as: UncoveredWindow.self)
        window.orderFrontRegardless()
        web.loadHTMLString("<input id='i' value='one two'><textarea id='t'>one two</textarea><div id='e' contenteditable>one two</div><input id='c' type='checkbox'><div style='height: 5000px'></div>", baseURL: nil)
        try await expect("document.readyState === 'complete' && !!document.getElementById('i')", in: web, equals: true)
        #expect(window.makeFirstResponder(web))
        return (web, window)
    }

    // WebKit runs scripts and editing commands in another process.
    private func expect<Value: Equatable>(_ script: String, in web: WKWebView, equals expected: Value) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        var value: Value?
        repeat {
            value = try await web.evaluateJavaScript(script) as? Value
            if value == expected { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        try #require(value == expected)
    }

    private final class FocusableView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }
}
