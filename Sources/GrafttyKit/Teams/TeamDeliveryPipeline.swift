import Foundation

/// One delivery-attempt event, minus the `worktree`/`runtime`/`outcome`
/// keys the logger stamps on every entry.
struct TeamDeliveryLogEntry: Sendable {
    var outcome: String
    var detail: [String: String] = [:]
}

/// What a transport did with the rows it was offered.
enum TeamDeliveryOutcome: Sendable {
    /// The provider accepted (or deliberately dropped) exactly these rows;
    /// the pipeline advances shared delivery state for them and logs `entry`
    /// with their IDs. IDs may be a prefix of the offer: the arrival loop
    /// runs another pass for the remainder.
    case acknowledged([String], TeamDeliveryLogEntry)
    /// Nothing was consumed; every offered row stays pending. A non-nil
    /// entry is logged.
    case pending(TeamDeliveryLogEntry?)
}

/// The provider-specific half of native team delivery. The pipeline owns
/// row selection and acknowledgement; a transport only reaches the agent.
protocol TeamDeliveryTransport: Sendable {
    var runtime: TeamHookRuntime { get }

    /// Presence-only gate checked before the worktree is woken or an
    /// unreadable inbox is logged, so a transport fanned for every arrival
    /// skips worktrees it can never serve.
    func mayServe(_ records: [TeamPresenceRecord]) -> Bool

    /// The outcome logged when no pending row resolves to a reachable agent
    /// of this runtime.
    func unresolvedOutcome(in directory: TeamAgentDirectory) -> String

    /// Delivers to `agent`. `pending` holds every row deliverable to it in
    /// inbox order and may be empty when the selecting row was addressed
    /// with a runtime the inbox filter rejects; the transport decides what
    /// to log for that case.
    func deliver(
        _ pending: [TeamInboxMessage],
        to agent: TeamAgentDescriptor,
        team: String,
        worktree: String
    ) async -> TeamDeliveryOutcome
}

extension TeamDeliveryTransport {
    func mayServe(_ records: [TeamPresenceRecord]) -> Bool { true }

    func unresolvedOutcome(in directory: TeamAgentDirectory) -> String {
        "skipped_unreachable"
    }
}

struct TeamDeliveryEventLogger: Sendable {
    let eventLog: TeamEventLog?
    let kind: TeamEvent.Kind
    let runtime: TeamHookRuntime
    var now: @Sendable () -> Date = { Date() }

    func log(team: String, worktree: String, _ entry: TeamDeliveryLogEntry) {
        guard let eventLog else { return }
        var detail = entry.detail
        detail["worktree"] = worktree
        detail["runtime"] = runtime.rawValue
        detail["outcome"] = entry.outcome
        try? eventLog.append(TeamEvent(
            teamID: team,
            kind: kind,
            detail: detail,
            timestamp: now()
        ))
    }
}

