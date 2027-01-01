import SwiftUI

extension ConversationListCell {
    /// Lets a row that grows by itself, such as an opened step, say how tall it became.
    static func measured(_ content: AnyView, id: String, changed: @escaping (CGFloat) -> Void) -> AnyView {
        AnyView(
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { changed($0) }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .id(id)
        )
    }
}
