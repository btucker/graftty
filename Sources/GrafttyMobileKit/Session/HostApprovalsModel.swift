#if canImport(UIKit)
import Foundation
import GrafttyProtocol
import LocalAuthentication
import Observation

/// The approval cards open on directly paired hosts, and the one being answered.
@MainActor
@Observable
public final class HostApprovalsModel {
    public typealias Send = @MainActor (
        _ request: HostApprovalRequest, _ host: Host, _ wakesHost: Bool
    ) async throws -> WorktreeManagementResponse
    public typealias Authenticate = @MainActor (_ reason: String) async -> Result<Void, Error>

    struct Entry: Identifiable, Equatable {
        struct ID: Hashable {
            let hostID: UUID
            let cardID: UUID
        }
        let host: Host
        let card: HostApprovalCard
        var id: ID { ID(hostID: host.id, cardID: card.id) }
    }

    struct Presentation: Identifiable, Equatable {
        enum Phase: Equatable {
            case loading
            case ready(problem: String?)
            case authenticating(attempt: UUID)
            case sending
            case closed(String)
        }
        let host: Host
        let cardID: UUID
        var card: HostApprovalCard?
        var phase: Phase
        var id: Entry.ID { Entry.ID(hostID: host.id, cardID: cardID) }
        var isAnswering: Bool {
            switch phase {
            case .authenticating, .sending: true
            case .loading, .ready, .closed: false
            }
        }
    }

    private struct Listing {
        let id = UUID()
        var wakesHost: Bool
    }

    static let goneMessage = "This request expired or was already answered."

    private(set) var presented: Presentation?
    private var hosts: [Host] = []
    /// A host with no entry hasn't said what is open; an empty list means nothing is.
    private var cards: [UUID: [HostApprovalCard]] = [:]
    @ObservationIgnored private var revisions: [UUID: UUID] = [:]
    @ObservationIgnored private var listings: [UUID: Listing] = [:]
    private let send: Send
    private let authenticate: Authenticate
    private let retryDelay: @MainActor () async -> Void

