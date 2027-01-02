import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

@MainActor struct ConversationOfferTests {
    private let model = ConversationModel(client: SampleConversation.ordinary.client())

    @Test("""
    @spec CHAT-8.5: When an agent has something to show in the side panel, the application shall open it once, and shall not replace \
    what the user opened or open again what the user closed.
    """)
    func anOfferNeverReplacesTheUsersChoice() {
        model.panel = .results
        model.offer(.ask("a"))
        #expect(model.panel == .results)
        model.panel = nil
        model.offer(.ask("b"))
        #expect(model.panel == .ask("b"))
        model.panel = nil
        model.offer(.ask("b"))
        #expect(model.panel == nil)
    }

    @Test func aNewOfferTakesThePlaceOfTheOneBefore() {
        model.offer(.plan("a"))
        model.offer(.plan("b"))
        #expect(model.panel == .plan("b"))
    }

    @Test func whatTheUserOpensAgainIsTheirs() {
        model.offer(.plan("a"))
        model.panel = .plan("a")
        model.offer(.plan("b"))
        #expect(model.panel == .plan("a"))
    }

    @Test func aWithdrawnOfferCanComeBack() {
        model.offer(.plan("a"))
        model.withdraw(.plan("a"))
        #expect(model.panel == nil)
        model.offer(.plan("a"))
        #expect(model.panel == .plan("a"))
        model.panel = .results
        model.withdraw(.plan("a"))
        #expect(model.panel == .results)
    }

    @Test func withdrawingDoesNotReopenWhatTheUserClosed() {
        model.offer(.plan("a"))
        model.panel = nil
        model.withdraw(.plan("a"))
        model.offer(.plan("a"))
        #expect(model.panel == nil)
    }
}
