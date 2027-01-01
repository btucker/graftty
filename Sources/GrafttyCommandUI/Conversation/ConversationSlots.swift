import SwiftUI

/// The parts of the screen. Each is built on its own and put in here.
@MainActor
public struct ConversationSlots {
    public typealias Slot = @MainActor (ConversationModel) -> AnyView

    public var list: Slot
    public var question: Slot
    public var box: Slot
    public var panel: Slot
    public var moments: Slot

    public init(list: @escaping Slot = empty, question: @escaping Slot = empty, box: @escaping Slot = empty,
                panel: @escaping Slot = empty, moments: @escaping Slot = empty) {
        self.list = list
        self.question = question
        self.box = box
        self.panel = panel
        self.moments = moments
    }

    public nonisolated static let empty: Slot = { _ in AnyView(EmptyView()) }
}
