/// Counts looks and not seconds. Other tests can hold the main actor for longer than any
/// deadline, and then what this waits for has had no turn either.
@MainActor func looksUntil(atMost looks: Int = 2_000, _ isTrue: @MainActor () async throws -> Bool) async rethrows -> Bool {
    for _ in 0 ..< looks {
        if try await isTrue() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return try await isTrue()
}
