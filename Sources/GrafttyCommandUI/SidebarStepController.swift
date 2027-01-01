import Foundation
import Observation
import GrafttyProtocol

/// Runs Command+Up and Command+Down for one window's sidebar: what a press
/// opens or highlights, and how long the rows stay in place while stepping.
@MainActor
@Observable
public final class SidebarStepController {
    /// What the sidebar shows, read when a key is pressed and when a pause ends.
    public struct Source {
        public var rows: () -> [WorktreeStepRow]
        public var selectedID: () -> String?
        public var currentHold: () -> WorktreeActivitySections.Hold
        /// Shows the row without opening it: its project, scrolled into view.
        public var highlight: (WorktreeStepRow) -> Void
        /// Shows the project of the open row, given by ID, after a highlight has left it and opened nothing.
        public var returnTo: (String) -> Void
        public var open: (WorktreeStepRow) -> Void

        public init(rows: @escaping () -> [WorktreeStepRow], selectedID: @escaping () -> String?,
                    currentHold: @escaping () -> WorktreeActivitySections.Hold,
                    highlight: @escaping (WorktreeStepRow) -> Void, returnTo: @escaping (String) -> Void,
                    open: @escaping (WorktreeStepRow) -> Void) {
            self.rows = rows
            self.selectedID = selectedID
            self.currentHold = currentHold
            self.highlight = highlight
            self.returnTo = returnTo
            self.open = open
        }
    }

    /// The row that opens after the pause. While set, only it draws as selected.
    public private(set) var highlightedID: String?
    /// Keeps the rows in place from the first press until the stepping ends.
    public private(set) var hold: WorktreeActivitySections.Hold?
    /// True from a press until two seconds after the last one.
    public var isStepping: Bool { hold != nil }
    /// Replaced on every render of the sidebar, so also whenever its selection moves.
    @ObservationIgnored public var source: Source? {
        didSet {
            // Once the selection has moved, a later return to the old row is the user's.
            if let opened, let source, source.selectedID() != opened.replacing { self.opened = nil }
        }
    }

    @ObservationIgnored private var stepper = WorktreeStepper()
    /// The row last opened here, and the selection it replaces. A paired Mac's
    /// worktree is only selected once its host answers.
    @ObservationIgnored private var opened: (id: String, replacing: String?)?
    @ObservationIgnored private var isOpening = false
    @ObservationIgnored private var settling: Task<Void, Never>?
    @ObservationIgnored private var releasing: Task<Void, Never>?
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private let sleep: (Duration) async throws -> Void

    public init(now: @escaping () -> ContinuousClock.Instant = { .now },
                sleep: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.now = now
        self.sleep = sleep
    }

    /// Whether a row looks selected. While stepping only highlights a row, that
    /// row does instead of the open one (KBD-6.4).
    public func drawsSelected(_ rowID: String, isSelected: @autoclosure () -> Bool) -> Bool {
        highlightedID.map { $0 == rowID } ?? isSelected()
    }

    /// The row the next press starts from.
    public var currentID: String? {
        if let highlightedID { return highlightedID }
        let selected = source?.selectedID()
        if let opened, opened.replacing == selected { return opened.id }
        return selected
    }

    public func step(forward: Bool, isRepeat: Bool = false) {
        guard let source else { return }
        if hold == nil { hold = source.currentHold() }
        let rows = source.rows()
        let outcome = stepper.press(forward: forward, isRepeat: isRepeat, ids: rows.map(\.row.id), selectedID: currentID, at: now())
        switch outcome {
        case .open(let id):
            open(id, in: rows)
        case .highlight(let id):
            highlightedID = id
            rows.first { $0.row.id == id }.map(source.highlight)
        case .stay:
            break
        }
        settling?.cancel()
        settling = after(WorktreeStepper.settleDelay) { $0.settle() }
        releasing?.cancel()
        releasing = after(WorktreeStepper.holdDelay) { $0.hold = nil }
    }

    /// The user opened something another way. Does nothing while this
    /// controller opens a row, because that runs the same code as a click.
    /// Pass `openingNothing` when no other selection follows, so the sidebar goes
    /// back to the open worktree from wherever the highlight had led it (KBD-6.11).
    public func cancel(openingNothing: Bool = false) {
        guard !isOpening else { return }
        settling?.cancel()
        releasing?.cancel()
        stepper.cancel()
        let leavesHighlight = highlightedID != nil
        highlightedID = nil
        let openID = currentID
        opened = nil
        hold = nil
        if openingNothing, leavesHighlight, let openID { source?.returnTo(openID) }
    }

    /// Gives up a row waiting to open, if there is one. Runs on every key typed
    /// in a terminal, so it leaves the hold alone otherwise.
    public func cancelHighlight() {
        if highlightedID != nil { cancel(openingNothing: true) }
    }

    private func settle() {
        // The rows can depend on the pending row, so read them while it is current.
        let rows = highlightedID == nil ? [] : source?.rows() ?? []
        guard let id = stepper.settle() else { return }
        open(id, in: rows)
    }

    private func open(_ id: String, in rows: [WorktreeStepRow]) {
        highlightedID = nil
        guard let source else { return }
        guard let row = rows.first(where: { $0.row.id == id && $0.canOpen }) else {
            // The highlighted row left the sidebar during the pause, or can no longer open.
            if let currentID { source.returnTo(currentID) }
            return
        }
        opened = (id, source.selectedID())
        isOpening = true
        defer { isOpening = false }
        source.open(row)
    }

    private func after(_ delay: Duration, _ action: @escaping (SidebarStepController) -> Void) -> Task<Void, Never> {
        Task { [weak self, sleep] in
            guard (try? await sleep(delay)) != nil, !Task.isCancelled, let self else { return }
            action(self)
        }
    }
}
