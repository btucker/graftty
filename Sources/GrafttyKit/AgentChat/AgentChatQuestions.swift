import Foundation
import GrafttyProtocol

/// Reject a whole batch if any question cannot be represented faithfully.
/// A partial response could release a tool without all the user's answers.
enum AgentChatQuestions {
    enum Provider { case codex, claude }

    private struct Prompt: Decodable {
        let id: String?
        let header: String?
        let question: String
        let options: [AgentChatQuestion.Option]?
        let isSecret: Bool?
        let isOther: Bool?
        let multiSelect: Bool?
    }

    static func decode(_ raw: Any?, from provider: Provider) -> [AgentChatQuestion]? {
        guard let raw, JSONSerialization.isValidJSONObject(raw),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let prompts = try? JSONDecoder().decode([Prompt].self, from: data), !prompts.isEmpty else { return nil }
        var questions: [AgentChatQuestion] = []
        var ids = Set<String>()
        for prompt in prompts {
            let options = prompt.options ?? []
            let id = provider == .claude ? prompt.question : prompt.id
            guard prompt.isSecret != true, let id, !isBlank(id), ids.insert(id).inserted,
                  !isBlank(prompt.question), !options.contains(where: { isBlank($0.label) }),
                  Set(options.map(\.label)).count == options.count else { return nil }
            questions.append(.init(id: id, text: prompt.question, header: prompt.header, options: options,
                                   multiSelect: prompt.multiSelect == true,
                                   allowsText: options.isEmpty || provider == .claude || prompt.isOther != false))
        }
        return questions
    }

    private static func isBlank(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
