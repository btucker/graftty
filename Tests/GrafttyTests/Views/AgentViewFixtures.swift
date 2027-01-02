import Foundation
@testable import GrafttyCommandUI
import GrafttyProtocol

/// A store of its own for one test, so the mode saved on this Mac neither
/// changes nor decides the result.
@MainActor
func scratchAgentViews(
    _ mode: AgentViewMode, sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
) -> AgentViewStore {
    let name = "GrafttyTests.AgentViews.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    let store = AgentViewStore(defaults: defaults, sleep: sleep)
    store.setMode(mode, focusedAgentHasChat: true)
    return store
}
