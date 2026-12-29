import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

private func skill(_ provider: String, document: String = "SKILL.md") throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: root.appendingPathComponent(
        "Sources/GrafttyKit/AgentPlugins/\(provider)/plugins/graftty/skills/graftty/\(document)"), encoding: .utf8)
}

@Suite("@spec AGENT-3.41: When the application renders context-update guidance, it shall request sparse updates with a summary in one plain sentence, short history headlines, and asks with background and brief costs, show structured options for decisions including yes/no questions, and reserve text-only replies for open-ended questions within the existing per-turn guidance limit.")
struct AskCatchUpGuidanceTests {
    @Test func hookGuidanceUsesSparseAttention() {
        let guidance = TeamHookRenderer.recapGuidance
        #expect(guidance.contains("`options`"))
        #expect(guidance.contains("`background`"))
        #expect(guidance.contains("one plain sentence"))
        #expect(guidance.contains("changed groups only"))
        #expect(guidance.contains("unchanged"))
        #expect(guidance.contains("attention.kind"))
        #expect(!guidance.contains("`catchUp`"))
        #expect(!guidance.contains("Explain more"))
        // The per-turn text must not grow (1269 characters before options existed).
        #expect(guidance.count <= 1269)
    }

    @Test func hookShowsUsableOptionsForDecisions() throws {
        let guidance = TeamHookRenderer.recapGuidance
        #expect(guidance.contains("yes/no"))
        #expect(guidance.contains("open-ended"))
        let example = try #require(guidance.split(separator: "`").first { $0.hasPrefix("[{") })
        let options = try JSONDecoder().decode([AttentionRecap.Option].self, from: Data(example.utf8))
        let update = WorktreeContextUpdate(attention: .init(kind: .ask, question: "Proceed?", options: options))
        #expect(update.isValid)
        #expect(options.contains { $0.suggested == true })
    }

    @Test func skillsIllustrateWhyTheAgentNeedsInput() throws {
        for provider in ["claude", "codex"] {
            #expect(try skill(provider).contains("](references/illustrations.md)"), "SKILL.md must link the illustration guidance")
            let text = try skill(provider, document: "references/illustrations.md")
            let line = try #require(text.components(separatedBy: "\n").first { $0.contains("\"illustration\":") })
            let example = try JSONDecoder().decode(WorktreeContextUpdate.self, from: Data(line.utf8))
            #expect(example.isValid)
            #expect(example.attention?.options?.count == 2)
            #expect(example.attention?.illustration != nil)
            #expect(text.contains("why you need a decision"))
            #expect(text.contains("own words"))
        }
    }

    @Test func skillsTeachOptionsAndBrevity() throws {
        for provider in ["claude", "codex"] {
            let text = try skill(provider)
            #expect(text.components(separatedBy: "## Explicit attention").count == 2, "The attention guidance appears once")
            #expect(!text.contains("- Optional `catchUp`"), "The old top-level field is no longer taught")
            #expect(text.contains("\"options\":["), "The example shows the field")
            #expect(text.contains("\"attention\":{\"kind\":\"ask\""))
            #expect(text.contains("\"background\":"))
            #expect(text.contains("few words of cost"))
            #expect(text.contains("attention.options"))
            #expect(text.contains("yes/no"))
            #expect(text.contains("open-ended"))
            #expect(text.contains("one plain sentence"))
            #expect(text.contains("about 60 characters"))
            #expect(!text.contains("Explain more"))
        }
    }
}

/// CONTEXT-109 accepts files on an ask; agents only send them when the skill teaches the field.
@Suite("The graftty skill teaches agents to name files on an ask")
struct AskFilesSkillGuidanceTests {
    @Test func skillsTeachAskFiles() throws {
        for provider in ["claude", "codex"] {
            let text = try skill(provider)
            let attention = try #require(text.components(separatedBy: "## Explicit attention").last)
            #expect(attention.contains("`files`"), "The ask guidance names the field")
            #expect(attention.contains("four"), "The guidance states the path limit")
            #expect(attention.contains("200 characters"))
            #expect(attention.contains("\"files\":[\""), "The ask example shows the field")
        }
    }
}
