import Foundation

/// The answer a person gives on this device to "does the host show this
/// code?", which may come before or after the host's own answer.
public final class NearbyCodeConfirmation: @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?

    public init() {}

    /// The first answer stands.
    public func resolve(_ matches: Bool) {
        lock.lock()
        guard answer == nil else { return lock.unlock() }
        answer = matches
        let waiter = waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(returning: matches)
    }

    /// Waits for the answer. A cancelled wait is a "no".
    public func value() async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if let answer {
                    lock.unlock()
                    continuation.resume(returning: answer)
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            resolve(false)
        }
    }
}