    public init(
        send: @escaping Send,
        authenticate: @escaping Authenticate = { await LocalAuthenticationAuthenticator().authenticate(reason: $0) },
        retryDelay: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(5)) }
    ) {
        self.send = send
        self.authenticate = authenticate
        self.retryDelay = retryDelay
    }

    var entries: [Entry] {
        hosts.flatMap { host in (cards[host.id] ?? []).map { Entry(host: host, card: $0) } }
    }

    // MARK: Host updates

    func hostsChanged(_ hosts: [Host]) {
        let removed = self.hosts.filter { old in
            !hosts.contains { $0.id == old.id && $0.remoteDeviceID == old.remoteDeviceID }
        }
        for host in removed {
            revisions[host.id] = nil
            listings[host.id] = nil
            setCards(nil, for: host.id)
            if presented?.host.id == host.id { presented?.phase = .closed("\(host.label) is no longer paired.") }
        }
        if self.hosts != hosts { self.hosts = hosts }
    }

    /// The next revision from this host is fetched even if it repeats the last one.
    func hostIsReconnecting(_ hostID: UUID) {
        revisions[hostID] = nil
    }

    func hostBecameUnavailable(_ hostID: UUID) {
        revisions[hostID] = nil
        setCards(nil, for: hostID)
        if listings[hostID]?.wakesHost != true { listings[hostID] = nil }
        reconcilePresentation(on: hostID)
    }

    func receive(revision: UUID?, from host: Host) {
        guard let revision else {
            revisions[host.id] = nil
            setCards([], for: host.id)
            // This frame can predate the card a notification is opening.
            guard listings[host.id]?.wakesHost != true else { return }
            listings[host.id] = nil
            reconcilePresentation(on: host.id)
            return
        }
        guard revisions[host.id] != revision else { return }
        revisions[host.id] = revision
        list(host, wakesHost: listings[host.id]?.wakesHost ?? false)
    }

    // MARK: Presentation

    func open(_ entry: Entry) {
        presented = Presentation(host: entry.host, cardID: entry.card.id, card: entry.card, phase: .ready(problem: nil))
        reconcilePresentation(on: entry.host.id)
    }

    /// Opens the card a notification named, connecting to its host first.
    func open(cardID: UUID, on host: Host) {
        let id = Entry.ID(hostID: host.id, cardID: cardID)
        if let presented, presented.id == id, presented.isAnswering { return }
        presented = Presentation(host: host, cardID: cardID,
                                 card: cards[host.id]?.first { $0.id == cardID }, phase: .loading)
        list(host, wakesHost: true)
    }

    func dismiss(_ id: Entry.ID) {
        if presented?.id == id { presented = nil }
    }

    func applicationDidEnterBackground() {
        if case .authenticating = presented?.phase { presented?.phase = .ready(problem: nil) }
    }

    // MARK: Answering

    func approve(_ id: Entry.ID, remember: Bool) async {
        guard let current = presented, current.id == id, case .ready = current.phase else { return }
        let attempt = UUID()
        presented?.phase = .authenticating(attempt: attempt)
        let result = await authenticate("Approve a request from \(current.host.label)")
        guard let confirmed = presented, confirmed.id == id, confirmed.phase == .authenticating(attempt: attempt),
              let card = confirmed.card else { return }
        switch result {
        case .success:
            await answer(remember && card.offersRemember ? .remember : .once, for: confirmed)
        case .failure(let error):
            presented?.phase = .ready(problem: Self.problem(for: error))
        }
    }

    func deny(_ id: Entry.ID) async {
        guard let current = presented, current.id == id, case .ready = current.phase else { return }
        await answer(.deny, for: current)
    }

    private func answer(_ decision: HostApprovalDecision, for request: Presentation) async {
        presented?.phase = .sending
        let problem: String
        do {
            switch try await send(.answer(id: request.cardID, decision: decision), request.host, true) {
            case .hostApprovals:
                remove(request.id, from: request.host)
                dismiss(request.id)
                return
            case .error(HostApprovalRequest.goneCode, _, _, _):
                remove(request.id, from: request.host)
                if presented?.id == request.id { presented?.phase = .closed(Self.goneMessage) }
                return
            case .error(HostApprovalRequest.forbiddenCode, _, _, _):
                problem = Self.forbiddenMessage(request.host)
            case .error(_, let message, _, _):
                problem = message
            default:
                problem = "\(request.host.label) couldn't record your answer."
            }
        } catch {
            problem = "Couldn't confirm your answer with \(request.host.label). Try again."
        }
        guard presented?.id == request.id, presented?.phase == .sending else { return }
        presented?.phase = .ready(problem: problem)
        reconcilePresentation(on: request.host.id)
    }

    private func remove(_ id: Entry.ID, from host: Host) {
        guard let open = cards[id.hostID] else { return }
        setCards(open.filter { $0.id != id.cardID }, for: id.hostID)
        // A list requested before the answer can still hold this card.
        if let listing = listings[id.hostID] { list(host, wakesHost: listing.wakesHost) }
    }

    // MARK: Listing

    private func list(_ host: Host, wakesHost: Bool) {
        let listing = Listing(wakesHost: wakesHost)
        listings[host.id] = listing
        Task { await run(listing, on: host) }
    }

    private func run(_ listing: Listing, on host: Host) async {
        var wakesHost = listing.wakesHost
        while listings[host.id]?.id == listing.id {
            do {
                let response = try await send(.list, host, wakesHost)
                guard listings[host.id]?.id == listing.id else { return }
                listings[host.id] = nil
                if case .hostApprovals(let open) = response {
                    setCards(open, for: host.id)
                    reconcilePresentation(on: host.id)
                } else {
                    setCards([], for: host.id)
                    closeUnanswered(on: host.id, because: Self.listProblem(response, from: host))
                }
                return
            } catch {
                guard listings[host.id]?.id == listing.id else { return }
                if wakesHost {
                    closeUnanswered(on: host.id, because: "Couldn't reconnect to \(host.label). Open the host and try again.")
                }
                // Without a revision nothing says this host is connected, and its next one lists again.
                guard revisions[host.id] != nil else {
                    listings[host.id] = nil
                    return
                }
                wakesHost = false
                listings[host.id]?.wakesHost = false
                await retryDelay()
            }
        }
    }

    private func setCards(_ open: [HostApprovalCard]?, for hostID: UUID) {
        if cards[hostID] != open { cards[hostID] = open }
    }

    private func reconcilePresentation(on hostID: UUID) {
        guard var current = presented, current.host.id == hostID else { return }
        switch current.phase {
        case .sending, .closed:
            return
        case .loading, .ready, .authenticating:
            if let open = cards[hostID] {
                if let card = open.first(where: { $0.id == current.cardID }) {
                    current.card = card
                    if current.phase == .loading { current.phase = .ready(problem: nil) }
                } else {
                    current.phase = .closed(Self.goneMessage)
                }
            } else {
                current.phase = .loading
            }
        }
        if presented != current { presented = current }
    }

    private func closeUnanswered(on hostID: UUID, because message: String) {
        guard let current = presented, current.host.id == hostID, current.phase != .sending else { return }
        if case .closed = current.phase { return }
        presented?.phase = .closed(message)
    }

    // MARK: Messages

    private static func forbiddenMessage(_ host: Host) -> String {
        "This device isn't allowed to answer requests on \(host.label)."
    }

    private static func listProblem(_ response: WorktreeManagementResponse, from host: Host) -> String {
        if case .error(HostApprovalRequest.forbiddenCode, _, _, _) = response { return forbiddenMessage(host) }
        return "\(host.label) couldn't show this request."
    }

    private static func problem(for error: Error) -> String? {
        switch (error as? LAError)?.code {
        case .userCancel, .systemCancel, .appCancel: nil
        case .passcodeNotSet: "Set a passcode in the Settings app to approve requests."
        default: "Couldn't confirm it's you, so nothing was sent."
        }
    }
}
#endif
