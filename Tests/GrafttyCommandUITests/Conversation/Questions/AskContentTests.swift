import GrafttyProtocol
import Testing
@testable import GrafttyCommandUI

struct AskContentTests {
    private static func content(_ ask: ConversationAsk, actor: ConversationActor = .agent,
                                settings: ConversationSettings = .init()) -> AskContent {
        AskContent(ask, actor: actor, settings: settings, agentName: "Claude")
    }

    private static func question(_ options: [AgentChatQuestion.Option], effects: [String: ConversationEffect] = [:],
                                 multiSelect: Bool = false) -> ConversationAsk {
        .init(kind: .question, questions: [.init(id: "q", text: "Which?", options: options, multiSelect: multiSelect)], effects: effects)
    }

    private static func sample(_ sample: SampleConversation) throws -> AskContent {
        for case .record(let record) in sample.events {
            if case .ask(let ask) = record.body { return content(ask) }
        }
        throw Missing()
    }
    private struct Missing: Error {}

    @Test func aRecommendedLabelShowsAsSuggestedAndKeepsItsExactText() throws {
        let choices = try #require(Self.content(Self.question([
            .init(label: "Merge (Recommended)", description: "Closes the issue"), .init(label: "Wait (recommended)"),
        ])).questions.first).choices
        #expect(choices.map(\.label) == ["Merge (Recommended)", "Wait (recommended)"])
        #expect(choices.map(\.name) == ["Merge", "Wait (recommended)"])
        #expect(choices.map(\.about) == ["Suggested. Closes the issue", nil])
    }

    @Test("""
    @spec CHAT-6.3: When a question arrives, the application shall preselect a choice only if the agent suggested it and declared an effect \
    that is reversible, removes nothing and has no limits.
    """)
    func onlyAHarmlessSuggestionIsPreselected() {
        func preselected(_ label: String, _ effect: ConversationEffect?) -> [String: [String]] {
            Self.content(Self.question([.init(label: label), .init(label: "Other")], effects: effect.map { [label: $0] } ?? [:])).preselection
        }
        let suggested = "Look first (Recommended)"
        #expect(preselected(suggested, .init(isReversible: true)) == ["q": [suggested]])
        #expect(preselected("Look first", .init(isReversible: true)).isEmpty)
        #expect(preselected(suggested, nil).isEmpty)
        #expect(preselected(suggested, .init()).isEmpty)
        #expect(preselected(suggested, .init(isReversible: false)).isEmpty)
        #expect(preselected(suggested, .init(removes: ["build"], isReversible: true)).isEmpty)
        #expect(preselected(suggested, .init(limits: ["Publishes the page"], isReversible: true)).isEmpty)
    }

    @Test(arguments: [SampleConversation.plan, .approval, .question, .deletion])
    func nothingIsPreselectedInTheSamples(sample: SampleConversation) throws {
        #expect(try Self.sample(sample).preselection.isEmpty)
    }

    @Test("""
    @spec CHAT-6.9: While a choice that deletes something is picked, the application shall show what goes, what stays and what was not checked.
    """)
    func aDeletingChoiceNamesWhatGoesAndStays() throws {
        let choice = try #require(Self.sample(.deletion).questions.first?.choices.first)
        #expect(choice.facts == [
            .init(title: "Deletes", lines: ["build-march", "build-april, with notes.txt"]),
            .init(title: "Keeps", lines: ["The current build"]),
            .init(title: "Not checked", lines: ["Whether another program uses build-april"]),
            .init(title: nil, lines: ["This can’t be undone."]),
        ])
    }

    @Test func limitsAreAListOfTheirOwn() throws {
        let choice = try #require(Self.sample(.question).questions.first?.choices.first)
        #expect(choice.facts.contains(.init(title: "Limits", lines: ["Starts the release build"])))
    }

    @Test func aDeletingChoiceSaysWhenNothingWasReportedAsChecked() throws {
        let content = Self.content(Self.question([.init(label: "Delete")], effects: ["Delete": .init(removes: ["build"])]))
        let facts = try #require(content.questions.first?.choices.first).facts
        #expect(facts == [.init(title: "Deletes", lines: ["build"]),
                          .init(title: nil, lines: ["Claude didn’t say what stays.", "Claude didn’t say what it hasn’t checked."])])
    }

    @Test("""
    @spec CHAT-6.21: The application shall offer every mode the agent offers for a plan except bypassPermissions, and shall always offer to ask for changes.
    """)
    func planModesLeaveOutBypass() {
        func names(_ modes: [String]) -> [String] {
            Self.content(.init(kind: .plan, plan: "# Plan", modes: modes), settings: .init(modes: [.init(id: "special", label: "Special")]))
                .questions[0].choices.map(\.name)
        }
        #expect(names(["bypassPermissions", "auto", "acceptEdits", "default"])
            == ["Approve", "Approve and accept edits", "Approve in auto mode", "Ask for changes"])
        #expect(names(["special"]) == ["Approve in Special mode", "Ask for changes"])
        #expect(names([]) == ["Approve", "Ask for changes"])
        #expect(names(["bypassPermissions"]) == ["Approve", "Ask for changes"])
    }

    @Test func aPlanWithoutASafeModeIsApprovedInTheDefaultOne() {
        let content = Self.content(.init(kind: .plan, plan: "# Plan", modes: ["bypassPermissions"]))
        #expect(content.questions[0].choices[0].mode == "default")
        #expect(Self.content(.init(kind: .plan, plan: "# Plan")).questions[0].choices[0].mode == nil)
    }

    @Test func titlesSayWhatIsAsked() throws {
        #expect(try Self.sample(.question).title == "Merge the pull request now?")
        #expect(try Self.sample(.plan).title == "Approve this plan?")
        #expect(try Self.sample(.approval).title == "Run this command?")
        #expect(Self.content(.init(kind: .approval, diff: "+a")).title == "Make this change?")
        #expect(Self.content(.init(kind: .approval, why: "Read a page")).title == "Allow this?")
    }

    @Test func aSubagentsRequestNamesIt() {
        #expect(Self.content(.init(kind: .approval), actor: .subagent(id: "1", name: "Explore")).asker == "Explore")
        #expect(Self.content(.init(kind: .approval)).asker == nil)
    }

    @Test("@spec CHAT-6.24: If an ask cannot be answered in Chat, then the application shall say so and offer the agent's terminal.")
    func someAsksNeedTheTerminal() {
        #expect(Self.content(.init(kind: .plan, answerableInChat: false)).answer == .terminal)
        #expect(Self.content(.init(kind: .unknown("vote"))).answer == .terminal)
        #expect(Self.content(.init(kind: .question)).answer == .terminal)
        #expect(Self.content(.init(kind: .approval)).answer == .buttons)
        #expect(Self.content(Self.question([.init(label: "A")])).answer == .choices)
    }
}
