import Foundation
import GrafttyProtocol

/// The part of a conversation that one device holds: everything except what is
/// named here, which is always older than the rest.
struct ConversationWindow: Equatable {
    private struct SplitRequest: Equatable {
        let id: String
        var olderRows: Set<String>
    }

    enum Delivery: Equatable {
        case change(ConversationChange)
        /// Nothing that changed is in the window.
        case nothing
        /// The window has to grow, so the device has to open again.
        case reload
    }

    private var olderRequests: Set<String> = []
    private var split: SplitRequest?

    var isWhole: Bool { olderRequests.isEmpty && split == nil }

    // MARK: Changes

    /// What a device with this window learns of `change`, which led to `view`.
    mutating func deliver(_ change: ConversationChange, view: ConversationView) -> Delivery {
        guard !isWhole else { return .change(change) }
        olderRequests.subtract(change.removed)
        if let split, change.removed.contains(split.id) { self.split = nil }
        var delivered = change
        delivered.requests = []
        for request in change.requests {
            if olderRequests.contains(request.id) {
                if request.state == .needsYou, !Self.newest(of: view).window.olderRequests.contains(request.id) { return .reload }
            } else if request.id == split?.id, let rows = view.requests.last(where: { $0.id == request.id })?.rows {
                delivered.requests.append(narrow(request, to: rows.map(\.id)))
            } else {
                delivered.requests.append(request)
            }
        }
        return delivered == ConversationChange() ? .nothing : .change(delivered)
    }

    /// Keeps the row changes that concern the newer part of the split request, whose rows are now `rows`.
    private mutating func narrow(_ request: ConversationRequestChange, to rows: [String]) -> ConversationRequestChange {
        guard var older = split?.olderRows else { return request }
        // A message that is sent again leaves the older part and goes below the rows the device holds.
        for case .upsert(let row, let after?) in request.rows where !older.contains(after) { older.remove(row.id) }
        if let end = rows.lastIndex(where: older.contains) { older.formUnion(rows[...end]) }
        var narrowed = request
        narrowed.rows = request.rows.compactMap { change in
            switch change {
            case .upsert(let row, let after):
                if older.contains(row.id) { return nil }
                return after.map(older.contains) == true ? .upsert(row, after: nil) : change
            case .appendText(let rowID, _, _), .steps(let rowID, _, _):
                return older.contains(rowID) ? nil : change
            case .remove(let rowID):
                return older.remove(rowID) == nil ? change : nil
            case .unknown:
                return change
            }
        }
        split = older.isEmpty ? nil : .init(id: request.id, olderRows: older)
        return narrowed
    }

    // MARK: Pages

    static let pageRequests = 30
    static let pageBytes = 1_000_000
    private static let waitingPageBytes = 4_000_000
    /// Room for the page's cursor, tokens and read position.
    private static let cursorBytes = 1000

    /// The newest requests of `view`, and the window of a device that holds them.
    static func newest(of view: ConversationView) -> (requests: [ConversationRequest], window: Self) {
        var rest = view
        rest.requests = []
        let used = encodedSize(rest) + cursorBytes
        for first in view.requests.indices where view.requests[first].state == .needsYou {
            let waiting = view.requests.count - first
            let page = page(from: view.requests, atMost: max(pageRequests, waiting), sinceOpenAsk: waiting, bytes: pageBytes - used)
            if encodedSize(page.requests) <= waitingPageBytes - used { return page }
        }
        return page(from: view.requests, atMost: pageRequests, bytes: pageBytes - used)
    }

    /// The page before this window, and the window of a device that holds that too.
    func earlier(of view: ConversationView, bytes: Int = Self.pageBytes - Self.cursorBytes) -> (requests: [ConversationRequest], window: Self) {
        let missing = view.requests.compactMap { request -> ConversationRequest? in
            if olderRequests.contains(request.id) { return request }
            guard let split, split.id == request.id else { return nil }
            var older = request
            older.rows.removeAll { !split.olderRows.contains($0.id) }
            return older
        }
        return Self.page(from: missing, atMost: Self.pageRequests, bytes: bytes)
    }

    /// Takes the newest `waiting` requests whatever their size, the oldest of them from its open ask on.
    private static func page(from requests: [ConversationRequest], atMost count: Int, sinceOpenAsk waiting: Int = 0, bytes: Int)
        -> (requests: [ConversationRequest], window: Self) {
        var page: [ConversationRequest] = []
        var window = Self()
        var remaining = bytes
        for request in requests.suffix(count).reversed() {
            let size = encodedSize(request)
            if size <= remaining || page.count + 1 < waiting {
                page.append(request)
                remaining -= size
                continue
            }
            if page.count < max(1, waiting) {
                var newer = request
                newer.rows = newestRows(of: request, bytes: remaining, sinceOpenAsk: waiting > 0)
                page.append(newer)
                let older = request.rows.dropLast(newer.rows.count)
                if !older.isEmpty { window.split = .init(id: request.id, olderRows: Set(older.map(\.id))) }
            }
            break
        }
        window.olderRequests = Set(requests.dropLast(page.count).map(\.id))
        return (page.reversed(), window)
    }

    /// At least one row, because a row is never cut.
    private static func newestRows(of request: ConversationRequest, bytes: Int, sinceOpenAsk: Bool) -> [ConversationRow] {
        var frame = request
        frame.rows = []
        var remaining = bytes - encodedSize(frame)
        let fitting = request.rows.reversed().prefix { row in
            remaining -= encodedSize(row)
            return remaining >= 0
        }
        let needed = sinceOpenAsk ? request.rows.firstIndex(where: \.isOpenAsk).map { request.rows.count - $0 } : nil
        return request.rows.suffix(max(1, fitting.count, needed ?? 1))
    }

    /// With the comma that separates it from the next.
    static func encodedSize(_ value: some Encodable) -> Int { ((try? JSONEncoder().encode(value))?.count ?? 0) + 1 }
}

private extension ConversationRow {
    var isOpenAsk: Bool {
        if case .ask(let record) = content, case .ask(let ask) = record.body { ask.state == .open } else { false }
    }
}
