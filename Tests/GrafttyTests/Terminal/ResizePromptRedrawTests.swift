import AppKit
import GhosttyKit
@testable import GrafttyKit
import Testing
@testable import Graftty

/// Real libghostty surfaces, because the order between its delayed grid change
/// and the shell's redraw is what these tests check.
@MainActor
@Suite(.serialized)
struct ResizePromptRedrawTests {
    @Test("@spec TERM-11.29: When a pane is shown at a new size while libghostty has yet to apply that size, the application shall leave the PTY resize to libghostty's own report of the change, so the prompt the shell redraws is not then erased.",
          .timeLimit(.minutes(1)), arguments: PaneChange.allCases)
    func shownPaneKeepsItsPrompt(change: PaneChange) async throws {
        let pane = try await PromptPane()
        defer { pane.close() }
        let (width, height) = change.pixels
        ghostty_surface_set_size(pane.surface, width, height)
        pane.backend.resyncVisibleGrid()
        try await pane.settle()
        #expect(pane.text().hasSuffix(PromptPane.prompt), "\(pane.text())")
        #expect(pane.shell.grid == pane.liveGrid)
    }
}

/// From an 800x600 pixel pane.
enum PaneChange: CaseIterable, Sendable {
    case wider, narrower, taller, shorter

    var pixels: (UInt32, UInt32) {
        switch self {
        case .wider: (1600, 600)
        case .narrower: (400, 600)
        case .taller: (800, 1200)
        case .shorter: (800, 300)
        }
    }
}

private struct Grid: Equatable {
    let cols: UInt16
    let rows: UInt16
}

/// Redraws its prompt as zsh does on SIGWINCH: only when the cell size differs
/// from the last one it saw.
private final class PromptShell: HostManagedZmxSession, @unchecked Sendable {
    private let surface: ghostty_surface_t
    private let output = DispatchQueue(label: "prompt-shell")
    private let lock = NSLock()
    private var current: Grid?
    var grid: Grid? { lock.withLock { current } }

    init(surface: ghostty_surface_t) { self.surface = surface }

    func start() throws {}
    func write(_ data: Data) throws {}
    func close() { output.sync {} }

    func resize(cols: UInt16, rows: UInt16) throws {
        let grid = Grid(cols: cols, rows: rows)
        let changed = lock.withLock {
            defer { current = grid }
            return current != nil && current != grid
        }
        if changed { emit("\r\u{1b}[J" + PromptPane.markedPrompt) }
    }

    func emit(_ text: String) {
        output.async { [surface] in
            Array(text.utf8).withUnsafeBufferPointer {
                ghostty_surface_write_buffer(surface, $0.baseAddress!, UInt($0.count))
            }
        }
    }

    func drain() { output.sync {} }
}

@MainActor
private final class PromptPane {
    nonisolated static let prompt = "demo %"
    nonisolated static let markedPrompt = "\u{1b}]133;A;cl=line\u{7}demo % \u{1b}]133;B\u{7}"

    let surface: ghostty_surface_t
    let backend: HostManagedZmxBackend
    let shell: PromptShell
    private let app: GhosttyApp
    private let window: NSWindow

    init() async throws {
        _ = NSApplication.shared
        #expect(ghosttyInitWithoutArguments() == 0)
        app = GhosttyApp(config: GhosttyConfig(loadUserConfig: false)) { _, _ in true }
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let made = LockedShell()
        backend = HostManagedZmxBackend(
            spawnConfiguration: ZmxSpawnConfiguration(
                sessionName: "prompt", argv: ["/usr/bin/true"], env: [:],
                workingDirectory: FileManager.default.temporaryDirectory, shellReadySignalAvailable: false),
            sessionFactory: { surface, _, _ in
                let shell = PromptShell(surface: surface)
                made.shell = shell
                return shell
            })
        var config = ghostty_surface_config_new()
        config.platform_tag = GHOSTTY_PLATFORM_MACOS
        config.platform.macos.nsview = Unmanaged.passUnretained(window.contentView!).toOpaque()
        config.scale_factor = 2
        backend.configure(&config)
        let surface = try #require(ghostty_surface_new(app.app, &config))
        self.surface = surface
        backend.bindSurfaceSync(currentWindowSize: {
            let size = ghostty_surface_size(surface)
            return .init(cols: size.columns, rows: size.rows,
                         xpixel: UInt16(clamping: size.width_px), ypixel: UInt16(clamping: size.height_px))
        }, requestRefresh: {})
        ghostty_surface_set_size(surface, 800, 600)
        try backend.start(surface: surface)
        shell = try #require(made.shell)
        backend.markLayoutSettled()
        try await settle()
        shell.emit("output\r\n" + Self.markedPrompt)
        try await settle()
        try #require(text().hasSuffix(Self.prompt))
    }

    var liveGrid: Grid {
        let size = ghostty_surface_size(surface)
        return Grid(cols: size.columns, rows: size.rows)
    }

    /// Outlasts libghostty's 25 ms resize delay and the backend's 75 ms quiet window.
    func settle() async throws {
        for _ in 0..<30 {
            app.tick()
            try await Task.sleep(for: .milliseconds(10))
        }
        shell.drain()
    }

    func text() -> String {
        var text = ghostty_text_s()
        let screen = ghostty_selection_s(
            top_left: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: .init(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: false)
        guard ghostty_surface_read_text(surface, screen, &text) else { return "" }
        defer { ghostty_surface_free_text(surface, &text) }
        return text.text.map { String(decoding: Data(bytes: $0, count: Int(text.text_len)), as: UTF8.self) }?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func close() {
        backend.close()
        window.orderOut(nil)
        ghostty_surface_free(surface)
        backend.releaseReceiveUserdataAfterSurfaceFree()
        withExtendedLifetime(app) {}
    }
}

private final class LockedShell: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: PromptShell?
    var shell: PromptShell? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
