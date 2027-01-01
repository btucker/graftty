import Foundation
import GrafttyProtocol
import Observation

/// Which key moment the conversation shows. The owner gives one to the list and to what leads around in it.
@MainActor @Observable public final class ConversationPlace {
    private enum Back { case end, line(rowID: String, offset: CGFloat) }
    private enum Arrival { case row(String), now }

    /// Nil at Now.
    public private(set) var momentID: String?
    /// The moment someone chose, until they scroll by hand. `momentID` also follows scrolling.
    public private(set) var chosenMomentID: String?
    private(set) var markedRowID: String?
    @ObservationIgnored weak var list: ConversationListControl?
    @ObservationIgnored private var back: Back?
    @ObservationIgnored private var arrival: Arrival?
    @ObservationIgnored private var unmarking: Task<Void, Never>?

    public init() {}

    public func go(to moment: ConversationMoment) {
        momentID = moment.id
        chosenMomentID = moment.id
        jump(to: moment.rowID)
    }

    /// Takes the conversation to a row and marks it. `goToNow` goes back.
    public func show(rowID: String) {
        chosenMomentID = nil
        jump(to: rowID)
    }

    private func jump(to rowID: String) {
        guard let list else { return }
        if back == nil { back = list.isFollowing ? .end : list.readingLine.map { .line(rowID: $0.rowID, offset: $0.offset) } }
        arrival = .row(rowID)
        list.scroll(to: rowID, offset: -ConversationMetrics.roomAboveMoment, animated: true)
    }

    public func goToNow() {
        momentID = nil
        chosenMomentID = nil
        arrival = .now
        switch back {
        case .line(let rowID, let offset): list?.scroll(to: rowID, offset: offset, animated: true)
        case .end, nil: list?.scrollToEnd(animated: true)
        }
        back = nil
    }

    public func step(_ direction: Int, in moments: [ConversationMoment]) {
        let current = momentID.flatMap { id in moments.firstIndex { $0.id == id } } ?? moments.count
        let next = current + direction
        if moments.indices.contains(next) { go(to: moments[next]) } else if next == moments.count { goToNow() }
    }

    /// Called whenever the page came to rest or the reader moved it.
    func placeChanged(in moments: [ConversationMoment]) {
        guard arrival == nil else { return arrived() }
        chosenMomentID = nil
        findMoment(in: moments)
    }

    func followedText(in moments: [ConversationMoment]) { if arrival == nil, momentID != nil { placeChanged(in: moments) } }

    /// The list came back to where the reader left it.
    func restored(in moments: [ConversationMoment]) {
        guard arrival == nil else { return arrived() }
        if chosenMomentID == nil { findMoment(in: moments) }
    }

    /// The page is not at the chosen moment, or will not get there.
    func wentElsewhere() {
        arrival = nil
        chosenMomentID = nil
    }

    func jumpStopped(in moments: [ConversationMoment]) {
        wentElsewhere()
        findMoment(in: moments)
    }

    func arrived() {
        if case .row(let rowID) = arrival { mark(rowID) }
        arrival = nil
    }

    private func findMoment(in moments: [ConversationMoment]) {
        guard let list else { return }
        var id: String?
        if list.isFollowing {
            back = nil
        } else {
            // The row of an older moment may not be loaded.
            id = (moments.last { (list.distanceFromTop(of: $0.rowID) ?? -.infinity) < 2 * ConversationMetrics.roomAboveMoment } ?? moments.first)?.id
        }
        if momentID != id { momentID = id }
    }

    private func mark(_ rowID: String) {
        markedRowID = rowID
        unmarking?.cancel()
        unmarking = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ConversationMotion.markHold))
            if !Task.isCancelled { self?.markedRowID = nil }
        }
    }
}
