import Foundation

/// Serializes uploads so that an older token or pairing list cannot overwrite a newer one.
@MainActor
final class PushSerialQueue {
    private var tail: Task<Void, Never>?

    func perform<T>(_ operation: @escaping @MainActor () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            return try await operation()
        }
        tail = Task { _ = await task.result }
        return try await task.value
    }
}
