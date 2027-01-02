// Sources/GrafttyKit/Ports/PortScanner.swift
import Foundation
import GrafttyProtocol

/// @spec PORTS-1.1: While a pane is registered, memory pressure is normal, and either the Mac application is active or a remote observer is connected, the application shall scan its process subtree's TCP listening sockets every two seconds, pausing inactive scans when no remote observer is attached and resuming immediately when the application becomes active or a remote observer connects.
//
/// @spec PORTS-4.3: When a pane is dragged to another worktree, the application shall preserve its registration and binding snapshot (`PaneSlotID` is stable).
//
/// @spec PORTS-4.5: When a pane is registered before its shell PID can be resolved (e.g., the zmx daemon log has not yet written the `pty spawned` line), the application shall record the pane as pending and re-attempt resolution on scan ticks with bounded backoff for persistently absent sessions until it succeeds; once resolved, the pane shall begin participating in scans.
public actor PortScanner {
    private struct PendingRetryState {
        var consecutiveMisses: Int = 0
        var ticksRemaining: Int = 0
    }

    private let socketScanner: any PortSocketScanning
    private let walker: any ProcessTreeWalking
    private var registrations: [PaneSlotID: pid_t] = [:]
    private var pending: [PaneSlotID: PendingRetryState] = [:]
    private var registrationGenerations: [PaneSlotID: UUID] = [:]
    private struct Snapshot {
        let bindings: [PortBinding]
        let listeners: [PortBinding]
    }
    private var snapshots: [PaneSlotID: Snapshot] = [:]
    private var inFlight = false
    private var startedScans = 0
    private var finishedScans = 0
    private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    private var queuedForcedPendingIDs: Set<PaneSlotID> = []

    /// Closure invoked on the main actor whenever a pane's binding set
    /// changes. Wired by `GrafttyApp` to push into `PortBindingsModel`.
    public private(set) var onChange: (@MainActor @Sendable (PaneSlotID, [PortBinding]) -> Void)?

    /// Batched resolver consulted on each tick for due panes registered via
    /// `registerPanePending`. Returns resolved inner-shell PIDs keyed by pane.
    private var batchPIDResolver: (@Sendable ([PaneSlotID]) async -> [PaneSlotID: pid_t])?

    public init(runner: LsofRunner, walker: any ProcessTreeWalking) {
        self.socketScanner = LsofPortSocketScanner(runner: runner)
        self.walker = walker
    }

    public init(socketScanner: any PortSocketScanning, walker: any ProcessTreeWalking = ProcessTreeWalker()) {
        self.socketScanner = socketScanner
        self.walker = walker
    }

    public init() {
        socketScanner = Self.platformSocketScanner()
        walker = ProcessTreeWalker()
    }

    static func platformSocketScanner() -> any PortSocketScanning {
        #if os(Linux)
        LinuxProcSocketScanner()
        #elseif canImport(Darwin)
        DarwinLibprocSocketScanner()
        #else
        LsofPortSocketScanner()
        #endif
    }

    public func setOnChange(_ callback: @escaping @MainActor @Sendable (PaneSlotID, [PortBinding]) -> Void) {
        self.onChange = callback
    }

    public func setPIDResolver(_ resolver: @escaping @Sendable (PaneSlotID) async -> pid_t?) {
        self.batchPIDResolver = { ids in
            var result: [PaneSlotID: pid_t] = [:]
            for id in ids {
                if let pid = await resolver(id), pid > 0 {
                    result[id] = pid
                }
            }
            return result
        }
    }

    public func setBatchPIDResolver(_ resolver: @escaping @Sendable ([PaneSlotID]) async -> [PaneSlotID: pid_t]) {
        self.batchPIDResolver = resolver
    }

    public func registerPane(_ id: PaneSlotID, shellPID: pid_t) {
        guard registrations[id] != shellPID else { return }
        unregisterPane(id)
        registrationGenerations[id] = UUID()
        pending.removeValue(forKey: id)
        registrations[id] = shellPID
    }

    /// PORTS-4.5: Register a pane whose shell PID isn't yet resolvable
    /// (e.g., the zmx daemon hasn't appeared in the live session listing).
    /// The scanner re-attempts resolution via `batchPIDResolver` with bounded
    /// backoff and promotes the pane once it succeeds. Re-registering an
    /// already-pending pane resets its backoff so the next tick retries right away.
    public func registerPanePending(_ id: PaneSlotID) {
        if registrationGenerations[id] != nil {
            if pending[id] != nil {
                pending[id] = PendingRetryState()
            }
            return
        }
        registrationGenerations[id] = UUID()
        pending[id] = PendingRetryState()
    }

    /// Resets retry backoff for a pane that is currently pending resolution
    /// without altering registered or unknown panes.
    public func resetPendingBackoff(for id: PaneSlotID) {
        guard pending[id] != nil else { return }
        pending[id] = PendingRetryState()
    }

    public func unregisterPane(_ id: PaneSlotID) {
        registrationGenerations.removeValue(forKey: id)
        pending.removeValue(forKey: id)
        registrations.removeValue(forKey: id)
        if snapshots.removeValue(forKey: id) != nil {
            let onChange = self.onChange
            Task { @MainActor in onChange?(id, []) }
        }
    }

    public func bindings(for id: PaneSlotID) -> [PortBinding] {
        snapshots[id]?.bindings ?? []
    }

    public func refreshedPorts(for paneIDs: [PaneSlotID]) async -> [WorktreePort] {
        PortBinding.worktreePorts(from: await refreshedBindings(for: paneIDs))
    }

    /// Awaits any in-flight scan or runs a fresh scan across all registered
    /// panes, ensuring `onChange` updates have been delivered on `@MainActor`
    /// before returning.
    public func refreshAll() async {
        if inFlight {
            queuedForcedPendingIDs.formUnion(pending.keys)
            await withCheckedContinuation { scanWaiters.append($0) }
        } else {
            await tick(forcePendingIDs: Set(pending.keys))
        }
    }

    public func refreshedBindings(for paneIDs: [PaneSlotID]) async -> [PortBinding] {
        guard !paneIDs.isEmpty else { return [] }
        let requested = Set(paneIDs)
        if inFlight {
            queuedForcedPendingIDs.formUnion(requested)
            await withCheckedContinuation { scanWaiters.append($0) }
        } else {
            await tick(forcePendingIDs: requested)
        }
        return listenerBindings(for: paneIDs)
    }

    /// Like `refreshedBindings`, but never answers from a scan that began before this call.
    /// Calls that wait at the same time share the next scan.
    public func freshBindings(for paneIDs: [PaneSlotID]) async -> [PortBinding] {
        guard !paneIDs.isEmpty else { return [] }
        let requested = Set(paneIDs)
        let needed = startedScans + 1
        while finishedScans < needed {
            if inFlight {
                queuedForcedPendingIDs.formUnion(requested)
                await withCheckedContinuation { scanWaiters.append($0) }
            } else {
                await tick(forcePendingIDs: requested)
            }
        }
        return listenerBindings(for: paneIDs)
    }

    func listenerBindings(for paneIDs: [PaneSlotID]) -> [PortBinding] {
        paneIDs.flatMap { snapshots[$0]?.listeners ?? [] }
    }

    public func tick() async {
        await tick(forcePendingIDs: [])
    }

    private func tick(forcePendingIDs: Set<PaneSlotID>) async {
        guard !inFlight else { return }
        inFlight = true
        startedScans += 1
        defer {
            inFlight = false
            finishedScans = startedScans
            let waiters = scanWaiters
            scanWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        await runScanPass(forcePendingIDs: forcePendingIDs)

        // If on-demand callers arrived while this scan was in flight and requested
        // backed-off pending panes that are still unresolved, coalesce all of them
        // into one follow-up pass before releasing waiters.
        let followUp = queuedForcedPendingIDs.filter { pending[$0] != nil }
        queuedForcedPendingIDs.removeAll()
        if !followUp.isEmpty {
            await runScanPass(forcePendingIDs: followUp)
        }
    }

    private func runScanPass(forcePendingIDs: Set<PaneSlotID>) async {
        if let resolver = batchPIDResolver, !pending.isEmpty {
            var dueIDs: [PaneSlotID] = []
            for (id, var state) in pending {
                if forcePendingIDs.contains(id) {
                    dueIDs.append(id)
                } else if state.ticksRemaining > 0 {
                    state.ticksRemaining -= 1
                    pending[id] = state
                } else {
                    dueIDs.append(id)
                }
            }
            if !dueIDs.isEmpty {
                let pendingGenerations = registrationGenerations
                let resolved = await resolver(dueIDs)
                for id in dueIDs {
                    guard var state = pending[id],
                          registrationGenerations[id] == pendingGenerations[id] else { continue }
                    if let pid = resolved[id], pid > 0 {
                        pending.removeValue(forKey: id)
                        registrations[id] = pid
                    } else {
                        state.consecutiveMisses += 1
                        state.ticksRemaining = Self.backoffSkipTicks(forMisses: state.consecutiveMisses)
                        pending[id] = state
                    }
                }
            }
        }

        guard !registrations.isEmpty else { return }
        let scanRegistrations = registrations
        let scanGenerations = registrationGenerations
        let roots = Array(scanRegistrations.values)
        let descendantsByRoot = walker.descendants(rootedAt: roots)
        var paneToPIDs: [PaneSlotID: Set<pid_t>] = [:]
        var allPIDs: Set<pid_t> = []
        for (id, shell) in scanRegistrations {
            let descendants = Set(descendantsByRoot[shell] ?? [])
            paneToPIDs[id] = descendants
            allPIDs.formUnion(descendants)
        }
        var changes: [(PaneSlotID, [PortBinding])] = []
        guard !allPIDs.isEmpty else {
            changes = applyEmpty()
            await deliverChanges(changes)
            return
        }
        let rows = await socketScanner.listeningSockets(pids: allPIDs) ?? []
        for (id, pids) in paneToPIDs {
            guard registrations[id] == scanRegistrations[id],
                  registrationGenerations[id] == scanGenerations[id] else { continue }
            let paneRows = rows.filter { pids.contains($0.pid) }
            let bindings = Self.collapse(paneRows)
            if updateSnapshot(id: id, bindings: bindings, listeners: paneRows.map(Self.listenerBinding)) {
                changes.append((id, bindings))
            }
        }
        await deliverChanges(changes)
    }

    /// Three fast initial retries (every 2s tick), then exponential backoff
    /// capped at skipping 15 ticks (~32s cadence) for persistently absent panes.
    private static func backoffSkipTicks(forMisses misses: Int) -> Int {
        switch misses {
        case ...2: return 0
        case 3: return 1
        case 4: return 3
        case 5: return 7
        default: return 15
        }
    }

    private func applyEmpty() -> [(PaneSlotID, [PortBinding])] {
        var changes: [(PaneSlotID, [PortBinding])] = []
        for id in registrations.keys {
            if updateSnapshot(id: id, bindings: []) {
                changes.append((id, []))
            }
        }
        return changes
    }

    @discardableResult
    private func updateSnapshot(id: PaneSlotID, bindings: [PortBinding], listeners: [PortBinding] = []) -> Bool {
        let prev = snapshots[id]?.bindings ?? []
        snapshots[id] = Snapshot(bindings: bindings, listeners: listeners)
        return prev != bindings
    }

    private func deliverChanges(_ changes: [(PaneSlotID, [PortBinding])]) async {
        guard !changes.isEmpty, let onChange = self.onChange else { return }
        await MainActor.run {
            for (id, bindings) in changes {
                onChange(id, bindings)
            }
        }
    }

    static func listenerBinding(_ row: LsofOutputParser.Row) -> PortBinding {
        let host: String
        switch row.address {
        case "*": host = row.isIPv6 ? "::1" : "127.0.0.1"
        case "0.0.0.0": host = "127.0.0.1"
        case "::": host = "::1"
        default: host = row.address
        }
        return PortBinding(port: row.port, scope: scopeFor(address: row.address),
                           processName: row.processName, pid: row.pid, host: host, targetHost: targetFor(address: row.address))
    }

    /// Dedupe rows by `(port, scope)` after broadening scope when *any*
    /// row for that pid+port is non-loopback. Choose lowest PID for ties.
    static func collapse(_ rows: [LsofOutputParser.Row]) -> [PortBinding] {
        struct Key: Hashable { let pid: pid_t; let port: UInt16 }
        var perPidPort: [Key: (scope: BindScope, name: String, host: String, target: String?)] = [:]
        for row in rows {
            let key = Key(pid: row.pid, port: row.port)
            let scope = scopeFor(address: row.address)
            let host = listenerBinding(row).host
            if let existing = perPidPort[key] {
                let merged: BindScope = (existing.scope == .lan || scope == .lan) ? .lan : .loopback
                let preferredHost = min(existing.host, host)
                perPidPort[key] = (merged, existing.name, preferredHost,
                                   [existing.target, targetFor(address: row.address)].compactMap { $0 }.sorted().first)
            } else {
                perPidPort[key] = (scope, row.processName, host, targetFor(address: row.address))
            }
        }
        struct GKey: Hashable { let port: UInt16; let scope: BindScope }
        var grouped: [GKey: PortBinding] = [:]
        for (key, value) in perPidPort {
            let gk = GKey(port: key.port, scope: value.scope)
            let candidate = PortBinding(
                port: key.port,
                scope: value.scope,
                processName: value.name,
                pid: key.pid,
                host: value.host,
                targetHost: value.target
            )
            if let existing = grouped[gk] {
                if candidate.pid < existing.pid {
                    grouped[gk] = candidate
                }
            } else {
                grouped[gk] = candidate
            }
        }
        return grouped.values.sorted { $0.port == $1.port ? $0.scope.rawValue < $1.scope.rawValue : $0.port < $1.port }
    }

    static func scopeFor(address: String) -> BindScope {
        address == "::1" || isIPv4Loopback(address) ? .loopback : .lan
    }

    private static func isIPv4Loopback(_ address: String) -> Bool {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts[0] == "127" && parts.allSatisfy { UInt8($0) != nil }
    }

    private static func targetFor(address: String) -> String? {
        if address == "::1" || isIPv4Loopback(address) { return address }
        if address == "::" { return "::1" }
        if address == "0.0.0.0" || address == "*" { return "127.0.0.1" }
        return nil
    }
}
