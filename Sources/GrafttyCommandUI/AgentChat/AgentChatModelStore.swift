import GrafttyProtocol

/// Keeps one Chat model per agent tab for as long as its owner lives, so a
/// draft is still there when the viewer returns from Terminal.
@MainActor
public final class AgentChatModelStore<Tab: Hashable> {
    private var models: [Tab: AgentChatModel] = [:]
    /// Least recently opened first.
    private var recency: [Tab] = []
    private let capacity: Int?

    /// Without a capacity the owner prunes tabs itself.
    public init(capacity: Int? = nil) { self.capacity = capacity }

    public func model(for tab: Tab) -> AgentChatModel {
        if recency.last != tab {
            recency.removeAll { $0 == tab }
            recency.append(tab)
        }
        if let model = models[tab] { return model }
        let model = AgentChatModel()
        models[tab] = model
        trim(keeping: tab)
        return model
    }

    /// Unsent work outlives the limit.
    private func trim(keeping current: Tab) {
        guard let capacity else { return }
        for tab in recency where models.count > capacity && tab != current && models[tab]?.hasUnsentWork == false {
            models[tab] = nil
        }
        recency.removeAll { models[$0] == nil }
    }

    /// Drops the models of tabs that no longer exist.
    public func prune(keeping tabs: Set<Tab>) {
        prune { tabs.contains($0) }
    }

    public func prune(where keep: (Tab) -> Bool) {
        models = models.filter { keep($0.key) }
        recency.removeAll { models[$0] == nil }
    }
}
