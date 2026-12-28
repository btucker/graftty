import AppKit
import GhosttyKit
import GrafttyProtocol
import GrafttyTestSupport
import IOSurface
import Testing
@testable import Graftty
@testable import GrafttyKit

@MainActor
@Suite(.serialized)
struct BackgroundTerminalDrawingTests {
    @Test("@spec ZMX-6.11: When a fresh zsh session runs its initial command from the first prompt, the application shall mark the start of the command's output for the terminal, so that a later resize keeps the text already drawn, including when a background agent's terminal is first opened on Mac or mobile.",
          .timeLimit(.minutes(1)))
    func firstOpeningDrawsWhatTheAgentAlreadyPrinted() async throws {
        let pane = try BackgroundPane()
        defer { pane.close() }
        #expect(pane.handle.startForBackgroundLaunch())
        try await pane.waitUntil("The agent never printed") { pane.text().contains("agent-row-8") }
        let hidden = pane.handle.queryGridSize()

        let window = FollowerVisibilityWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600),
                                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.orderOut(nil); window.contentView = nil }
        window.orderBack(nil)
        window.contentView = pane.view
        pane.handle.setVisible(true)
        pane.view.layout()
        let shown = pane.handle.queryGridSize()
        #expect(shown.columns > hidden.columns, "The first opening must resize the terminal for this test to mean anything")

        // The rows must reach a frame of the new size, not only the parser.
        try await pane.waitUntil("Existing rows are not drawn") { pane.drawnRows(columns: Int(shown.columns)) >= 8 }
        #expect(pane.text().contains("agent-row-1"))
        #expect(pane.text().contains("agent-row-8"))
    }
}

/// A pane started the way a background worktree starts its agent: through the
/// user's zsh with Graftty's startup files, before its view has a window.
@MainActor
private final class BackgroundPane {
    let handle: SurfaceHandle
    let view: MacFollowerTerminalView
    private let app: GhosttyApp
    private let launcher: ZmxLauncher
    private let sessionName: String
    private var ticker: Task<Void, Never>?

    init() throws {
        _ = NSApplication.shared
        #expect(ghosttyInitWithoutArguments() == 0)
        let app = GhosttyApp(config: GhosttyConfig()) { _, _ in true }
        self.app = app
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let dir = URL(fileURLWithPath: "/private/tmp/first-open-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hooks = dir.appendingPathComponent("hooks")
        _ = try AgentHookInstaller(rootDirectory: hooks, grafttyCLIPath: "/usr/bin/false").install()
        // An agent that does not repaint on resize, so only the terminal can keep its rows.
        let agent = dir.appendingPathComponent("agent")
        try "for i in 1 2 3 4 5 6 7 8; do echo agent-row-$i-WWWWWWWWWWWWWWWW; done; exec cat\n"
            .write(to: agent, atomically: true, encoding: .utf8)
        launcher = ZmxLauncher(executable: root.appendingPathComponent(".deps/zmx/zmx"), zmxDir: dir)
        let spawn = ZmxSpawnConfiguration.make(
            launcher: launcher, paneSessionID: PaneSessionID(), worktreePath: dir.path, socketPath: "/tmp/unused.sock",
            processEnv: ["SHELL": "/bin/zsh", "PATH": "/usr/bin:/bin", "HOME": dir.path], bundleURL: dir,
            ghosttyResourcesDir: try #require(GhosttyRuntimeResources.bundledResourcesDir()).path,
            agentHooksDisabled: false, agentHooksRoot: hooks, initialCommand: "/bin/sh \(agent.path)",
            startupReceipt: dir.appendingPathComponent("accepted"))
        sessionName = spawn.sessionName
        var factory = SurfaceHandleGhosttySurfaceFactory.live
        factory.free = { surface in ghostty_surface_free(surface); withExtendedLifetime(app) {} }
        handle = try #require(SurfaceHandle(
            terminalID: PaneSlotID(), app: app.app, worktreePath: dir.path, socketPath: "/tmp/unused.sock",
            zmxSpawnConfiguration: spawn, surfaceFactory: factory))
        let terminal = try #require(handle.view as? SurfaceNSView)
        view = MacFollowerTerminalView(terminalView: terminal, metrics: { [weak handle] in
            handle?.queryGridSize() ?? ghostty_surface_size_s()
        })
        handle.followerPresentation = view
        ticker = Task { while !Task.isCancelled { app.tick(); try? await Task.sleep(for: .milliseconds(5)) } }
    }

    func text() -> String {
        var text = ghostty_text_s()
        let selection = ghostty_selection_s(
            top_left: .init(tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: .init(tag: GHOSTTY_POINT_SCREEN, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0), rectangle: false)
        guard ghostty_surface_read_text(handle.surface, selection, &text) else { return "" }
        defer { ghostty_surface_free_text(handle.surface, &text) }
        return text.text.map { String(decoding: Data(bytes: $0, count: Int(text.text_len)), as: UTF8.self) } ?? ""
    }

    /// Text rows with drawn glyphs in the frame the layer currently shows, or
    /// none while that frame is still narrower than `columns`.
    func drawnRows(columns: Int) -> Int {
        guard let contents = handle.view.layer?.contents, CFGetTypeID(contents as CFTypeRef) == IOSurfaceGetTypeID() else { return 0 }
        let frame = contents as! IOSurfaceRef
        IOSurfaceLock(frame, .readOnly, nil)
        defer { IOSurfaceUnlock(frame, .readOnly, nil) }
        let stride = IOSurfaceGetBytesPerRow(frame), base = IOSurfaceGetBaseAddress(frame).assumingMemoryBound(to: UInt8.self)
        let width = IOSurfaceGetWidth(frame), height = IOSurfaceGetHeight(frame)
        let grid = handle.queryGridSize()
        guard width >= columns * Int(grid.cell_width_px) else { return 0 }
        let cell = max(1, Int(grid.cell_height_px))
        // The last pixel is background; glyph pixels differ from it.
        let corner = base + (height - 1) * stride + (width - 1) * 4
        return (0..<(height / cell)).filter { row in
            var ink = 0
            for y in (row * cell)..<((row + 1) * cell) {
                for x in 0..<width where abs(Int(base[y * stride + x * 4]) - Int(corner[0])) > 60 { ink += 1 }
            }
            return ink > 100
        }.count
    }

    func waitUntil(_ what: Comment, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            guard ContinuousClock.now < deadline else { Issue.record(what); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func close() {
        handle.disconnectAttachment()
        ticker?.cancel()
        launcher.kill(sessionName: sessionName)
        try? FileManager.default.removeItem(at: launcher.zmxDir)
        withExtendedLifetime(app) {}
    }
}
