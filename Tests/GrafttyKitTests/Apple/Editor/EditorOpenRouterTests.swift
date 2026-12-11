// Tests/GrafttyKitTests/Editor/EditorOpenRouterTests.swift
import XCTest
@testable import GrafttyKit

final class EditorOpenRouterClassifyTests: XCTestCase {

    /// Bug-reproduction test for the "-50 / paramErr" dialog seen when
    /// cmd-clicking a file path. libghostty hands us a schemeless URL like
    /// `Sources/Foo.swift:42:1`; routing it as a browser URL is what
    /// triggers the dialog. After the router lands, this URL must
    /// classify as `.editorOpen`, never `.browser`.
    func test_schemelessPath_doesNotProduceBrowserDispatch() {
        let result = EditorOpenRouter.classify(
            urlString: "/tmp/exists.txt",
            paneCwd: nil,
            fileExists: { _ in true }
        )
        if case .browser = result {
            XCTFail("Schemeless path must not classify as .browser (this would be the -50 bug)")
        }
    }

    /// @spec EDITOR-1.5: When dispatching a terminal link to a URL handler, the application shall allow only HTTP, HTTPS and mailto schemes.
    func test_httpsURL_classifiesAsBrowser() {
        for link in ["ssh://host", "smb://host", "shortcuts://run", "FILE:///file", "vnc://host", "applescript://host"] {
            XCTAssertEqual(EditorOpenRouter.classify(urlString: link, paneCwd: "/", fileExists: { _ in true }), .invalid)
        }
        let result = EditorOpenRouter.classify(
            urlString: "https://example.com",
            paneCwd: nil,
            fileExists: { _ in false }
        )
        guard case .browser(let url) = result else {
            return XCTFail("expected .browser, got \(result)")
        }
        XCTAssertEqual(url.absoluteString, "https://example.com")
    }

    /// @spec EDITOR-1.15: While a terminal pane is relayed from another host, the application shall allow web and mail links and reject local paths before filesystem access.
    func testRemotePaneAllowsHTTPSButNeverProbesLocalPaths() {
        for link in ["/document", "file:///document", "notes.md:7"] {
            XCTAssertEqual(EditorOpenRouter.classify(urlString: link, paneCwd: "/", allowsLocalFiles: false) { _ in
                XCTFail("Resolved local file for remote pane")
                return true
            }, .invalid)
        }
        for host in ["localhost", ProcessInfo.processInfo.hostName] {
            guard case .editorOpen = EditorOpenRouter.classify(urlString: "file://\(host)/document", paneCwd: nil, fileExists: { _ in true }) else {
                return XCTFail("Expected a local-authority file to reach the editor")
            }
        }
        let url = URL(string: "HTTPS://example.org")!
        XCTAssertEqual(EditorOpenRouter.classify(urlString: url.absoluteString, paneCwd: nil, allowsLocalFiles: false), .browser(url))
    }

    func test_fileScheme_classifiesAsEditor() {
        let result = EditorOpenRouter.classify(
            urlString: "file:///etc/hosts",
            paneCwd: nil,
            fileExists: { $0.path == "/etc/hosts" }
        )
        guard case .editorOpen(let url, let line, let col) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, "/etc/hosts")
        XCTAssertNil(line)
        XCTAssertNil(col)
    }

    func test_absolutePathWithLineCol_capturesLineAndColumn() {
        let result = EditorOpenRouter.classify(
            urlString: "/abs/foo.swift:42:1",
            paneCwd: nil,
            fileExists: { $0.path == "/abs/foo.swift" }
        )
        guard case .editorOpen(let url, let line, let col) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, "/abs/foo.swift")
        XCTAssertEqual(line, 42)
        XCTAssertEqual(col, 1)
    }

    func test_relativePath_resolvesAgainstPaneCwd() {
        let result = EditorOpenRouter.classify(
            urlString: "Sources/Foo.swift:7",
            paneCwd: "/Users/x/proj",
            fileExists: { $0.path == "/Users/x/proj/Sources/Foo.swift" }
        )
        guard case .editorOpen(let url, let line, _) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, "/Users/x/proj/Sources/Foo.swift")
        XCTAssertEqual(line, 7)
    }

    func test_tildePath_expandsToHome() {
        // Build the expected absolute path the same way the router will,
        // so the test isn't sensitive to the test runner's home.
        let home = NSHomeDirectory()
        let expected = "\(home)/notes.md"

        let result = EditorOpenRouter.classify(
            urlString: "~/notes.md",
            paneCwd: nil,
            fileExists: { $0.path == expected }
        )
        guard case .editorOpen(let url, _, _) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, expected)
    }

    func test_literalColonInFilename_prefersExactMatch() {
        // File literally named `weird:42` exists, no `weird` file. Classifier
        // should NOT strip the suffix.
        let result = EditorOpenRouter.classify(
            urlString: "/tmp/weird:42",
            paneCwd: nil,
            fileExists: { $0.path == "/tmp/weird:42" }
        )
        guard case .editorOpen(let url, let line, _) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, "/tmp/weird:42")
        XCTAssertNil(line, "Should not have stripped a literal :42 from a real filename")
    }

    func test_pathWithSuffix_strippedWhenExactDoesNotExist() {
        // No file at /tmp/foo:42, but /tmp/foo exists. Classifier should
        // strip the suffix and return the line number.
        let result = EditorOpenRouter.classify(
            urlString: "/tmp/foo:42",
            paneCwd: nil,
            fileExists: { $0.path == "/tmp/foo" }
        )
        guard case .editorOpen(let url, let line, _) = result else {
            return XCTFail("expected .editorOpen, got \(result)")
        }
        XCTAssertEqual(url.path, "/tmp/foo")
        XCTAssertEqual(line, 42)
    }

    /// @spec EDITOR-1.6: If the cmd-clicked target resolves to a path that does not exist on disk, the application shall emit a system beep and not open anything.
    func test_nonExistentPath_classifiesAsInvalid() {
        let result = EditorOpenRouter.classify(
            urlString: "/no/such/file.txt",
            paneCwd: nil,
            fileExists: { _ in false }
        )
        if case .invalid = result { return }
        XCTFail("expected .invalid, got \(result)")
    }

    func test_emptyString_classifiesAsInvalid() {
        let result = EditorOpenRouter.classify(
            urlString: "",
            paneCwd: nil,
            fileExists: { _ in false }
        )
        if case .invalid = result { return }
        XCTFail("expected .invalid, got \(result)")
    }

    func test_relativePathWithoutPaneCwd_isInvalid() {
        // Without a pane PWD, we can't resolve relative paths — classifier
        // must not silently use process CWD or filesystem root.
        let result = EditorOpenRouter.classify(
            urlString: "src/foo.swift",
            paneCwd: nil,
            fileExists: { _ in true }
        )
        if case .invalid = result { return }
        XCTFail("Relative path with no paneCwd must classify as invalid")
    }
}

