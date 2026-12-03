// Sources/GrafttyKit/Ports/PortScanner.swift
import Foundation
import GrafttyProtocol

/// @spec PORTS-1.1: While a pane is registered and memory pressure is normal, the application shall scan its process subtree's TCP listening sockets every two seconds, including while the Mac application is inactive.
//
/// @spec PORTS-4.3: When a pane is dragged to another worktree, the application shall preserve its registration and binding snapshot (`PaneSlotID` is stable).
//
/// @spec PORTS-4.5: When a pane is registered before its shell PID can be resolved, the application shall record it as pending and re-attempt resolution on each scan tick.
public actor PortScanner {
    private let socketScanner: any PortSocketScanning
    private let walker: any ProcessTreeWalking
    private var registrations: [PaneSlotID: pid_t] = [:]
    private var pending: Set<PaneSlotID> = []
    private var registrationGenerations: [PaneSlotID: UUID] = [:]
    private struct Snapshot {
        let bindings: [PortBinding]
        let listeners: [PortBinding]
    }
    private var snapshots: [PaneSlotID: Snapshot] = [:]
    private var inFlight = false
    private var scanWaiters: [CheckedContinuation<Void, Never>] = []

    /// Closure invoked on the main actor whenever a pane's binding set
    /// changes. Wired by `GrafttyApp` to push into `PortBindingsModel`.
    public private(set) var onChange: (@MainActor @Sendable (PaneSlotID, [PortBinding]) -> Void)?

    /// Resolver consulted on each tick for panes registered via
    /// `registerPanePending`. Returns the inner-shell PID if it is now
    /// resolvable, or `nil` if the call should be re-attempted next tick.
    private var pidResolver: (@Sendable (PaneSlotID) async -> pid_t?)?

    public init(runner: LsofRunner, walker: any ProcessTreeWalking) {
        self.socketScanner = LsofPortSocketScanner(runner: runner)
        self.walker = walker
    }

    public init(socketScanner: any PortSocketScanning, walker: any ProcessTreeWalking = ProcessTreeWalker()) {
        self.socketScanner = socketScanner
        self.walker = walker
    }

    public init() {
        #if os(Linux)
        socketScanner = LinuxProcSocketScanner()
        #else
        socketScanner = LsofPortSocketScanner()
        #endif
        walker = ProcessTreeWalker()
    }

    public func setOnChange(_ callback: @escaping @MainActor @Sendable (PaneSlotID, [PortBinding]) -> Void) {
        self.onChange = callback
    }

    public func setPIDResolver(_ resolver: @escaping @Sendable (PaneSlotID) async -> pid_t?) {
        self.pidResolver = resolver
    }

    public func registerPane(_ id: PaneSlotID, shellPID: pid_t) {
        guard registrations[id] != shellPID else { return }
        unregisterPane(id)
        registrationGenerations[id] = UUID()
        pending.remove(id)
        registrations[id] = shellPID
    }

    /// PORTS-4.5: Register a pane whose shell PID isn't yet resolvable
    /// (e.g., the zmx daemon hasn't written its `pty spawned` log line).
    /// The scanner re-attempts resolution via `pidResolver` on each tick
    /// and promotes the pane to a normal registration once it succeeds.
    public func registerPanePending(_ id: PaneSlotID) {
        guard registrationGenerations[id] == nil else { return }
        registrationGenerations[id] = UUID()
        pending.insert(id)
    }

    public func unregisterPane(_ id: PaneSlotID) {
        registrationGenerations.removeValue(forKey: id)
        pending.remove(id)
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

    public func refreshedBindings(for paneIDs: [PaneSlotID]) async -> [PortBinding] {
        guard !paneIDs.isEmpty else { return [] }
        if inFlight {
            await withCheckedContinuation { scanWaiters.append($0) }
        } else {
            await tick()
        }
        return paneIDs.flatMap { snapshots[$0]?.listeners ?? [] }
    }

    public func tick() async {
        guard !inFlight else { return }
        inFlight = true
        defer {
            inFlight = false
            let waiters = scanWaiters
            scanWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        if let resolver = pidResolver, !pending.isEmpty {
            let pendingGenerations = registrationGenerations
            for id in pending {
                if let pid = await resolver(id), pid > 0 {
                    guard pending.contains(id),
                          registrationGenerations[id] == pendingGenerations[id] else { continue }
                    pending.remove(id)
                    registrations[id] = pid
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
        guard !allPIDs.isEmpty else {
            applyEmpty()
            return
        }
        let rows = await socketScanner.listeningSockets(pids: allPIDs) ?? []
        for (id, pids) in paneToPIDs {
            guard registrations[id] == scanRegistrations[id],
                  registrationGenerations[id] == scanGenerations[id] else { continue }
            let paneRows = rows.filter { pids.contains($0.pid) }
            let bindings = Self.collapse(paneRows)
            updateSnapshot(id: id, bindings: bindings, listeners: paneRows.map(Self.listenerBinding))
        }
    }

    private func applyEmpty() {
        for id in registrations.keys {
            updateSnapshot(id: id, bindings: [])
        }
    }

    private func updateSnapshot(id: PaneSlotID, bindings: [PortBinding], listeners: [PortBinding] = []) {
        let prev = snapshots[id]?.bindings ?? []
        snapshots[id] = Snapshot(bindings: bindings, listeners: listeners)
        guard prev != bindings else { return }
        let onChange = self.onChange
        Task { @MainActor in onChange?(id, bindings) }
    }

    private static func listenerBinding(_ row: LsofOutputParser.Row) -> PortBinding {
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
