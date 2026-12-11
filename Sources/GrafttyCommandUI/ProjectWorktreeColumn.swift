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
                ProjectWorktreeColumnLayout {
                    Color.clear
                        .containerRelativeFrame(.vertical)
                        .allowsHitTesting(false)
                    LazyVStack(alignment: .leading, spacing: 3) {
                        content
                    }
                    .padding(.horizontal, 6)
                    ProjectWorktreeEmptySpace(onDoubleClick: onDoubleClickEmptySpace, menu: emptySpaceMenu)
                }
                #else
                LazyVStack(alignment: .leading, spacing: 3) {
                    content
                }
                .padding(.horizontal, 6)
                #endif
            }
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
/// Places the row stack at `y = 0` and sizes the empty-space hit target strictly
/// to the remaining viewport height below the last row in a single synchronous
/// layout pass, avoiding a `GeometryReader` + `@State rowsHeight` feedback loop.
private struct ProjectWorktreeColumnLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let viewportHeight = subviews[0].sizeThatFits(ProposedViewSize(width: 0, height: nil)).height
        let rowsSize = subviews[1].sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        let width = proposal.width ?? rowsSize.width
        return CGSize(width: width, height: max(viewportHeight, rowsSize.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let viewportHeight = subviews[0].sizeThatFits(ProposedViewSize(width: 0, height: nil)).height
        let rowsHeight = subviews[1].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(width: 0, height: viewportHeight))
        subviews[1].place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
        let emptyHeight = max(0, viewportHeight - rowsHeight)
        subviews[2].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + rowsHeight),
            proposal: ProposedViewSize(width: bounds.width, height: emptyHeight)
        )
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
