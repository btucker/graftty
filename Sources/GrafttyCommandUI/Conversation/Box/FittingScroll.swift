import SwiftUI

/// As tall as its content, which scrolls only past `maximumHeight`.
struct FittingScroll<Content: View>: View {
    let maximumHeight: CGFloat
    var anchor: UnitPoint = .top
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        if height > maximumHeight {
            ScrollView { measured }.defaultScrollAnchor(anchor).frame(height: maximumHeight)
        } else {
            measured
        }
    }

    private var measured: some View {
        content.fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
}
