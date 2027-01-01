import GrafttyProtocol
import Observation
import SwiftUI

/// What a question needs from the app around the conversation.
public struct AskHost {
    public struct Next: Equatable {
        public let name: String
        public let question: String

        public init(name: String, question: String) {
            self.name = name
            self.question = question
        }
    }

    public var agentName: String
    /// The next agent that needs the user.
    public var next: Next?
    public var openNext: (@MainActor () -> Void)?
    public var openTerminal: (@MainActor () -> Void)?
    /// Restarts the agent and sends it this text as a message. Its open question ends.
    public var restart: (@MainActor (String) async -> ConversationOutcome)?
    /// Set only while the user looks at an earlier moment. The question is one line until they are back.
    public var goToNow: (@MainActor () -> Void)?

    public init(agentName: String = "The agent", next: Next? = nil, openNext: (@MainActor () -> Void)? = nil,
                openTerminal: (@MainActor () -> Void)? = nil, restart: (@MainActor (String) async -> ConversationOutcome)? = nil,
                goToNow: (@MainActor () -> Void)? = nil) {
        self.agentName = agentName
        self.next = next
        self.openNext = openNext
        self.openTerminal = openTerminal
        self.restart = restart
        self.goToNow = goToNow
    }

    @MainActor func folds(_ model: ConversationModel) -> Bool { model.isQuestionFolded || goToNow != nil }
}

private struct AskHostKey: EnvironmentKey {
    static var defaultValue: AskHost { AskHost() }
}

private struct ConversationArrangementKey: EnvironmentKey {
    static let defaultValue = ConversationMetrics.Arrangement.sideBySide
}

private struct ConversationBottomInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

public extension EnvironmentValues {
    var askHost: AskHost {
        get { self[AskHostKey.self] }
        set { self[AskHostKey.self] = newValue }
    }

    var conversationArrangement: ConversationMetrics.Arrangement {
        get { self[ConversationArrangementKey.self] }
        set { self[ConversationArrangementKey.self] = newValue }
    }

    /// How much of the list a sheet covers, so that the last text can scroll above it.
    var conversationBottomInset: CGFloat {
        get { self[ConversationBottomInsetKey.self] }
        set { self[ConversationBottomInsetKey.self] = newValue }
    }
}

/// The height that the question's sheet covers.
public struct ConversationCoveredHeightKey: PreferenceKey {
    public static let defaultValue: CGFloat = 0
    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// The list writes here how far its reader has scrolled back from the latest text, without the room that a sheet
/// takes under it. It is an object in the environment, and not a preference, so that scrolling redraws only the
/// views that read it.
@MainActor @Observable
public final class ConversationReadBack {
    public var distance: CGFloat = 0

    public init() {}
}
