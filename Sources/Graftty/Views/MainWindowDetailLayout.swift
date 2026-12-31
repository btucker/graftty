import GrafttyCommandUI
import SwiftUI

/// Retained for source compatibility with workspace views that still emit it;
/// `MainWindowDetailLayout` no longer subscribes to this preference key.
struct WorkspaceTabRowHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The selected worktree detail keeps the breadcrumb above its content.
struct MainWindowDetailLayout<Header: View, Content: View>: View {
    var headerWash: WorktreeHeaderWash? = nil
    /// Floats at the top of the content, just under the header.
    var notice: AnyView? = nil
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content
    @State private var width: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var topRowTracker = WorktreeHeaderTopRowTracker()

    var body: some View {
        VStack(spacing: 0) {
            header
                .environment(\.worktreeHeaderWashSliceOrigin, .zero)
                .zIndex(1)
                .onGeometryChange(for: CGFloat.self) {
                    WorktreeWashGeometry.quantize($0.size.height)
                } action: { height in
                    headerHeight = height
                    topRowTracker.updateHeaderHeight(height)
                }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.worktreeHeaderTopRowTracker, topRowTracker)
                .contentShape(Rectangle())
                // Keep workspace backgrounds and hit targets below the window header.
                .clipped()
                .overlay(alignment: .top) { notice }
        }
        .onGeometryChange(for: CGFloat.self) {
            WorktreeWashGeometry.quantize($0.size.width)
        } action: { width = $0 }
        .worktreeHeaderWashBand(headerWash.map {
            WorktreeHeaderWashBand(
                wash: $0,
                size: CGSize(width: width, height: headerHeight + topRowTracker.tabRowHeight)
            )
        })
    }
}
