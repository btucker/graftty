import Observation
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Uses the project rail's margins without native List disclosure-column padding.
public struct ProjectWorktreeColumn<Content: View, Header: View>: View {
    private let content: Content
    private let header: Header
    private let onDoubleClickEmptySpace: () -> Void
    #if os(macOS)
    private var emptySpaceMenu: (() -> NSMenu)?
    @State private var emptySpaceMetrics = ColumnEmptySpaceMetrics()
    #endif

    public init(onDoubleClickEmptySpace: @escaping () -> Void = {},
                @ViewBuilder header: () -> Header, @ViewBuilder content: () -> Content) {
        self.onDoubleClickEmptySpace = onDoubleClickEmptySpace
        self.content = content()
        self.header = header()
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                #if os(macOS)
                // PERF-1.81: Keep LazyVStack inside a built-in VStack (not a custom
                // Layout measuring height: nil) so SwiftUI virtualizes off-screen rows.
                // Empty-space height lives in an isolated @Observable leaf so scrolling
                // an overflowing list (where emptyHeight stays 0) never invalidates
                // ProjectWorktreeColumn or its row stack.
                VStack(spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        content
                    }
                    .padding(.horizontal, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        emptySpaceMetrics.updateRowsHeight($0)
                    }
                    ProjectWorktreeEmptySpaceSlot(
                        metrics: emptySpaceMetrics,
                        onDoubleClick: onDoubleClickEmptySpace,
                        menu: emptySpaceMenu
                    )
                }
                #else
                LazyVStack(alignment: .leading, spacing: 3) {
                    content
                }
                .padding(.horizontal, 6)
                #endif
            }
            #if os(macOS)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                emptySpaceMetrics.updateViewportHeight($0)
            }
            #endif
        }
    }
}

#if os(macOS)
extension ProjectWorktreeColumn {
    /// Menu shown on right-click below the last row (LAYOUT-2.95).
    public func emptySpaceMenu(_ build: @escaping () -> NSMenu) -> Self {
        var copy = self
        copy.emptySpaceMenu = build
        return copy
    }
}
#endif

extension ProjectWorktreeColumn where Header == EmptyView {
    public init(onDoubleClickEmptySpace: @escaping () -> Void = {}, @ViewBuilder content: () -> Content) {
        self.init(onDoubleClickEmptySpace: onDoubleClickEmptySpace, header: { EmptyView() }, content: content)
    }
}

#if os(macOS)
/// Tracks only the clamped empty-space height below the row stack so height
/// estimate refinements while scrolling an overflowing list never publish an
/// observable change (PERF-1.81).
@Observable
@MainActor
private final class ColumnEmptySpaceMetrics {
    @ObservationIgnored private var viewportHeight: CGFloat = 0
    @ObservationIgnored private var rowsHeight: CGFloat = 0
    @ObservationIgnored private var hasMeasuredRows = false
    private(set) var emptyHeight: CGFloat = 0

    func updateViewportHeight(_ height: CGFloat) {
        guard viewportHeight != height else { return }
        viewportHeight = height
        recompute()
    }

    func updateRowsHeight(_ height: CGFloat) {
        guard !hasMeasuredRows || rowsHeight != height else { return }
        hasMeasuredRows = true
        rowsHeight = height
        recompute()
    }

    private func recompute() {
        guard hasMeasuredRows else { return }
        let next = max(0, (viewportHeight - rowsHeight).rounded(.down))
        if next != emptyHeight {
            emptyHeight = next
        }
    }
}

private struct ProjectWorktreeEmptySpaceSlot: View {
    let metrics: ColumnEmptySpaceMetrics
    let onDoubleClick: () -> Void
    let menu: (() -> NSMenu)?

    var body: some View {
        ProjectWorktreeEmptySpace(onDoubleClick: onDoubleClick, menu: menu)
            .frame(maxWidth: .infinity)
            .frame(height: metrics.emptyHeight)
    }
}

private struct ProjectWorktreeEmptySpace: NSViewRepresentable {
    let onDoubleClick: () -> Void
    let menu: (() -> NSMenu)?

    func makeNSView(context: Context) -> ProjectWorktreeEmptySpaceView {
        let view = ProjectWorktreeEmptySpaceView()
        view.onDoubleClick = onDoubleClick
        view.menuBuilder = menu
        return view
    }

    func updateNSView(_ view: ProjectWorktreeEmptySpaceView, context: Context) {
        view.onDoubleClick = onDoubleClick
        view.menuBuilder = menu
    }
}

final class ProjectWorktreeEmptySpaceView: NSView {
    var onDoubleClick: (() -> Void)?
    var menuBuilder: (() -> NSMenu)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let menu = menuBuilder?(), !menu.items.isEmpty else { return nil }
        return menu
    }
}
#endif
