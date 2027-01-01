#if os(macOS)
import AppKit
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

@MainActor
struct ConversationScreenTests {
    private final class Drawn { var slots: Set<String> = [] }

    private func slots(_ sample: SampleConversation, width: CGFloat, panel: ConversationPanelItem? = nil) async -> Set<String> {
        let drawn = Drawn()
        func slot(_ name: String) -> @MainActor (ConversationModel) -> AnyView {
            { _ in drawn.slots.insert(name); return AnyView(Text(name)) }
        }
        let model = ConversationModel(client: sample.client())
        await model.open()
        model.panel = panel
        let screen = ConversationScreen(model: model, slots: .init(list: slot("list"), question: slot("question"), box: slot("box"),
                                                                   panel: slot("panel"), moments: slot("moments")), theme: .fallback)
        let host = NSHostingView(rootView: screen)
        host.frame = NSRect(x: 0, y: 0, width: width, height: 700)
        host.layoutSubtreeIfNeeded()
        return drawn.slots
    }

    @Test func aQuestionTakesThePlaceOfTheMessageBox() async {
        #expect(await slots(.ordinary, width: 900) == ["moments", "list", "box"])
        #expect(await slots(.question, width: 900) == ["moments", "list", "question"])
    }

    @Test func thePanelSitsBesideTheConversationWhenThereIsRoom() async {
        #expect(await slots(.ordinary, width: 860, panel: .results).contains("panel"))
    }
}
#endif
