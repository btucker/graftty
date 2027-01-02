import Foundation

/// Time that passes when the test says so.
public final class TestClock: @unchecked Sendable {
    public let start = Date(timeIntervalSinceReferenceDate: 820_000_000)
    private let lock = NSLock()
    private var time = Date(timeIntervalSinceReferenceDate: 820_000_000)
    private var sleepers: [UUID: (until: Date, continuation: CheckedContinuation<Void, Never>)] = [:]

    public var now: Date {
        get { lock.withLock { time } }
        set {
            let due = lock.withLock {
                time = newValue
                let due = sleepers.filter { $0.value.until <= newValue }
                due.keys.forEach { sleepers[$0] = nil }
                return due.values.map(\.continuation)
            }
            due.forEach { $0.resume() }
        }
    }

    public init() {}

    @Sendable public func sleep(until date: Date) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isOver = lock.withLock {
                    if Task.isCancelled || time >= date { return true }
                    sleepers[id] = (date, continuation)
                    return false
                }
                if isOver { continuation.resume() }
            }
        } onCancel: {
            lock.withLock { sleepers.removeValue(forKey: id) }?.continuation.resume()
        }
    }
}
