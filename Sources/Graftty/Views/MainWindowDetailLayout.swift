import GrafttyCommandUI
import SwiftUI

/// The height of the tab row a detail view draws at its top. Only content that
/// renders one reports it, so every other state leaves the default of zero.
struct WorkspaceTabRowHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The selected worktree detail keeps the breadcrumb above its content.
struct MainWindowDetailLayout<Header: View, Content: View>: View {
    var headerWash: WorktreeHeaderWash? = nil
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content
    @State private var width: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var tabRowHeight: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            header
                .zIndex(1)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onPreferenceChange(WorkspaceTabRowHeightKey.self) { tabRowHeight = $0 }
                .contentShape(Rectangle())
                // Keep workspace backgrounds and hit targets below the window header.
                .clipped()
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .worktreeHeaderWashBand(headerWash.map {
            WorktreeHeaderWashBand(wash: $0, size: CGSize(width: width, height: headerHeight + tabRowHeight))
        })
    }
}
