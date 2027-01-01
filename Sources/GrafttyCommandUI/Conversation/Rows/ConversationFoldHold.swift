import GrafttyProtocol

/// The host folds an agent's short remarks into the steps line as soon as the turn ends. This keeps
/// drawing them as they were while the reader can see any of it.
struct ConversationFoldHold {
    private var given: [String: [ConversationRow]] = [:]
    private var drawn: [String: [ConversationRow]] = [:]
    private var holding: Set<String> = []
    var isHolding: Bool { !holding.isEmpty }

    mutating func requests(_ requests: [ConversationRequest], isOnScreen: (String) -> Bool) -> [ConversationRequest] {
        var nextGiven: [String: [ConversationRow]] = [:], nextDrawn: [String: [ConversationRow]] = [:], nextHolding: Set<String> = []
        let result = requests.map { request in
            var request = request
            nextGiven[request.id] = request.rows
            if let old = drawn[request.id] {
                if given[request.id] == request.rows, !holding.contains(request.id) {
                    request.rows = old
                } else {
                    let (rows, holds) = Self.unfolded(request.rows, as: old, isOnScreen: isOnScreen)
                    request.rows = rows
                    if holds { nextHolding.insert(request.id) }
                }
            }
            nextDrawn[request.id] = request.rows
            return request
        }
        (given, drawn, holding) = (nextGiven, nextDrawn, nextHolding)
        return result
    }

    private static func unfolded(_ new: [ConversationRow], as old: [ConversationRow], isOnScreen: (String) -> Bool) -> ([ConversationRow], Bool) {
        var holds = false
        let rows = new.flatMap { row -> [ConversationRow] in
            guard case .steps(let group) = row.content, !group.notes.isEmpty else { return [row] }
            let notes = Set(group.notes.map(\.id)), steps = Set(group.steps.map(\.id))
            let covered = old.filter { old in
                if case .steps(let group) = old.content { !steps.isDisjoint(with: group.steps.map(\.id)) } else { notes.contains(old.id) }
            }
            guard covered.contains(where: { notes.contains($0.id) }), covered.contains(where: { isOnScreen($0.id) }) else { return [row] }
            holds = true
            return apart(group, as: covered)
        }
        return (rows, holds)
    }

    /// The group's own, newest records, in the places they had.
    private static func apart(_ group: ConversationStepGroup, as old: [ConversationRow]) -> [ConversationRow] {
        let steps = Dictionary(group.steps.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        let notes = Dictionary(group.notes.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        var unseenSteps = group.steps, unseenNotes = group.notes
        var rows = old.map { old -> ConversationRow in
            guard case .steps(var part) = old.content else {
                unseenNotes.removeAll { $0.id == old.id }
                return .init(id: old.id, content: notes[old.id].map { .message($0) } ?? old.content)
            }
            part.steps = part.steps.map { steps[$0.id] ?? $0 }
            part.isCurrent = false
            let shown = Set(part.steps.map(\.id))
            unseenSteps.removeAll { shown.contains($0.id) }
            return .init(id: old.id, content: .steps(part))
        }
        guard !unseenSteps.isEmpty || !unseenNotes.isEmpty else { return rows }
        if let last = rows.lastIndex(where: { if case .steps = $0.content { true } else { false } }), case .steps(var part) = rows[last].content {
            part.steps += unseenSteps
            part.notes += unseenNotes
            rows[last].content = .steps(part)
        } else if let first = unseenSteps.first {
            rows.append(.init(id: first.id, content: .steps(.init(steps: unseenSteps, notes: unseenNotes))))
        }
        return rows
    }
}
