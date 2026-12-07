import Foundation

/// @spec CONTEXT-107
/// When an agent launches another agent, the host shall apply pending handoff events first and record the launch source, including the launching turn's user-typed words only when that turn's active input is from the user.
public struct AgentLaunchSource: Codable, Sendable, Hashable {
    /// An earlier launcher in the chain, oldest first.
    public struct Hop: Codable, Sendable, Hashable {
        public let name: String
        public let worktreeName: String
        public init(name: String, worktreeName: String) { self.name = name; self.worktreeName = worktreeName }
    }

    public static let maximumWordsLength = 2000
    public static let maximumProposalLength = 300
    public static let maximumChainLength = 8
    /// A reply this short only makes sense beside what it answered.
    public static let shortReplyWordCount = 8

    public let launcherName: String
    public let launcherWorktreePath: String
    public let launcherWorktreeName: String
    public let launchedAt: Date
    /// The input that started the launcher's turn. Nil when the turn was not started by the user.
    public let inputID: UUID?
    public let inputAt: Date?
    /// Only text the user typed. Nil when the turn has no input from the user or its parts cannot be separated.
    public let words: String?
    public let wordsTruncated: Bool?
    /// The launcher's last response before a short reply, so the reply reads in context.
    public let answeredProposal: String?
    public let viaChain: [Hop]?

    public init(launcherName: String, launcherWorktreePath: String, launcherWorktreeName: String, launchedAt: Date,
                inputID: UUID? = nil, inputAt: Date? = nil, words: String? = nil, wordsTruncated: Bool? = nil,
                answeredProposal: String? = nil, viaChain: [Hop]? = nil) {
        self.launcherName = launcherName
        self.launcherWorktreePath = launcherWorktreePath
        self.launcherWorktreeName = launcherWorktreeName
        self.launchedAt = launchedAt
        self.inputID = inputID
        self.inputAt = inputAt
        self.words = words.map { String($0.prefix(Self.maximumWordsLength)) }
        self.wordsTruncated = words.map { (wordsTruncated ?? false) || $0.count > Self.maximumWordsLength } ?? wordsTruncated
        self.answeredProposal = answeredProposal.map { String($0.prefix(Self.maximumProposalLength)) }
        self.viaChain = viaChain.map { Array($0.suffix(Self.maximumChainLength)) }
    }

    /// The user-typed text of an input: its `.user` parts, with "\n…\n" where other parts were left out,
    /// else its text when the whole input is from the user. Nil for mixed input without parts.
    public static func userWords(from input: WorktreeHistory.UserInput) -> (text: String, truncated: Bool)? {
        var text: String
        var truncated: Bool
        if let parts = input.parts {
            text = ""
            truncated = false
            var previous: Int?
            for (index, part) in parts.enumerated() where part.source == .user {
                let piece = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !piece.isEmpty else { continue }
                if let previous { text += previous + 1 == index ? "\n\n" : "\n…\n" }
                text += piece
                truncated = truncated || part.wasTruncated == true
                previous = index
            }
        } else if input.source == .user {
            text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
            truncated = input.wasTruncated
        } else {
            return nil
        }
        guard !text.isEmpty else { return nil }
        if text.count > maximumWordsLength {
            text = String(text.prefix(maximumWordsLength))
            truncated = true
        }
        return (text, truncated)
    }
}
