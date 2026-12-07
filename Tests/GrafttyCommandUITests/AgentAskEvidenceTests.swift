import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyCommandUI

/// 2026-12-06 14:14 UTC.
private let askedAt = Date(timeIntervalSince1970: 1_796_566_440)

@MainActor
@Suite("@spec CONTEXT-112: While an agent asks with files, its card and the full question view of the iPhone request banner shall list the file names beneath the question, and show the launch source words only when they were verified.")
struct AgentAskEvidenceTests {
    private static let posix = Locale(identifier: "en_US_POSIX")
    private static let utc = TimeZone(identifier: "UTC")!
    private static let inputAt = askedAt

    private func source(words: String? = "Split the parser out first.", truncated: Bool? = nil,
                        proposal: String? = nil, inputAt: Date? = askedAt) -> AgentLaunchSource {
        AgentLaunchSource(launcherName: "lead", launcherWorktreePath: "/wt", launcherWorktreeName: "wt",
                          launchedAt: askedAt.addingTimeInterval(30), inputID: words == nil ? nil : UUID(),
                          inputAt: words == nil ? nil : inputAt, words: words, wordsTruncated: truncated,
                          answeredProposal: proposal)
    }

    private func quote(_ source: AgentLaunchSource?) -> AgentAskEvidence.Quote? {
        AgentAskEvidence.quote(source, now: Self.inputAt.addingTimeInterval(600), locale: Self.posix, timeZone: Self.utc)
    }

    @Test func fileNamesAreLastPathComponentsKeepingTheFullPath() {
        let files = AgentAskEvidence.fileNames(["Sources/App/Parser.swift", "README.md", "docs/specs/"])
        #expect(files.map(\.name) == ["Parser.swift", "README.md", "specs"])
        #expect(files.map(\.path) == ["Sources/App/Parser.swift", "README.md", "docs/specs/"])
        #expect(AgentAskEvidence.fileNames([]).isEmpty)
        #expect(AgentAskEvidence.fileLine(["a/One.swift", "b/Two.swift"]) == "One.swift\u{00A0}· Two.swift")
    }

    @Test func noQuoteWithoutVerifiedWords() {
        #expect(quote(nil) == nil)
        #expect(quote(source(words: nil)) == nil)
    }

    @Test func attributionNamesTheLauncherAndTheTimeOfTheWords() throws {
        let quote = try #require(quote(source()))
        #expect(quote.attribution == "You, to lead · 2:14 PM")
        #expect(quote.launcher == "lead" && quote.time == "2:14 PM")
        #expect(quote.words == "Split the parser out first.")
        #expect(quote.proposal == nil)
    }

    @Test func aProposalIsCarriedBesideAShortReply() throws {
        let quote = try #require(quote(source(words: "Yes, do that.", proposal: "Shall I split the parser into its own module?")))
        #expect(quote.proposal == "Shall I split the parser into its own module?")
        #expect(quote.words == "Yes, do that.")
    }

    @Test func truncatedWordsEndWithAnEllipsis() throws {
        #expect(try #require(quote(source(words: "Split the parser", truncated: true))).words == "Split the parser…")
        #expect(try #require(quote(source(words: "Split the parser…", truncated: true))).words == "Split the parser…")
    }

    @Test func wordsFromAnotherDayNameTheDay() throws {
        let quote = AgentAskEvidence.quote(source(), now: Self.inputAt.addingTimeInterval(2 * 86400),
                                           locale: Self.posix, timeZone: Self.utc)
        #expect(try #require(quote).attribution == "You, to lead · Dec 6, 2:14 PM")
    }

    @Test func withoutWordsTheLauncherIsNamed() {
        #expect(AgentAskEvidence.startedBy(source(words: nil)) == "Started by lead")
        #expect(AgentAskEvidence.startedBy(source()) == nil)
        #expect(AgentAskEvidence.startedBy(nil) == nil)
    }

    @Test func theAskingAgentIsTheOneInTheQuestionsPane() {
        let asks = PaneLayoutNode.leaf(sessionName: "review", title: "review", attentionText: "Ship now?", isBusy: false, attentionSource: .agentStop)
        let quiet = PaneLayoutNode.leaf(sessionName: "lead", title: "lead", attentionText: nil, isBusy: false, attentionSource: nil)
        var review = AgentSessionInfo(id: "review", name: "review", provider: "codex", status: "running", sessionName: "review")
        let launch = source()
        review.launchSource = launch
        let lead = AgentSessionInfo(id: "lead", name: "lead", provider: "codex", status: "running", sessionName: "lead")
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil,
            layout: .split(direction: .horizontal, ratio: 0.5, left: quiet, right: asks), agents: [lead, review])
        let context = SidebarWorktreeContext(worktree: row)
        #expect(context.questionPaneID == "review")
        #expect(AgentAskEvidence.launchSource(context: context, session: "review") == launch)
        #expect(AgentAskEvidence.launchSource(context: context, session: "lead") == nil)
        #expect(AgentAskEvidence.launchSource(context: context, session: nil) == nil)
    }

    @Test func noWordsWhenTwoAgentsShareTheAskingPane() {
        let asks = PaneLayoutNode.leaf(sessionName: "review", title: "review", attentionText: "Ship now?", isBusy: false, attentionSource: .agentStop)
        var first = AgentSessionInfo(id: "a", name: "a", provider: "codex", status: "running", sessionName: "review")
        first.launchSource = source()
        var second = AgentSessionInfo(id: "b", name: "b", provider: "codex", status: "running", sessionName: "review")
        second.launchSource = source(words: "Something else entirely.")
        let row = WorktreePanes(path: "/wt", displayName: "wt", repoDisplayName: "Project", displayBranch: "wt",
            state: .running, isMainCheckout: false, prBadge: nil, stats: nil, attentionText: nil, layout: asks, agents: [first, second])
        let context = SidebarWorktreeContext(worktree: row)
        #expect(context.questionPaneID == "review")
        #expect(AgentAskEvidence.launchSource(context: context, session: "review") == nil)
        #expect(AgentAskEvidenceView(files: [], source: AgentAskEvidence.launchSource(context: context, session: "review"),
                                     secondary: .secondary) == nil)
    }
}
