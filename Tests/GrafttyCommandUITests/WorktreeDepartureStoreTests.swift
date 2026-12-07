import Foundation
import Testing
@testable import GrafttyCommandUI

@Suite("@spec CONTEXT-113: When the user leaves a worktree after a counted visit and does not return within two minutes, the application shall record where the user left on that device.")
final class WorktreeDepartureStoreTests {
    private final class Clock: @unchecked Sendable {
        var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func advance(_ seconds: TimeInterval) { now += seconds }
    }

    private static let key = WorktreeDepartureStore.key(host: "host-a", worktreePath: "/repo/feature")
    private let suiteName = "WorktreeDepartureStoreTests.\(UUID().uuidString)"

    deinit { UserDefaults().removePersistentDomain(forName: suiteName) }

    private func makeStore() -> (WorktreeDepartureStore, Clock, UserDefaults) {
        let defaults = UserDefaults(suiteName: suiteName)!
        let clock = Clock()
        return (WorktreeDepartureStore(defaults: defaults, now: { clock.now }), clock, defaults)
    }

    @Test func shortVisitRecordsNothing() {
        let (store, clock, _) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(5)
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) == nil)
    }

    @Test func countedVisitCommitsLeaveTimeAfterTwoMinutes() {
        let (store, clock, defaults) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(12)
        let leftAt = clock.now
        store.left(Self.key)
        clock.advance(60)
        #expect(store.leftAt(Self.key) == nil)
        clock.advance(61)
        #expect(store.leftAt(Self.key) == leftAt)
        // Persisted: another store on the same defaults reads it.
        let reopened = WorktreeDepartureStore(defaults: defaults, now: { clock.now })
        #expect(reopened.leftAt(Self.key) == leftAt)
    }

    @Test func quickReturnKeepsEarlierLeftAt() {
        let (store, clock, _) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(12)
        let earlier = clock.now
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) == earlier)

        store.arrived(at: Self.key)
        clock.advance(12)
        store.left(Self.key)
        clock.advance(60)
        store.arrived(at: Self.key)
        clock.advance(200)
        #expect(store.leftAt(Self.key) == earlier)
    }

    /// A quick return resumes the counted visit, so leaving it soon after still records the departure.
    @Test func quickReturnResumesTheCountedVisit() {
        let (store, clock, _) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(30)
        store.left(Self.key)
        clock.advance(20)
        store.arrived(at: Self.key)
        clock.advance(3)
        let leftAt = clock.now
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) == leftAt)
    }

    @Test func shortVisitWithActionCounts() {
        let (store, clock, _) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(1)
        store.acted(in: Self.key)
        clock.advance(2)
        let leftAt = clock.now
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) == leftAt)
    }

    @Test func actionOutsideAVisitBeginsACountedOne() {
        let (store, clock, _) = makeStore()
        store.acted(in: Self.key)
        clock.advance(200)
        #expect(store.leftAt(Self.key) == nil)
        clock.advance(1)
        let leftAt = clock.now
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) == leftAt)
    }

    @Test func readingDoesNotWrite() {
        let (store, clock, defaults) = makeStore()
        store.arrived(at: Self.key)
        clock.advance(12)
        let leftAt = clock.now
        store.left(Self.key)
        let before = NSDictionary(dictionary: defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("graftty.worktreeDeparture.") })
        clock.advance(121)
        #expect(store.leftAt(Self.key) == leftAt)
        let after = NSDictionary(dictionary: defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("graftty.worktreeDeparture.") })
        #expect(before.isEqual(after))
    }

    @Test func keysAreSeparatePerHostAndWorktree() {
        let (store, clock, _) = makeStore()
        let other = WorktreeDepartureStore.key(host: "host-b", worktreePath: "/repo/feature")
        store.arrived(at: Self.key)
        clock.advance(12)
        store.left(Self.key)
        clock.advance(121)
        #expect(store.leftAt(Self.key) != nil)
        #expect(store.leftAt(other) == nil)
    }
}
