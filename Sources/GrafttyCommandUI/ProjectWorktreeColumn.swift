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
    @State private var viewportSize: CGSize = .zero
    @State private var scrollerStyle = NSScroller.preferredScrollerStyle

    // With legacy scrollers the document can switch widths as LazyVStack
    // revises its height across the overflow boundary. Reserve that gutter
    // even for short lists to give the rows a stable width (PERF-1.100).
    private var rowWidth: CGFloat? {
        guard scrollerStyle == .legacy, viewportSize.width > 0 else { return nil }
        let gutter = NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
        return max(0, viewportSize.width - gutter)
    }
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
                LazyVStack(alignment: .leading, spacing: 3) {
                    content
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: rowWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                // The background follows the lazy stack but cannot affect its size.
                // Only the viewport determines the minimum document height.
                .background {
                    GeometryReader { rows in
                        ProjectWorktreeEmptySpace(onDoubleClick: onDoubleClickEmptySpace, menu: emptySpaceMenu)
                            .frame(maxWidth: .infinity)
                            .frame(height: max(0, viewportSize.height - rows.size.height))
                            .offset(y: rows.size.height)
                    }
                }
                .frame(minHeight: viewportSize.height, alignment: .top)
                #else
                LazyVStack(alignment: .leading, spacing: 3) {
                    content
                }
                .padding(.horizontal, 6)
                #endif
            }
            #if os(macOS)
            .onGeometryChange(for: CGSize.self) { $0.size } action: {
                viewportSize = $0
            }
            .onReceive(NotificationCenter.default.publisher(for: NSScroller.preferredScrollerStyleDidChangeNotification)) { _ in
                scrollerStyle = NSScroller.preferredScrollerStyle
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
extension ProjectWorktreeColumn where Header == EmptyView {
    // A window can use a different scroller style from the system preference.
    init(initialScrollerStyle: NSScroller.Style, @ViewBuilder content: () -> Content) {
        self.init(content: content)
        _scrollerStyle = State(initialValue: initialScrollerStyle)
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
