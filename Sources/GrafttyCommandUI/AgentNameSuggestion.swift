import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// @spec LAYOUT-2.306
/// While an agent has no name of its own, the application shall ask Apple Intelligence on the viewing device for a name of at most four words from the agent's role and terminal title, and shall show the terminal title or starting name until one arrives or when none can be made.
public enum AgentNameSuggestion {
    public typealias Generator = @Sendable (String) async throws -> String?

    static let maxLength = 32
    static let maxWords = 4

    static let instructions = """
        Name a coding agent after the job it is doing. You get its role, its terminal title, or both. \
        Reply with a name of two to four words in sentence case, such as "Card layout reviewer" or "iOS stall investigator". \
        Name the job, not the tool. Reply with the name only, with no quotes, punctuation, or explanation.
        """

    /// What the model is asked, or nil when the agent has its own name or has said nothing to name it by.
    public static func prompt(title: String, agentName: String?, provider: String?, role: String?) -> String? {
        let given = agentName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A plain terminal is not an agent and has no job to be named after.
        guard AgentCardIdentity.providerDisplayName(provider) != nil else { return nil }
        guard AgentCardIdentity.isGeneratedAgentHandle(given, provider: provider)
                || AgentCardIdentity.isBootstrapOrGenericTitle(given, provider: provider) else { return nil }
        let cleaned = AgentCardIdentity.cleanedTitle(title)
        let saysSomething = !AgentCardIdentity.isBootstrapOrGenericTitle(cleaned, provider: provider) && cleaned != given
        let role = role?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var lines: [String] = []
        if !role.isEmpty { lines.append("Role: \(role.prefix(300))") }
        // A role is steadier than a title, which follows each task; with a role the title only adds colour.
        if saysSomething, role.isEmpty { lines.append("Terminal title: \(cleaned.prefix(200))") }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The model's reply as a name, or nil when it is not one.
    static func normalized(_ reply: String) -> String? {
        let line = reply.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"“”'`.*:")))
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= maxWords else { return nil }
        let joined = words.joined(separator: " ")
        let name = joined.prefix(1).uppercased() + joined.dropFirst()
        guard name.count <= maxLength, name.contains(where: \.isLetter) else { return nil }
        return name
    }

    /// Apple Intelligence on this device, or nil when it is unavailable.
    public static let onDevice: Generator = { prompt in
        #if canImport(FoundationModels)
        if #available(macOS 26, iOS 26, *) {
            guard case .available = SystemLanguageModel.default.availability else { return nil }
            return try await LanguageModelSession(instructions: instructions).respond(to: prompt).content
        }
        #endif
        return nil
    }
}

/// Makes an agent's name once from its terminal title and at most once more from its role, so a
/// card's name does not follow every change of title.
public actor AgentNameProvider {
    public static let shared = AgentNameProvider(generate: AgentNameSuggestion.onDevice)

    private let generate: AgentNameSuggestion.Generator
    private let limit: Int
    /// A nil result means no name could be made now, so the agent is asked about again later.
    private var cache: [String: Task<String?, Never>] = [:]
    private var order: [String] = []

    public init(limit: Int = 128, generate: @escaping AgentNameSuggestion.Generator) {
        self.limit = limit; self.generate = generate
    }

    /// What a name is remembered under: the agent, and whether its role or only its title made it.
    public static func cacheKey(agent: String, prompt: String) -> String {
        "\(agent)|\(prompt.hasPrefix("Role:") ? "role" : "title")"
    }

    /// `agent` identifies the agent across title changes; without it the prompt itself is the key.
    public func name(for prompt: String, agent: String? = nil) async -> String? {
        let key = agent.map { Self.cacheKey(agent: $0, prompt: prompt) } ?? prompt
        let task: Task<String?, Never>
        if let cached = cache[key] {
            task = cached
        } else {
            let generate = generate
            task = Task<String?, Never> {
                guard let reply = try? await generate(prompt) else { return nil }
                return AgentNameSuggestion.normalized(reply)
            }
            cache[key] = task
            order.append(key)
            if order.count > limit { cache[order.removeFirst()] = nil }
        }
        let name = await task.value
        if name == nil, cache[key] == task {
            cache[key] = nil
            order.removeAll { $0 == key }
        }
        // An asker cancelled while it waited must not act on a name it no longer wants.
        return Task.isCancelled ? nil : name
    }
}
