import Foundation
import Testing
import GrafttyProtocol

@Suite("@spec CONTEXT-110: When a context update carries revisions, the application shall accept at most three, each with a 1 to 60 character subject and 1 to 200 character now, require was for a revision and forbid it for an extension, and treat a revisions-only update as a change.")
struct ContextRevisionValidationTests {
    private func update(_ revisions: [ContextRevision]) -> WorktreeContextUpdate {
        var update = WorktreeContextUpdate()
        update.revisions = revisions
        return update
    }

    private let revise = ContextRevision(kind: .revise, subject: "Mac drops",
                                         now: "Route through the upload channel", was: "Leave as they are")

    @Test func acceptsAValidRevision() {
        #expect(update([revise]).isValid)
        #expect(update([.init(kind: .extend, subject: "Retries", now: "Retry uploads twice")]).isValid)
    }

    @Test func requiresWasForARevision() {
        #expect(!update([.init(kind: .revise, subject: "Mac drops", now: "Route through upload")]).isValid)
        #expect(!update([.init(kind: .revise, subject: "Mac drops", now: "Route through upload", was: "  ")]).isValid)
    }

    @Test func forbidsWasForAnExtension() {
        #expect(!update([.init(kind: .extend, subject: "Retries", now: "Retry twice", was: "None")]).isValid)
    }

    @Test func acceptsAtMostThree() {
        #expect(update(Array(repeating: revise, count: 3)).isValid)
        #expect(!update(Array(repeating: revise, count: 4)).isValid)
        #expect(!update([]).isValid)
    }

    @Test func limitsSubjectNowAndWasLengths() {
        #expect(update([.init(kind: .extend, subject: String(repeating: "s", count: 60), now: "x")]).isValid)
        #expect(!update([.init(kind: .extend, subject: String(repeating: "s", count: 61), now: "x")]).isValid)
        #expect(!update([.init(kind: .extend, subject: "", now: "x")]).isValid)
        #expect(update([.init(kind: .extend, subject: "s", now: String(repeating: "n", count: 200))]).isValid)
        #expect(!update([.init(kind: .extend, subject: "s", now: String(repeating: "n", count: 201))]).isValid)
        #expect(!update([.init(kind: .revise, subject: "s", now: "n", was: String(repeating: "w", count: 201))]).isValid)
    }

    @Test func aRevisionsOnlyUpdateIsAChange() throws {
        let only = update([revise])
        #expect(only.hasChanges)
        #expect(only.isValid)
        var unchanged = only
        unchanged.unchanged = true
        #expect(!unchanged.isValid)
        let decoded = try JSONDecoder().decode(WorktreeContextUpdate.self, from: Data(
            #"{"revisions":[{"kind":"revise","subject":"Mac drops","now":"Route through the upload channel","was":"Leave as they are"}]}"#.utf8))
        #expect(decoded.revisions == [revise])
        #expect(AttentionRecap(update: only).contextUpdate?.revisions == [revise])
    }
}
