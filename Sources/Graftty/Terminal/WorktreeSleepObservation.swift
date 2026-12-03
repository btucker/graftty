import Darwin
import Foundation
import GrafttyKit

/// A detached scoring pass reads the shells and verifies child processes across all candidates.
/// Immediately before suspension the controller repeats the checks for the one candidate.
struct WorktreeSleepObservation: Sendable {
    var shells: [SleepProcessSample] = []
    var jobs: [SleepProcessIdentity] = []
    var eligible = true

    static func read(_ candidates: [String: [String]], launcher: ZmxLauncher,
                     coordinator: WorktreeSleepCoordinator, forAdmission: Bool = false) -> [String: Self] {
        var result: [String: Self] = [:]
        let available = launcher.isAvailable
        for (path, sessions) in candidates {
            var observation = Self()
            for session in sessions {
                guard available, let pid = ZmxPIDLookup.shellPID(logFile: launcher.logFile(forSession: session), sessionName: session),
                      let sample = SleepProcessReader.sample(pid: pid),
                      SleepProcessReader.ownedShell(pid: pid, sessionSocket: launcher.zmxDir.appendingPathComponent(session),
                                                   zmxExecutable: launcher.executable) else { observation.eligible = false; continue }
                observation.shells.append(sample)
                if !ShellSleepActivity.isAtPrompt(file: ShellSleepActivity.file(directory: launcher.zmxDir, session: session),
                    identity: sample.identity, minimumBoundary: coordinator.lastInputBoundary(session: session)) {
                    observation.eligible = false
                }
            }
            if SleepKeepAwakeRegistration.hasLiveRegistration(path: path) { observation.eligible = false }
            result[path] = observation
        }
        return checkJobs(result, descendants: { roots in
            // A fresh direct-child check suffices for a job-free shell. If there
            // are jobs, collect descendant identities so escaped jobs stay tracked.
            if forAdmission, roots.allSatisfy({ directChildCount($0) == 0 }) {
                return Dictionary(roots.map { ($0, [$0]) }, uniquingKeysWith: { first, _ in first })
            }
            return ProcessTreeWalker().descendants(rootedAt: roots)
        }, directChildren: directChildCount)
    }

    static func checkJobs(_ observations: [String: Self], descendants: ([Int32]) -> [Int32: [Int32]],
                          directChildren: (Int32) -> Int32) -> [String: Self] {
        let roots = observations.values.flatMap { $0.shells.map(\.identity.pid) }
        let subtrees = roots.isEmpty ? [:] : descendants(roots)
        return observations.mapValues { input in
            var observation = input
            for shell in input.shells {
                let root = shell.identity.pid
                guard let subtree = subtrees[root], subtree.contains(root) else { observation.eligible = false; continue }
                for pid in subtree where pid != root {
                    observation.eligible = false
                    if let child = SleepProcessReader.sample(pid: pid) { observation.jobs.append(child.identity) }
                }
                if directChildren(root) != 0 { observation.eligible = false }
            }
            return observation
        }
    }

    private static func directChildCount(_ pid: Int32) -> Int32 {
        var child: Int32 = 0
        return proc_listchildpids(pid, &child, Int32(MemoryLayout<Int32>.size))
    }
}
