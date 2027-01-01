/// Where the user's answer to one ask stands.
public indirect enum AskPhase: Sendable, Equatable {
    case choosing
    case picked(String)
    case sending
    case failed(attempts: Int, retrySafe: Bool)
    case sent(next: String?)
    /// Never holds another folded phase.
    case folded(AskPhase)

    public mutating func handle(_ event: AskEvent) {
        switch (self, event) {
        case (.folded(let phase), .unfold):
            self = phase
        case (.folded, .fold):
            break
        case (.folded(var phase), _):
            phase.handle(event)
            if case .sent = phase { self = phase } else { self = .folded(phase) }
        case (.choosing, .fold), (.picked, .fold), (.sending, .fold), (.failed, .fold):
            self = .folded(self)
        case (.choosing, .pick(let name)), (.picked, .pick(let name)):
            self = name.map(Self.picked) ?? .choosing
        case (.choosing, .send), (.picked, .send), (.failed, .send):
            self = .sending
        case (.sending, .accepted(let next)):
            self = .sent(next: next)
        case (.sending, .failed(let attempts, let retrySafe)):
            self = .failed(attempts: attempts, retrySafe: retrySafe)
        case (.sent, .reopen(let name)):
            self = name.map(Self.picked) ?? .choosing
        default:
            break
        }
    }

    /// The phase under the fold.
    var open: AskPhase { if case .folded(let phase) = self { phase } else { self } }

    var isFolded: Bool { if case .folded = self { true } else { false } }
}

public enum AskEvent: Sendable, Equatable {
    /// Nil clears the pick.
    case pick(String?)
    case send
    case accepted(next: String?)
    case failed(attempts: Int, retrySafe: Bool)
    case fold, unfold
    /// The agent asks again after an answer, with what is still picked.
    case reopen(String?)
}
