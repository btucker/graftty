import Foundation
import GrafttyProtocol

public extension HeadlessHostRuntime {
    /// Poll independently of Git metadata. Only currently running, live zmx
    /// sessions can contribute listeners to the wire snapshot.
    func refreshPortBindings(waitForCurrent: Bool = false) async {
        if portScanInFlight {
            if waitForCurrent { await withCheckedContinuation { portScanWaiters.append($0) } }
            return
        }
        portScanInFlight = true
        defer {
            portScanInFlight = false
            portScanWaiters.forEach { $0.resume() }
            portScanWaiters.removeAll()
        }
        let desired = currentPortSessions()
        guard !desired.isEmpty else {
            if !registeredPortSessions.isEmpty {
                for slot in registeredPortSessions.keys {
                    await portScanner.unregisterPane(slot)
                }
                registeredPortSessions.removeAll()
            }
            if !portBindingsByPane.isEmpty { portBindingsByPane.removeAll() }
            if !portBindingSessions.isEmpty { portBindingSessions.removeAll() }
            logPIDCache.removeAll()
            return
        }
        let pids: [PaneSlotID: Int32]
        if let inventory = try? await terminals.sessionInventory() {
            // Live daemons report both session names and shell PIDs in a single
            // `zmx list` call, avoiding a second `zmx list` subprocess
            // and skipping daemon log reads when PIDs are already present.
            var resolved: [PaneSlotID: Int32] = [:]
            var missing: [(PaneSlotID, String)] = []
            for (slot, session) in desired where inventory.sessions.contains(session) {
                if let pid = inventory.pids[session], pid > 0 {
                    resolved[slot] = pid
                } else {
                    missing.append((slot, session))
                }
            }
            if !missing.isEmpty {
                let launcher = self.launcher
                let cache = self.logPIDCache
                let fallback = await Task.detached(priority: .utility) {
                    var result: [PaneSlotID: Int32] = [:]
                    for (slot, session) in missing {
                        if let pid = cache.shellPID(logFile: launcher.logFile(forSession: session), sessionName: session), pid > 0 {
                            result[slot] = pid
                        }
                    }
                    return result
                }.value
                for (slot, pid) in fallback { resolved[slot] = pid }
            }
            logPIDCache.retain(sessions: inventory.sessions)
            pids = resolved
        } else {
            let live = (try? await terminals.sessions()) ?? []
            let launcher = self.launcher
            let cache = self.logPIDCache
            pids = await Task.detached(priority: .utility) {
                var result: [PaneSlotID: Int32] = [:]
                for (slot, session) in desired where live.contains(session) {
                    if let pid = cache.shellPID(logFile: launcher.logFile(forSession: session), sessionName: session), pid > 0 {
                        result[slot] = pid
                    }
                }
                cache.retain(sessions: live)
                return result
            }.value
        }
        let current = currentPortSessions()
        for slot in registeredPortSessions.keys where current[slot] != registeredPortSessions[slot] {
            await portScanner.unregisterPane(slot)
        }
        for (slot, session) in desired where current[slot] == session {
            if let pid = pids[slot] {
                await portScanner.registerPane(slot, shellPID: pid)
            } else {
                await portScanner.unregisterPane(slot)
            }
        }
        registeredPortSessions = current.filter { desired[$0.key] == $0.value && pids[$0.key] != nil }
        await portScanner.tick()
        let latest = currentPortSessions()
        var bindings: [PaneSlotID: [PortBinding]] = [:]
        for (slot, session) in desired where latest[slot] == session {
            bindings[slot] = await portScanner.bindings(for: slot)
        }
        portBindingsByPane = bindings
        portBindingSessions = desired
    }
}

extension HeadlessHostRuntime {
    func currentPortSessions() -> [PaneSlotID: String] {
        var result: [PaneSlotID: String] = [:]
        for repo in state.repos {
            for worktree in repo.worktrees where worktree.state == .running {
                for slot in worktree.splitTree.allLeaves {
                    if let session = worktree.paneSessions[slot] { result[slot] = launcher.sessionName(for: session) }
                }
            }
        }
        return result
    }

    func wirePortBindings(for worktree: WorktreeEntry) -> [String: [PortBinding]] {
        guard worktree.state == .running else { return [:] }
        var result: [String: [PortBinding]] = [:]
        for slot in worktree.splitTree.allLeaves {
            guard let session = worktree.paneSessions[slot] else { continue }
            let name = launcher.sessionName(for: session)
            result[name] = portBindingSessions[slot] == name ? (portBindingsByPane[slot] ?? []) : []
        }
        return result
    }
}

extension HeadlessHostRuntime {
    public nonisolated var worktreeListeners: WorktreeListeners {
        WorktreeListeners(find: { [weak self] path in await self?.runningListeners(inWorktree: path) })
    }

    private func hasUnregisteredPane(inWorktree path: String) -> Bool {
        let sessions = currentPortSessions()
        return state.worktree(forPath: path)?.splitTree.allLeaves.contains { registeredPortSessions[$0] != sessions[$0] } ?? false
    }

    private func runningListeners(inWorktree path: String) async -> WorktreeListeners.Running? {
        // A refresh that is already running may have begun before the pane's shell.
        for _ in 0..<2 where hasUnregisteredPane(inWorktree: path) { await refreshPortBindings(waitForCurrent: true) }
        guard let worktree = state.worktree(forPath: path), worktree.state == .running else { return nil }
        let sessions = currentPortSessions()
        let slots = worktree.splitTree.allLeaves.filter { sessions[$0] != nil && registeredPortSessions[$0] == sessions[$0] }
        let bindings = await portScanner.freshBindings(for: slots)
        let latest = currentPortSessions()
        guard state.worktree(forPath: path)?.id == worktree.id,
              slots.allSatisfy({ latest[$0] == sessions[$0] }) else { return nil }
        return .init(worktreeID: worktree.id, bindings: bindings)
    }
}
