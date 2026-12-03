import Foundation
import GrafttyProtocol
import Testing
@testable import Graftty

@Suite("Pairing request queue")
@MainActor
struct PairingRequestQueueTests {
    /// A sleep the test releases by hand, so no test waits on real time.
    private final class ManualSleep: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [CheckedContinuation<Void, Error>] = []
        var count: Int { lock.withLock { waiters.count } }
        /// `sleep` as a closure: a method reference is not `@Sendable`, which newer compilers report.
        var function: @Sendable (Duration) async throws -> Void { { try await self.sleep($0) } }
        func sleep(_ duration: Duration) async throws {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in lock.withLock { waiters.append(continuation) } }
            } onCancel: { self.fireAll(throwing: CancellationError()) }
        }
        func fireAll(throwing error: Error? = nil) {
            let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in defer { waiters = [] }; return waiters }
            for waiter in pending { if let error { waiter.resume(throwing: error) } else { waiter.resume() } }
        }
    }

    private static func request(_ name: String = "Phone") -> PairingRequest {
        PairingRequest(id: UUID(), deviceID: RemoteDeviceID(value: name), displayName: name, kind: .iphone,
                       publicKey: try! RemoteIdentityPublicKey(rawRepresentation: Data(repeating: 2, count: 32)),
                       origin: .invite, code: "471926")
    }

    private static func visible() -> PairingVisibility {
        let visibility = PairingVisibility()
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        return visibility
    }

    private static func settle() async { for _ in 0..<20 { await Task.yield() } }

    @Test func acceptAndDeclineAnswerTheShownRequest() async {
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .zero, sleep: ManualSleep().function)
        let first = Self.request("First"), second = Self.request("Second")
        async let a = queue.submit(first)
        // Two child tasks start in no fixed order; this test needs First shown first.
        while queue.current == nil { await Task.yield() }
        async let b = queue.submit(second)
        await Self.settle()
        #expect(queue.current == first)
        queue.accept(first.id)
        #expect(queue.current == second)
        queue.decline(second.id)
        #expect(queue.current == nil)
        #expect(await a == .accepted)
        #expect(await b == .declined)
    }

    @Test("@spec REMOTE-34.6: While a pairing request is shown, the application shall hold at most four more waiting requests and shall refuse any beyond that.")
    func holdsOneShownAndFourWaiting() async {
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .zero, sleep: ManualSleep().function)
        let requests = (0..<5).map { Self.request("Device \($0)") }
        let waiting = requests.map { request in Task { await queue.submit(request) } }
        await Self.settle()
        #expect(queue.current == requests[0])
        #expect(await queue.submit(Self.request("Sixth")) == .unavailable)
        for request in requests { queue.decline(request.id) }
        for task in waiting { #expect(await task.value == .declined) }
    }

    @Test func aHiddenPaneRefusesAndClearsEveryRequest() async {
        let visibility = Self.visible()
        let queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero, sleep: ManualSleep().function)
        let first = Self.request("First"), second = Self.request("Second")
        async let a = queue.submit(first)
        async let b = queue.submit(second)
        await Self.settle()
        visibility.update(paneShown: false)
        #expect(queue.current == nil)
        #expect(await a == .unavailable)
        #expect(await b == .unavailable)
        #expect(await queue.submit(Self.request("Later")) == .unavailable)
    }

    @Test func anUnansweredRequestExpiresAndTheNextIsShown() async {
        let sleep = ManualSleep()
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .zero, sleep: sleep.function)
        let first = Self.request("First")
        async let a = queue.submit(first)
        await Self.settle()
        #expect(sleep.count == 1)
        sleep.fireAll()
        #expect(await a == .expired)
        #expect(queue.current == nil)
    }

    @Test func withdrawingARequestRemovesIt() async {
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .zero, sleep: ManualSleep().function)
        let first = Self.request("First")
        async let a = queue.submit(first)
        await Self.settle()
        queue.withdraw(first.id)
        #expect(await a == .unavailable)
        #expect(queue.current == nil)
        // Answering a request that is gone does nothing.
        queue.accept(first.id)
        #expect(queue.current == nil)
    }

    @Test("@spec REMOTE-34.14: When a pairing request appears, the application shall ignore Accept for a moment, and shall accept only the request that is shown.")
    func acceptWorksOnlyForTheShownRequestAfterADelay() async {
        final class Clock { var now = ContinuousClock.now }
        let clock = Clock()
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .seconds(1), now: { clock.now },
                                        sleep: ManualSleep().function)
        let first = Self.request("First"), second = Self.request("Second")
        let a = Task { await queue.submit(first) }
        await Self.settle()
        let b = Task { await queue.submit(second) }
        await Self.settle()
        // Too soon, and never for a request that is only waiting.
        queue.accept(first.id)
        queue.accept(second.id)
        #expect(queue.current == first)
        #expect(!queue.canAccept(first.id))
        clock.now += .seconds(1)
        #expect(queue.canAccept(first.id))
        queue.accept(first.id)
        #expect(await a.value == .accepted)
        // A second click in the same place does not accept the request that replaced it.
        queue.accept(second.id)
        #expect(queue.current == second)
        clock.now += .seconds(1)
        queue.accept(second.id)
        #expect(await b.value == .accepted)
    }

    @Test func theAcceptDelayStartsWhenTheRequestReachesTheScreen() async {
        final class Clock { var now = ContinuousClock.now }
        let clock = Clock()
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .seconds(1), now: { clock.now },
                                        sleep: ManualSleep().function)
        let request = Self.request()
        let answer = Task { await queue.submit(request) }
        await Self.settle()
        // Another sheet held the window, so this request was shown long after it arrived.
        clock.now += .seconds(30)
        queue.noteShown(request.id)
        #expect(!queue.canAccept(request.id))
        clock.now += .seconds(1)
        #expect(queue.canAccept(request.id))
        queue.accept(request.id)
        #expect(await answer.value == .accepted)
    }

    @Test("@spec REMOTE-34.16: When the shown pairing request ends without an answer from a person after the idle limit has passed, the application shall refuse the requests still waiting instead of showing the next one.")
    func waitingRequestsDoNotOutliveTheIdleLimit() async {
        final class Clock { var now = ContinuousClock.now }
        let clock = Clock()
        let visibility = PairingVisibility(idleLimit: .seconds(600), now: { clock.now })
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        let queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero, sleep: ManualSleep().function)
        let first = Self.request("First"), second = Self.request("Second")
        let a = Task { await queue.submit(first) }
        await Self.settle()
        let b = Task { await queue.submit(second) }
        await Self.settle()
        clock.now += .seconds(601)
        // The device behind the shown request leaves; nobody at this Mac did anything.
        queue.withdraw(first.id)
        #expect(queue.current == nil)
        #expect(visibility.isPausedForIdle)
        // Keeps a failing run from waiting on a request nobody will answer.
        if let leftover = queue.current { queue.decline(leftover.id) }
        #expect(await a.value == .unavailable)
        #expect(await b.value == .unavailable)
    }

    @Test func anAnswerFromAPersonKeepsTheWaitingRequestsPastTheIdleLimit() async {
        final class Clock { var now = ContinuousClock.now }
        let clock = Clock()
        let visibility = PairingVisibility(idleLimit: .seconds(600), now: { clock.now })
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        let queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero, sleep: ManualSleep().function)
        let first = Self.request("First"), second = Self.request("Second")
        let a = Task { await queue.submit(first) }
        await Self.settle()
        let b = Task { await queue.submit(second) }
        await Self.settle()
        clock.now += .seconds(601)
        queue.decline(first.id)
        #expect(queue.current == second)
        queue.decline(second.id)
        #expect(await a.value == .declined)
        #expect(await b.value == .declined)
    }

    @Test func aRequestWithdrawnBeforeItArrivesIsNeverShown() async {
        let queue = PairingRequestQueue(visibility: Self.visible(), acceptDelay: .zero, sleep: ManualSleep().function)
        let request = Self.request()
        queue.withdraw(request.id)
        #expect(await queue.submit(request) == .unavailable)
        #expect(queue.current == nil)
    }

    @Test func enqueueShowsTheRequestBeforeAnyoneWaitsForIt() async {
        let visibility = Self.visible()
        let queue = PairingRequestQueue(visibility: visibility, acceptDelay: .zero, sleep: ManualSleep().function)
        let request = Self.request()
        let pending = queue.enqueue(request)
        #expect(queue.current == request)
        queue.decline(request.id)
        // Answered before anyone waited: the answer is kept.
        #expect(await pending?.value() == .declined)
        visibility.update(paneShown: false)
        #expect(queue.enqueue(Self.request("Later")) == nil)
        #expect(queue.current == nil)
    }

    @Test func mirrorsVisibilityForOtherThreads() {
        let visibility = PairingVisibility()
        let queue = PairingRequestQueue(visibility: visibility, sleep: ManualSleep().function)
        #expect(!queue.isAccepting)
        visibility.update(paneShown: true, windowOnScreen: true, screenLocked: false)
        #expect(queue.isAccepting)
        visibility.update(screenLocked: true)
        #expect(!queue.isAccepting)
    }
}
