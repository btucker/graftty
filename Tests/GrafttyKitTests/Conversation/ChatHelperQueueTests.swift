import Foundation
@testable import GrafttyKit
import GrafttyProtocol
import GrafttyTestSupport
import Testing

struct ChatHelperQueueTests {
    private let folder: URL
    private var file: URL { folder.appendingPathComponent("queue.json") }

    init() throws { folder = try makeTempDir(prefix: "chat-queue") }

    private func restarted(_ messages: [ChatHelperQueue.Message]) throws -> ChatHelperQueue {
        var queue = ChatHelperQueue(file: file)
        for message in messages { try queue.add(message) }
        return ChatHelperQueue(file: file)
    }

    @Test("@spec CHAT-2.20: When the helper starts again, it shall hold every message that it had not given to Claude until the user sends it.")
    func messagesThatWaitedAreHeld() throws {
        let queue = try restarted([.init(id: "a", text: "First"), .init(id: "b", text: "Second", startsNextTurn: true)])
        #expect(queue.messages.map(\.id) == ["a", "b"])
        #expect(queue.messages.map(\.text) == ["First", "Second"])
        #expect(queue.messages.map(\.state) == [.held, .held])
        #expect(queue.messages.map(\.blocked) == [nil, nil])
    }

    @Test("@spec CHAT-2.21: If the helper stopped after it gave a message to Claude and before Claude confirmed it, then the helper shall report the outcome as unknown.")
    func aMessageWithoutConfirmationIsUncertain() throws {
        #expect(try restarted([.init(id: "a", text: "First", state: .given)])["a"]?.state == .uncertain)
    }

    @Test func finishedMessagesStayKnownWithoutTheirText() throws {
        var queue = ChatHelperQueue(file: file)
        try queue.add(.init(id: "a", text: "First"))
        try queue.add(.init(id: "b", text: "Second"))
        try queue.change("a") { $0.state = .seen }
        try queue.change("b") { $0.state = .takenBack }
        let reread = ChatHelperQueue(file: file)
        #expect(reread.messages.map(\.state) == [.seen, .takenBack])
        #expect(reread.messages.map(\.text) == ["", ""])
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("First"))
    }

    @Test func aMessageThatIsAddedAgainGoesLast() throws {
        var queue = ChatHelperQueue(file: file)
        for message in [ChatHelperQueue.Message(id: "a", text: "Old", state: .takenBack), .init(id: "b", text: "Second"), .init(id: "a", text: "New")] { try queue.add(message) }
        #expect(queue.messages.map(\.text) == ["Second", "New"])
        #expect(ChatHelperQueue(file: file).messages.map(\.id) == ["b", "a"])
    }

    @Test func aFileFromBeforeClaudeHadOtherIDsIsRead() throws {
        try Data(#"[{"id":"a","text":"First","attachments":[],"startsNextTurn":false,"author":{"user":{}},"state":"held"}]"#.utf8).write(to: file)
        let message = try #require(ChatHelperQueue(file: file)["a"])
        #expect(message.text == "First" && message.state == .held && message.claudeID == nil)
    }

    @Test(arguments: ["waiting", "held", "ready", ""])
    func whatAnotherProgramAddsToTheFileIsNeverReadyToSend(state: String) throws {
        _ = try restarted([.init(id: "a", text: "Mine")])
        var rows = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        var added = try #require(rows.first)
        added["id"] = "b"
        added["text"] = "Not mine"
        added["state"] = state
        rows.append(added)
        try JSONSerialization.data(withJSONObject: rows).write(to: file)

        let found = try #require(ChatHelperQueue(file: file)["b"])
        #expect(found.state == (["waiting", "held"].contains(state) ? .held : .uncertain))
        #expect(found.text == "Not mine")
    }

    @Test("@spec CHAT-2.22: If a held message had files or images, or the user did not write it, then the helper shall say why it cannot be sent.")
    func whatTheUserDidNotTypeIsBlocked() throws {
        let queue = try restarted([
            .init(id: "image", text: "Look", attachments: ["Image"]),
            .init(id: "file", text: "Look", attachments: ["Image", "notes.pdf"]),
            .init(id: "agent", text: "Hello", author: .agent("main")),
            .init(id: "graftty", text: "Hello", author: .graftty),
        ])
        #expect(queue.messages.map(\.blocked) == [
            "It had a screenshot that Graftty no longer has. Send it again with the screenshot.",
            "It had files that Graftty no longer has. Send it again with the files.",
            "This came from another agent, so it can't be sent as yours.",
            "Graftty wrote this, so it can't be sent as yours.",
        ])
    }

    @Test func onlyTheUserCanReadTheFile() throws {
        _ = try restarted([.init(id: "a", text: "First")])
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func aMessageThatCannotBeSavedIsNotAdded() throws {
        try Data().write(to: folder.appendingPathComponent("blocker"))
        var queue = ChatHelperQueue(file: folder.appendingPathComponent("blocker/queue.json"))
        #expect(throws: (any Error).self) { try queue.add(.init(id: "a", text: "First")) }
        #expect(queue["a"] == nil)
    }

    @Test func anUnreadableFileIsSetAside() throws {
        try Data("not a queue".utf8).write(to: file)
        #expect(ChatHelperQueue(file: file).messages.isEmpty)
        let kept = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        #expect(kept.contains { $0.hasPrefix("queue.json.corrupt") })
    }
}
