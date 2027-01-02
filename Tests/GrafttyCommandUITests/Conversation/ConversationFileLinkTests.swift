import Foundation
import GrafttyProtocol
import SwiftUI
import Testing
@testable import GrafttyCommandUI

struct ConversationFileLinkTests {
    @Test("""
    @spec CHAT-4.36: When an agent's message links to a file by a path or a file URL, with or without a line, the application shall open that file in the conversation's panel and never through the system.
    """, arguments: [
        ("Sources/App.swift", "Sources/App.swift"), ("App.swift:12", "App.swift"), ("Sources/App.swift:12:3", "Sources/App.swift"),
        ("/w/App.swift#L12", "/w/App.swift"), ("App.swift#L12-L20", "App.swift"), ("file:///w/My%20App.swift#L3", "/w/My App.swift"),
        ("file://localhost/w/a", "/w/a"), ("docs/My%20notes.md", "docs/My notes.md"), ("../a/b", "../a/b"), ("Makefile", "Makefile"),
        ("Makefile#L12", "Makefile"), ("App.swift#L12C3-L20C5", "App.swift"), ("App.swift:12-20", "App.swift"), ("Sources/App.swift:12-20", "Sources/App.swift"),
        ("docs/testing.md#retries", "docs/testing.md"), ("/w/C#/App.cs", "/w/C#/App.cs"), ("docs/a%23b.md", "docs/a#b.md"),
        ("CHANGELOG.md#1.2.0", "CHANGELOG.md"), ("docs/C#", "docs/C#"), ("docs/C#.md", "docs/C#.md"), ("../C#/a.b/Makefile#L3", "../C#/a.b/Makefile"),
    ])
    func findsTheFile(target: String, path: String) throws {
        let link = try #require(ConversationFileLink(target: target))
        #expect(link.path == path)
        let url = try #require(link.url)
        #expect(ConversationFileLink(url: url) == link)
    }

    @Test(arguments: ["https://example.com/a.swift", "http://example.com:80", "javascript:alert(1)", "tel:12345", "localhost:8080", "ssh://host/a", "vscode://file/a:12",
                      "//example.com/a", "file://server/share/a", "#section", "#v1.2", "#/route", "", "a%00b"])
    func otherTargetsAreNoFiles(target: String) { #expect(ConversationFileLink(target: target) == nil) }

    @Test(arguments: [("setup.md", "docs", "docs/setup.md"), ("../README.md", "docs/guide", "docs/README.md"), ("./a.md", "/w/docs", "/w/docs/a.md"),
                      ("../../a.md", "docs", "../a.md"), ("/w/a.md", "docs", "/w/a.md"), ("./a.md", "", "a.md")])
    func aLinkInAFileStartsFromItsFolder(target: String, folder: String, path: String) throws {
        #expect(try #require(ConversationFileLink(target: target)).from(folder).path == path)
    }

    @Test func todaysChatStillShowsPlainText() {
        let blocks = AgentChatMarkdown.blocks("See [the importer](Sources/Importer.swift:12), [a site](https://example.com) and [code](javascript:1).")
        let text = blocks[0].text
        #expect(text.runs.compactMap(\.link).map(\.absoluteString) == ["https://example.com"])
        #expect(text.runs.compactMap { $0[ConversationFileLinkAttribute.self]?.path } == ["Sources/Importer.swift"])
    }

    @Test(arguments: [("Importer.swift", true), ("Sources/Importer.swift:4", true), ("the importer", false), ("Other.swift", false), ("porter.swift", false)])
    func tellsWhenTheWordsNameAnotherFile(words: String, isNamed: Bool) throws {
        #expect(try #require(ConversationFileLink(target: "/w/Sources/Importer.swift")).isNamed(by: words) == isNamed)
    }

    @MainActor @Test func aClickOpensTheFileInThePanel() throws {
        let model = ConversationModel(client: .init(open: { _ in .olderHost }, perform: { _ in .accepted }))
        var opened: [URL] = []
        let open = OpenURLAction.conversationLinks(in: model, otherwise: OpenURLAction { opened.append($0); return .handled })
        open(try #require(ConversationFileLink(target: "/w/My App.swift#L3")?.url))
        #expect(model.panel == .file("/w/My App.swift"))
        #expect(opened.isEmpty)
        let site = try #require(URL(string: "https://example.com"))
        open(site)
        #expect(opened == [site])
        #expect(model.panel == .file("/w/My App.swift"))
    }
}
