import Testing
@testable import GrafttyCommandUI

struct AskStateMachineTests {
    private func after(_ events: AskEvent..., from phase: AskPhase = .choosing) -> AskPhase {
        events.reduce(into: phase) { $0.handle($1) }
    }

    @Test func aQuestionGoesFromPickToSent() {
        #expect(after(.pick("Merge")) == .picked("Merge"))
        #expect(after(.pick("Merge"), .pick(nil)) == .choosing)
        #expect(after(.pick("Merge"), .send) == .sending)
        #expect(after(.pick("Merge"), .send, .accepted(next: "main")) == .sent(next: "main"))
    }

    @Test func aFailureStaysUntilItIsSentAgain() {
        let failed = AskPhase.failed(attempts: 1, retrySafe: true)
        #expect(after(.send, .failed(attempts: 1, retrySafe: true)) == failed)
        #expect(after(.pick("Not yet"), from: failed) == failed)
        #expect(after(.send, from: failed) == .sending)
    }

    @Test func nothingChangesWhileItSendsOrOnceItIsSent() {
        #expect(after(.pick("Merge"), from: .sending) == .sending)
        #expect(after(.send, from: .sending) == .sending)
        for event in [AskEvent.pick("Merge"), .send, .failed(attempts: 1, retrySafe: true), .fold] {
            #expect(after(event, from: .sent(next: nil)) == .sent(next: nil))
        }
        #expect(after(.accepted(next: nil), from: .choosing) == .choosing)
    }

    @Test func onlyAnAnswerThatWasSentOpensAgain() {
        #expect(after(.reopen("Merge"), from: .sent(next: "main")) == .picked("Merge"))
        #expect(after(.reopen(nil), from: .sent(next: nil)) == .choosing)
        #expect(after(.reopen("Merge"), from: .sending) == .sending)
    }

    @Test(arguments: [AskPhase.choosing, .picked("Merge"), .sending, .failed(attempts: 2, retrySafe: false)])
    func foldingAndOpeningChangeNothingElse(phase: AskPhase) {
        #expect(after(.fold, from: phase) == .folded(phase))
        #expect(after(.fold, .fold, from: phase) == .folded(phase))
        #expect(after(.fold, .unfold, from: phase) == phase)
        #expect(after(.unfold, from: phase) == phase)
    }

    @Test func aSendThatEndsWhileFoldedKeepsItsResult() {
        #expect(after(.fold, .failed(attempts: 1, retrySafe: true), from: .sending) == .folded(.failed(attempts: 1, retrySafe: true)))
        #expect(after(.fold, .accepted(next: "main"), from: .sending) == .sent(next: "main"))
    }
}