/// Shared spine of the native team-delivery services: coalesces arrivals
/// per worktree, skips waking on quiet-only rows, applies a short fixed
/// coalesce window to normal automated system wake rows (cancelled
/// immediately on peer or urgent arrival), selects the agent of the
/// transport's runtime that owns the earliest resolvable wake row, offers
/// it every row it may consume (piggybacking deliverable quiet rows in
/// chronological order), and acknowledges only what the transport reports
/// consumed.
actor TeamDeliveryPipeline<Transport: TeamDeliveryTransport> {
    private struct DeliveryKey: Hashable, Sendable {
        let team: String
        let worktree: String
    }

    /// Remaining rows from an already-woken batch after a partial transport
    /// acknowledgement (e.g., Claude peer delivery splitting `[wake, quiet]`
    /// into separate per-sender frames). Keeping the selected agent and
    /// unacknowledged IDs across follow-up passes prevents trailing quiet
    /// rows from stranding once the leading wake prefix is acknowledged.
    private struct CarriedBatch {
        let agentID: TeamAgentIdentity
        let remainingIDs: Set<String>
    }

    private enum DeliveryPassResult {
        case stopped
        case advanced(carriedBatch: CarriedBatch?)
    }

    static var defaultSystemEventCoalesceDelay: Duration { .seconds(2) }

    private let inbox: TeamInbox
    private let presenceRecords: @Sendable () -> [TeamPresenceRecord]
    private let isReachable: @Sendable (TeamPresenceRecord) -> Bool
    private let wakeBeforeDelivery: @Sendable (String) -> Bool
    private let logger: TeamDeliveryEventLogger
    private let transport: Transport
    private let systemEventCoalesceDelay: Duration
    private let coalesceSleep: @Sendable (Duration) async throws -> Void
    private var inFlight: Set<DeliveryKey> = []
    private var dirty: Set<DeliveryKey> = []
    private var coalesceWaiters: [DeliveryKey: Task<Void, Never>] = [:]

    init(
        inbox: TeamInbox,
        presenceRecords: @escaping @Sendable () -> [TeamPresenceRecord],
        isReachable: @escaping @Sendable (TeamPresenceRecord) -> Bool,
        wakeBeforeDelivery: @escaping @Sendable (String) -> Bool,
        logger: TeamDeliveryEventLogger,
        transport: Transport,
        systemEventCoalesceDelay: Duration = .seconds(2),
        coalesceSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.inbox = inbox
        self.presenceRecords = presenceRecords
        self.isReachable = isReachable
        self.wakeBeforeDelivery = wakeBeforeDelivery
        self.logger = logger
        self.transport = transport
        self.systemEventCoalesceDelay = systemEventCoalesceDelay
        self.coalesceSleep = coalesceSleep
    }

    /// @spec TEAM-11.12
    func onMessageArrival(team: String, worktree: String) async {
        let key = DeliveryKey(team: team, worktree: worktree)
        guard inFlight.insert(key).inserted else {
            dirty.insert(key)
            if let waiter = coalesceWaiters[key],
               hasImmediateWakePending(team: team, worktree: worktree) {
                waiter.cancel()
            }
            return
        }
        defer { inFlight.remove(key) }
        var allowCoalesce = true
        var alreadyWoken = false
        var carriedBatch: CarriedBatch?
        repeat {
            dirty.remove(key)
            let result = await deliverOnce(
                team: team,
                worktree: worktree,
                allowCoalesce: allowCoalesce,
                alreadyWoken: alreadyWoken,
                carriedBatch: carriedBatch
            )
            allowCoalesce = false
            switch result {
            case .advanced(let nextCarried):
                alreadyWoken = true
                carriedBatch = nextCarried
            case .stopped:
                carriedBatch = nil
                if dirty.remove(key) == nil { return }
            }
        } while true
    }

    /// Cancels an active system-event coalesce wait for `(team, worktree)` if
    /// an immediate (peer or urgent) wake row is now pending, without starting
    /// a new delivery pass. Used by decoupled pollers to nudge an in-flight
    /// coalesce wait on a subsequent tick without serializing on it.
    func cancelCoalesceIfImmediateWakePending(team: String, worktree: String) {
        let key = DeliveryKey(team: team, worktree: worktree)
        guard let waiter = coalesceWaiters[key],
              hasImmediateWakePending(team: team, worktree: worktree) else {
            return
        }
        dirty.insert(key)
        waiter.cancel()
    }

    private func deliverOnce(
        team: String,
        worktree: String,
        allowCoalesce: Bool,
        alreadyWoken: Bool,
        carriedBatch: CarriedBatch?
    ) async -> DeliveryPassResult {
        let storedUnread: [TeamInboxMessage]
        do {
            storedUnread = try inbox.worktreePendingMessages(
                teamID: team,
                recipientWorktree: worktree
            )
        } catch {
            // Every transport is fanned for every arrival; a transport that
            // can never serve this worktree stays silent about its inbox.
            if transport.mayServe(worktreeRecords(team: team, worktree: worktree)) {
                logger.log(team: team, worktree: worktree, .init(outcome: "error_inbox_read"))
            }
            return .stopped
        }
        guard !storedUnread.isEmpty else { return .stopped }

        // TEAM-11.15: quiet-only pending rows never wake the worktree or
        // contact native transports; they ride along on the next wake or turn.
        // Rows remaining from an already-woken batch after a partial ack stay
        // eligible so trailing quiet suffixes drain before the loop parks.
        let hasCarriedRows = carriedBatch.map { batch in
            storedUnread.contains { batch.remainingIDs.contains($0.id) }
        } ?? false
        guard storedUnread.contains(where: { !$0.isQuiet }) || hasCarriedRows else { return .stopped }

        let records = worktreeRecords(team: team, worktree: worktree)
        guard transport.mayServe(records) else { return .stopped }
        if !alreadyWoken {
            guard wakeBeforeDelivery(worktree) else { return .stopped }
        }

        // Every native transport and the hook-side default-agent computation
        // must share one reachability view: if they diverge, an untargeted
        // head row is double-sent or claimed by none and the queue wedges.
        // Finish any carried-over woken batch while its agent stays reachable;
        // otherwise select exclusively from wake rows so a quiet row for this
        // runtime cannot hijack a wake row targeted to a different runtime.
        let directory = TeamAgentDirectory(records: records, isReachable: isReachable)
        let allUnread = TeamAgentDirectory.followingLaunches(storedUnread, records: records)
        let wakeRows = allUnread.filter { !$0.isQuiet }
        let runtime = transport.runtime
        let selected: TeamAgentDescriptor?
        let activeCarriedBatch: CarriedBatch?
        if let carriedBatch,
           hasCarriedRows,
           let carriedAgent = directory.agents.first(where: {
               $0.id == carriedBatch.agentID && $0.runtime == runtime && $0.isReachable
           }) {
            selected = carriedAgent
            activeCarriedBatch = carriedBatch
        } else {
            activeCarriedBatch = nil
            selected = wakeRows.lazy.compactMap { message -> TeamAgentDescriptor? in
                let targetRuntime = message.to.runtime.flatMap(TeamHookRuntime.init(rawValue:))
                let candidate = try? directory.resolve(
                    worktreePath: worktree,
                    runtime: targetRuntime,
                    explicitAgentID: message.to.agentID
                )
                return candidate?.runtime == runtime ? candidate : nil
            }.first
        }
        guard let selected else {
            if !wakeRows.isEmpty {
                logger.log(
                    team: team,
                    worktree: worktree,
                    .init(outcome: transport.unresolvedOutcome(in: directory))
                )
            }
            return .stopped
        }

        let defaultAgent = try? directory.resolve(worktreePath: worktree, explicitAgentID: nil)
        let pending = TeamInbox.runtimeDeliverableMessages(
            allUnread,
            runtime: runtime.rawValue,
            agentID: selected.id.rawValue,
            acceptsUntargeted: defaultAgent?.id == selected.id
        )
        let hasCarriedInPending = activeCarriedBatch.map { batch in
            pending.contains { batch.remainingIDs.contains($0.id) }
        } ?? false
        guard pending.isEmpty || pending.contains(where: { !$0.isQuiet }) || hasCarriedInPending else {
            return .stopped
        }

        // TEAM-11.16: coalesce rapid normal-priority automated system wake
        // rows across a fixed window; peer-authored or urgent wake rows
        // deliverable to any reachable agent of this runtime deliver
        // immediately (and cancel an active coalesce wait).
        if allowCoalesce,
           systemEventCoalesceDelay > .zero,
           !pending.isEmpty,
           !containsImmediateWake(
               in: allUnread,
               worktree: worktree,
               directory: directory,
               defaultAgent: defaultAgent
           ) {
            let key = DeliveryKey(team: team, worktree: worktree)
            await waitForSystemEventCoalesce(key: key)
            guard !Task.isCancelled else { return .stopped }
            dirty.remove(key)
            return await deliverOnce(
                team: team,
                worktree: worktree,
                allowCoalesce: false,
                alreadyWoken: true,
                carriedBatch: nil
            )
        }

        let offer: [TeamInboxMessage]
        let reservationToken: UUID?
        if pending.isEmpty {
            offer = []
            reservationToken = nil
        } else {
            do {
                let reservation = try inbox.reservePendingMessages(
                    teamID: team,
                    worktree: worktree,
                    messageIDs: pending.map(\.id)
                )
                let surviving = pending.filter { reservation.survivingIDs.contains($0.id) }
                let survivingHasCarried = activeCarriedBatch.map { batch in
                    surviving.contains { batch.remainingIDs.contains($0.id) }
                } ?? false
                guard !surviving.isEmpty,
                      surviving.contains(where: { !$0.isQuiet }) || survivingHasCarried else {
                    inbox.releasePendingReservation(teamID: team, worktree: worktree, token: reservation.token)
                    return .stopped
                }
                offer = surviving
                reservationToken = reservation.token
            } catch {
                logger.log(team: team, worktree: worktree, .init(outcome: "error_inbox_read"))
                return .stopped
            }
        }
        defer {
            if let reservationToken {
                inbox.releasePendingReservation(teamID: team, worktree: worktree, token: reservationToken)
            }
        }

        switch await transport.deliver(offer, to: selected, team: team, worktree: worktree) {
        case .pending(let entry):
            if let entry { logger.log(team: team, worktree: worktree, entry) }
            return .stopped
        case .acknowledged(let ids, var entry):
            // An empty acknowledgement is no progress; reporting it as an
            // advance would spin the arrival loop forever.
            guard !ids.isEmpty else {
                logger.log(team: team, worktree: worktree, entry)
                return .stopped
            }
            entry.detail["messageIDs"] = ids.joined(separator: ",")
            do {
                try inbox.acknowledgeMessages(teamID: team, worktree: worktree, messageIDs: ids)
            } catch {
                entry.outcome = "error_watermark_write"
                entry.detail["error"] = String(describing: error)
                logger.log(team: team, worktree: worktree, entry)
                return .stopped
            }
            logger.log(team: team, worktree: worktree, entry)
            let acked = Set(ids)
            let remainingIDs = Set(offer.compactMap { acked.contains($0.id) ? nil : $0.id })
            let nextCarried = remainingIDs.isEmpty
                ? nil
                : CarriedBatch(agentID: selected.id, remainingIDs: remainingIDs)
            return .advanced(carriedBatch: nextCarried)
        }
    }

    private func waitForSystemEventCoalesce(key: DeliveryKey) async {
        let delay = systemEventCoalesceDelay
        let coalesceSleep = coalesceSleep
        guard delay > .zero else { return }
        let waiter = Task<Void, Never> {
            _ = try? await coalesceSleep(delay)
        }
        coalesceWaiters[key] = waiter
        await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            waiter.cancel()
        }
        if coalesceWaiters[key] == waiter {
            coalesceWaiters.removeValue(forKey: key)
        }
    }

    private func hasImmediateWakePending(team: String, worktree: String) -> Bool {
        guard let allUnread = try? inbox.worktreePendingMessages(
            teamID: team,
            recipientWorktree: worktree
        ) else {
            return false
        }
        let records = worktreeRecords(team: team, worktree: worktree)
        let directory = TeamAgentDirectory(records: records, isReachable: isReachable)
        let defaultAgent = try? directory.resolve(worktreePath: worktree, explicitAgentID: nil)
        return containsImmediateWake(
            in: TeamAgentDirectory.followingLaunches(allUnread, records: records),
            worktree: worktree,
            directory: directory,
            defaultAgent: defaultAgent
        )
    }

    private func containsImmediateWake(
        in messages: [TeamInboxMessage],
        worktree: String,
        directory: TeamAgentDirectory,
        defaultAgent: TeamAgentDescriptor?
    ) -> Bool {
        let runtime = transport.runtime
        return messages.contains { message in
            guard !message.isQuiet, !message.from.isSystem || message.priority == .urgent else {
                return false
            }
            let targetRuntime = message.to.runtime.flatMap(TeamHookRuntime.init(rawValue:))
            guard let candidate = try? directory.resolve(
                worktreePath: worktree,
                runtime: targetRuntime,
                explicitAgentID: message.to.agentID
            ), candidate.runtime == runtime else {
                return false
            }
            return TeamInbox.isDeliverable(
                message,
                toRuntime: runtime.rawValue,
                agentID: candidate.id.rawValue,
                acceptsUntargeted: defaultAgent?.id == candidate.id
            )
        }
    }

    private func worktreeRecords(team: String, worktree: String) -> [TeamPresenceRecord] {
        presenceRecords().filter { $0.teamID == team && $0.worktree == worktree }
    }
}