/// @spec EDITOR-1.4: If the cmd-clicked target carries a `:line(:col)` suffix, the application shall strip the suffix before resolving the path, and shall pass the line number to known CLI editors using `+<line>`.
final class EditorOpenRouterCliCommandTests: XCTestCase {

    func test_nvim_simplePath() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "nvim",
            path: "/tmp/foo.swift",
            line: nil
        )
        XCTAssertEqual(cmd, "nvim '/tmp/foo.swift'\n")
    }

    func test_nvim_withLine_appendsPlusFlag() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "nvim",
            path: "/tmp/foo.swift",
            line: 42
        )
        XCTAssertEqual(cmd, "nvim '/tmp/foo.swift' +42\n")
    }

    func test_pathWithSpaces_isQuoted() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "vim",
            path: "/tmp/has space/file.txt",
            line: nil
        )
        XCTAssertEqual(cmd, "vim '/tmp/has space/file.txt'\n")
    }

    func test_pathWithSingleQuote_isEscaped() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "nvim",
            path: "/tmp/it's mine.txt",
            line: nil
        )
        XCTAssertEqual(cmd, "nvim '/tmp/it'\\''s mine.txt'\n")
    }

    func test_emacsNoWindow_preservesArgs_andUsesPlusLine() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "emacs -nw",
            path: "/tmp/foo.txt",
            line: 7
        )
        XCTAssertEqual(cmd, "emacs -nw '/tmp/foo.txt' +7\n")
    }

    func test_unknownCli_omitsLineFlag() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "exotic-editor --foo",
            path: "/tmp/foo.txt",
            line: 42
        )
        XCTAssertEqual(cmd, "exotic-editor --foo '/tmp/foo.txt'\n",
                       "Unknown editors should not get +<line> appended (might mean something else)")
    }

    func test_helix_aliasHx_recognized() {
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "hx",
            path: "/tmp/foo.txt",
            line: 12
        )
        XCTAssertEqual(cmd, "hx '/tmp/foo.txt' +12\n")
    }

    func test_columnArgument_isDropped() {
        // Column is captured but intentionally not used in v1.
        // The function signature takes only `line` to make this explicit.
        let cmd = EditorOpenRouter.buildCliCommand(
            editor: "nvim",
            path: "/tmp/foo.txt",
            line: 5
        )
        XCTAssertFalse(cmd.contains(":"), "Column should not appear in CLI command")
    }
}

/// @spec EDITOR-1.1: When the user cmd-clicks a text file path in a terminal pane, the application shall open the file via the configured editor.
final class EditorOpenRouterResolveTests: XCTestCase {

    private let dummyURL = URL(fileURLWithPath: "/tmp/foo.swift")
    private let dummyApp = URL(fileURLWithPath: "/Applications/Cursor.app")

    func test_browserTarget_passesThroughToBrowser() {
        let url = URL(string: "https://x.com")!
        let action = EditorOpenRouter.resolve(
            target: .browser(url),
            editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
        )
        guard case .openInBrowser(let outURL) = action else {
            return XCTFail("expected .openInBrowser, got \(action)")
        }
        XCTAssertEqual(outURL, url)
    }

    func test_invalid_isNoOp() {
        let action = EditorOpenRouter.resolve(
            target: .invalid,
            editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
        )
        if case .noOp = action { return }
        XCTFail("expected .noOp, got \(action)")
    }

