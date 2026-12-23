import SwiftUI

/// The terminal drawer's row of tabs. Give each tab its ID with `id(_:)`.
public struct WorkspaceTabStrip<ID: Hashable, Content: View>: View {
    private let selected: ID?
    private let content: Content

    public init(selected: ID?, @ViewBuilder content: () -> Content) {
        self.selected = selected
        self.content = content()
    }

    public var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) { content }
                .fixedSize(horizontal: false, vertical: true)
                .onChange(of: selected, initial: true) { _, tab in
                    guard let tab else { return }
                    // A tab created by this same update has no position yet.
                    DispatchQueue.main.async { proxy.scrollTo(tab) }
                }
        }
    }
}

public extension View {
    /// A long command must not push the other tabs out of the drawer.
    func workspaceTabLabel() -> some View {
        lineLimit(1).truncationMode(.middle).frame(maxWidth: 220)
    }
}
