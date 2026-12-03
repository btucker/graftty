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
        let queue = PairingRequestQueue(visibility: Self.visible(), sleep: ManualSleep().sleep)
        let first = Self.request("First"), second = Self.request("Second")
        async let a = queue.submit(first)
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
        let queue = PairingRequestQueue(visibility: Self.visible(), sleep: ManualSleep().sleep)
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
        let queue = PairingRequestQueue(visibility: visibility, sleep: ManualSleep().sleep)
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
        let queue = PairingRequestQueue(visibility: Self.visible(), sleep: sleep.sleep)
        let first = Self.request("First")
        async let a = queue.submit(first)
        await Self.settle()
        #expect(sleep.count == 1)
        sleep.fireAll()
        #expect(await a == .expired)
        #expect(queue.current == nil)
    }

    @Test func withdrawingARequestRemovesIt() async {
        let queue = PairingRequestQueue(visibility: Self.visible(), sleep: ManualSleep().sleep)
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
}