    /// @spec EDITOR-1.2: If the configured editor is a known CLI editor, the application shall split the source pane to the right and run the editor in the new pane.
    func test_editorOpen_withCliEditor_buildsPaneCommand() {
        let action = EditorOpenRouter.resolve(
            target: .editorOpen(absolutePath: dummyURL, line: 42, column: nil),
            editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
        )
        guard case .openInPane(let initialInput) = action else {
            return XCTFail("expected .openInPane, got \(action)")
        }
        XCTAssertEqual(initialInput, "nvim '/tmp/foo.swift' +42\n")
    }

    /// @spec EDITOR-1.3: If the configured editor is a GUI app, the application shall dispatch the file to the app via NSWorkspace, without creating a new pane.
    func test_editorOpen_withGuiApp_emitsOpenWithApp() {
        let action = EditorOpenRouter.resolve(
            target: .editorOpen(absolutePath: dummyURL, line: nil, column: nil),
            editor: ResolvedEditor(kind: .app(bundleURL: dummyApp), source: .userPreference)
        )
        guard case .openWithApp(let file, let app) = action else {
            return XCTFail("expected .openWithApp, got \(action)")
        }
        XCTAssertEqual(file, dummyURL)
        XCTAssertEqual(app, dummyApp)
    }

    /// @spec EDITOR-1.9: When a terminal link targets a local binary document, the application shall route the document to its default app and reveal executable or active targets before default-app dispatch.
    func test_binaryFile_usesSystemDefaultApp() throws {
        let cases: [(String, Data)] = [
            ("program", Data([0x7f, 0x45, 0x4c, 0x46, 0, 0xff])),
            ("mislabeled.txt", Data([0xff])),
            ("bom-then-binary.txt", Data([0xEF, 0xBB, 0xBF, 0xFF])),
            ("document.pdf", Data("%PDF-1.7\n1 0 obj\n".utf8)),
        ]
        for (name, contents) in cases {
            try withTemporaryFile(name: name, contents: contents) { file in
                let target = EditorOpenRouter.ClassifiedTarget.editorOpen(
                    absolutePath: file, line: nil, column: nil
                )
                let cliAction = EditorOpenRouter.resolve(
                    target: target,
                    editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
                )
                XCTAssertEqual(cliAction, .openWithDefaultApp(file), name)

                let guiAction = EditorOpenRouter.resolve(
                    target: target,
                    editor: ResolvedEditor(kind: .app(bundleURL: dummyApp), source: .userPreference)
                )
                XCTAssertEqual(guiAction, .openWithDefaultApp(file), name)
                XCTAssertEqual(EditorOpenRouter.resolve(target: target, editor: nil),
                               .openWithDefaultApp(file), name)
            }
        }
    }

    func testExecutableAndScriptAreRevealedWithoutLaunching() throws {
        for name in ["script.command", "run"] {
            try withTemporaryFile(name: name, contents: Data("text".utf8)) { file in
                if name == "run" { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
                XCTAssertEqual(EditorOpenRouter.resolve(target: .editorOpen(absolutePath: file, line: nil, column: nil),
                                                        editor: nil), .revealInFinder(file))
            }
        }
    }

    func testScriptSourceStillOpensInConfiguredEditor() throws {
        try withTemporaryFile(name: "main.py", contents: Data("print(1)".utf8)) { file in
            let editor = ResolvedEditor(kind: .cli(command: "vim"), source: .shellEnv)
            XCTAssertEqual(EditorOpenRouter.resolve(target: .editorOpen(absolutePath: file, line: 2, column: nil), editor: editor),
                           .openInPane(initialInput: EditorOpenRouter.buildCliCommand(editor: "vim", path: file.path, line: 2)))
        }
    }

    func test_utf8TextAtSampleBoundary_stillUsesEditor() throws {
        var contents = Data(repeating: 0x61, count: 8 * 1024 - 1)
        contents.append(contentsOf: [0xC3, 0xA9])
        try withTemporaryFile(name: "notes.txt", contents: contents) { file in
            let action = EditorOpenRouter.resolve(
                target: .editorOpen(absolutePath: file, line: nil, column: nil),
                editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
            )
            XCTAssertEqual(action, .openInPane(initialInput: "nvim '\(file.path)'\n"))
        }
    }

    func test_utf16TextWithByteOrderMark_stillUsesEditor() throws {
        let contents = "hello".data(using: .utf16)!
        try withTemporaryFile(name: "notes.txt", contents: contents) { file in
            let action = EditorOpenRouter.resolve(
                target: .editorOpen(absolutePath: file, line: nil, column: nil),
                editor: ResolvedEditor(kind: .cli(command: "nvim"), source: .shellEnv)
            )
            XCTAssertEqual(action, .openInPane(initialInput: "nvim '\(file.path)'\n"))
        }
    }

    private func withTemporaryFile(
        name: String,
        contents: Data,
        body: (URL) throws -> Void
    ) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(name)
        try contents.write(to: file)
        try body(file)
    }
}
