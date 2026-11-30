import Foundation
import Testing
@testable import GrafttyProtocol

struct ConversationMapRequestTests {
    @Test("@spec CONTEXT-96: When an iPad or iPhone shows an agent's card, the application shall ask the host where that agent's messages sit in its scrollback, sending only the part of each message the search uses, and the host shall answer with the located rows and the scrollback's length, because a paired device holds only the rows it has loaded.")
    func theHostLocatesWhatThePhoneSends() throws {
        let long = "Please fix the sidebar layout on the phone\nand then " + String(repeating: "explain every step ", count: 200)
        let messages = [ScrollbackMap.Message(eventID: "a", kind: .input, text: long),
                        .init(eventID: "b", kind: .peer, text: "\n  Looking at the sidebar now.")]
        let sent = messages.map(\.forLocating)
        #expect(sent[0].text == "Please fix the sidebar layout on the phone")
        #expect(sent.allSatisfy { $0.text.count <= ScrollbackMap.Message.locatingLength })
        let request = WorktreeManagementRequest.conversationMap(worktreeID: "/repo/w", paneID: "agent", messages: sent)
        #expect(try JSONDecoder().decode(WorktreeManagementRequest.self, from: JSONEncoder().encode(request)) == request)

        let rows = ["filler", "> Please fix the sidebar layout on the phone", "and then explain", "⏺ Looking at the sidebar now.", "more"]
        let full = ScrollbackMap.locate(messages, rows: rows)
        let trimmed = ScrollbackMap.locate(sent, rows: rows)
        #expect(trimmed == full && full.marks.map(\.row) == [1, 3])
        let response = WorktreeManagementResponse.conversationMap(trimmed)
        #expect(try JSONDecoder().decode(WorktreeManagementResponse.self, from: JSONEncoder().encode(response)) == response)
    }

    @Test func aLeadingLineOfOnlyPromptGlyphsIsNotTheLineThePhoneSends() {
        let message = ScrollbackMap.Message(eventID: "a", kind: .input, text: ">\nPlease fix the sidebar layout on the phone")
        let rows = ["filler", "> Please fix the sidebar layout on the phone", "more"]
        let full = ScrollbackMap.locate([message], rows: rows)
        #expect(full.marks.map(\.row) == [1])
        #expect(ScrollbackMap.locate([message.forLocating], rows: rows) == full)
    }
}
