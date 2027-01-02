import Foundation
import GrafttyKit
import GrafttyProtocol
import Observation

@MainActor @Observable
final class ComputeCoordinator {
    typealias Peer = RemoteMacConnectionSummary.ID
    private let journal = ComputeJournal(directory: AppState.defaultDirectory)
    private var jobs: [UUID: ComputeReceipt] = [:]
    private var results: [UUID: ComputeResult] = [:]

    @ObservationIgnored private var sampling: Task<Void, Never>?
    @ObservationIgnored private var pressure = ComputePressure()
    @ObservationIgnored private var probes = Set<Peer>()
    @ObservationIgnored private var capacity: [Peer: (origins: Set<String>, measured: Double)] = [:]
    @ObservationIgnored private var hints = ComputeHints()
    @ObservationIgnored private var asking = false
    @ObservationIgnored private var affinity: [UUID: Peer] = [:]
    @ObservationIgnored private var completed: [UUID] = []
    func restore(router: SocketRequestRouter) async {
        guard let pending = try? await journal.pending() else { return }
        for (id, receipt) in pending where jobs[id] == nil {
            guard let tree = router.state.repos.lazy.flatMap(\.worktrees).first(where: { $0.id == receipt.worktree }) else {
                try? await journal.finish(id)
                continue
            }
            jobs[id] = receipt
            Task { await follow(id, path: tree.path, router: router) }
        }
    }

    private var now: Double { Date().timeIntervalSince1970 }
    @ObservationIgnored lazy var permissions: ComputePermissions = {
        guard let local = try? AppServices.localRemoteDeviceID(),
              let key = try? AppServices.conversationBackupClientKey() else {
            // Never reuse a previous device's consent if identity loading failed.
            return ComputePermissions(localIdentity: UUID().uuidString)
        }
        return ComputePermissions(localIdentity: local.value + RemoteIdentityFingerprint(of: key).display)
    }()

    func startSampling(model: RemoteMacsModel) {
        guard sampling == nil else { return }
        sampling = Task { [weak self, weak model] in
            let sampler = HostResourceSampler()
            while !Task.isCancelled {
                let sample = await sampler.sample(diskPath: NSTemporaryDirectory(), activeWorktrees: 0, pendingOperations: 0)
                guard let model else { return }
                self?.observe(sample, model: model)
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    // Keep network I/O off the synchronous hook path. The probe discloses no
    // local project metadata. Admission repeats the capacity check at dispatch.
    private func observe(_ sample: HostResourceSnapshot, model: RemoteMacsModel) {
        pressure.observe(cpu: sample.cpuUtilization, memoryPressure: HostResourceSampler.memoryPressure,
                         at: sample.sampledAt)
        guard pressure.busy(at: now) else { capacity.removeAll(); return }
        for host in model.savedRemoteMacs {
            let peer = Peer(deviceID: host.id, fingerprint: host.fingerprint)
            guard !permissions.blocked(peer), connected(peer, model: model),
                  now - (capacity[peer]?.measured ?? 0) >= 15,
                  probes.insert(peer).inserted else { continue }
            Task {
                defer { probes.remove(peer) }
                let reply = await send(.probe, to: peer, model: model)
                guard pressure.busy(at: now) else { return }
                if case .available(let origins, _, _) = reply {
                    capacity[peer] = (Set(origins), now)
                } else {
                    capacity[peer] = ([], now)
                }
            }
        }
    }

    func status(for peer: Peer) -> String? {
        if jobs.contains(where: { $0.value.peer == peer && results[$0.key] == nil }) { return "Providing extra compute" }
        return permissions.enabled(peer) ? "Compute Expansion · Ready when needed" : nil
    }

    func hook(_ request: TeamHookRequest, repo: RepoEntry, model: RemoteMacsModel, output: String) -> String {
        let available = pressure.busy(at: now) && repo.isGitTracked && model.savedRemoteMacs.contains { mac in
            let peer = Peer(deviceID: mac.id, fingerprint: mac.fingerprint)
            guard model.connectionState(for: RemoteMacIdentity(mac)) == .connected,
                  let origin = repo.originKey, !permissions.blocked(peer),
                  let sample = capacity[peer], now - sample.measured <= 25, sample.origins.contains(origin)
            else { return false }
            return pressure.canAsk(at: now) || permissions.allows(peer, project: repo.id, origin: origin)
        }
        return hints.update(request, available: available, output: output)
    }

    private func connected(_ peer: Peer, model: RemoteMacsModel) -> Bool {
        model.savedRemoteMacs.contains { $0.id == peer.deviceID && $0.fingerprint == peer.fingerprint }
            && model.connectionState(for: RemoteMacIdentity(id: peer.deviceID, fingerprint: peer.fingerprint)) == .connected
    }

    private func send(_ request: ComputeRequest, to peer: Peer, model: RemoteMacsModel) async -> ComputeReply? {
        guard connected(peer, model: model),
              case .compute(let reply) = try? await model.sendWorktreeManagement(
                identity: .init(id: peer.deviceID, fingerprint: peer.fingerprint), request: .compute(request))
        else { return nil }
        return reply
    }

    func submit(_ offer: ComputeOffer, tree: WorktreeEntry, repo: RepoEntry, router: SocketRequestRouter) async -> ResponseMessage {
        let model = router.remoteMacsModel
        switch offer {
        case .status(let id):
            guard let job = jobs[id], job.worktree == tree.id else { return .error("Unknown or expired compute job.") }
            if let result = results[id] { return .compute(.finished(result)) }
            return .compute(.running)
        case let .run(directory, arguments, system, architecture, agentID):
            let local = ResponseMessage.compute(.unavailable("No eligible capacity. Nothing started. Use the normal local tool."))
            guard pressure.busy(at: now), !arguments.isEmpty, let origin = repo.originKey,
                  let actual = try? await GitRepositoryOrigin.advertised(repoPath: tree.path), actual.identityKey == origin
            else { return local }
            let root = URL(fileURLWithPath: tree.path).resolvingSymlinksInPath().path
            let cwd = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
            guard cwd == root || cwd.hasPrefix(root + "/") else { return .error("Directory outside caller's worktree.") }
            let relative = String(cwd.dropFirst(root.count + 1))
            func current() -> Bool {
                guard SocketServer.requestIsActive(), !Task.isCancelled, pressure.busy(at: now),
                      let current = router.state.repo(forWorktreePath: tree.path), current.id == repo.id,
                      current.originKey == origin, router.state.worktree(forPath: tree.path)?.id == tree.id else { return false }
                return true
            }
            func rank(_ peer: Peer) -> Int {
                guard permissions.allows(peer, project: repo.id, origin: origin) else { return 2 }
                return affinity[tree.id] == peer ? 0 : 1
            }
            let candidates = model.savedRemoteMacs.map { (Peer(deviceID: $0.id, fingerprint: $0.fingerprint), $0.label) }
                .sorted { rank($0.0) < rank($1.0) }
            for (peer, label) in candidates {
                guard current(), !permissions.blocked(peer), rank(peer) < 2 || pressure.canAsk(at: now),
                      case let .available(origins, os, arch) = await send(.probe, to: peer, model: model),
                      origins.filter({ $0 == origin }).count == 1, system == nil || system == os,
                      architecture == nil || architecture == arch, current() else { continue }
                if !permissions.allows(peer, project: repo.id, origin: origin) {
                    guard !asking, pressure.canAsk(at: now), !permissions.blocked(peer) else { return local }
                    asking = true
                    let prompt = SocketApprovalPrompt.compute(host: label, fingerprint: peer.fingerprint.display, origin: origin)
                    let allowed = await router.requestHostConfirmation(prompt).isApproval
                    asking = false
                    guard current(), connected(peer, model: model) else { return local }
                    guard allowed else { pressure.decline(); return local }
                    permissions.allow(peer, project: repo.id, origin: origin)
                }
                func authorized() -> Bool {
                    current() && permissions.allows(peer, project: repo.id, origin: origin) && connected(peer, model: model)
                }
                guard authorized(), let base = try? await ComputeCheckout.base(at: tree.path), authorized(),
                      case .reserved(let id) = await send(.reserve(origin: origin, base: base, system: system,
                        architecture: architecture), to: peer, model: model), authorized() else { continue }
                guard let snapshot = try? await ComputeCheckout.capture(at: tree.path), snapshot.base == base,
                      (try? await GitRepositoryOrigin.advertised(repoPath: tree.path)?.identityKey) == origin,
                      authorized() else { return local }

                let agent = tree.agents.first { $0.nativeAgentID == agentID && agentID != nil }
                let receipt = ComputeReceipt(peer: peer, worktree: tree.id, snapshot: snapshot.tree,
                                             agentID: agent?.nativeAgentID, assignment: agent?.assignmentID)
                guard jobs[id] == nil else { return local }
                do { try await journal.record(id, receipt: receipt) }
                catch { return .error("Could not save the compute job. Nothing started.") }
                guard authorized() else {
                    try? await journal.finish(id)
                    return local
                }
                jobs[id] = receipt
                let response = await send(.start(id, snapshot, directory: relative, arguments: arguments), to: peer, model: model)
                if case .unavailable = response {
                    jobs[id] = nil
                    try? await journal.finish(id)
                    return local
                }
                affinity[tree.id] = peer
                Task { await follow(id, path: tree.path, router: router) }
                return .compute(.reserved(id))
            }
            return local
        }
    }

    /// Always reconcile with the original host, including when the start response was lost.
    private func follow(_ id: UUID, path: String, router: SocketRequestRouter) async {
        guard let job = jobs[id] else { return }
        let deadline = job.created.addingTimeInterval(7200)
        var outcome: ComputeResult?
        while Date() < deadline && !Task.isCancelled {
            let reply = await send(.status(id), to: job.peer, model: router.remoteMacsModel)
            if case .finished(let result) = reply { outcome = result; break }
            if case .unavailable = reply { break }
            try? await Task.sleep(for: .seconds(reply == nil ? 10 : 2))
        }
        let unknown = "Compute outcome unknown. Do not retry automatically."
        results[id] = outcome ?? .init(exitCode: 125, stdout: Data(), stderr: Data((unknown + "\n").utf8))
        completed.append(id)
        if completed.count > 32 {
            let oldest = completed.removeFirst()
            jobs[oldest] = nil
            results[oldest] = nil
        }
        // Remove the receipt before notifying so recovery never duplicates a message.
        do { try await journal.finish(id) } catch { return }
        guard let native = job.agentID, let assignment = job.assignment,
              let tree = router.state.worktree(forPath: path), tree.id == job.worktree,
              let agent = tree.agents.first(where: {
                  $0.assignmentID == assignment && $0.nativeAgentID == native
              }), [.running, .waiting, .starting].contains(agent.status) else { return }
        let status = outcome.map { "Exit code \($0.exitCode)." } ?? unknown
        let text = "Compute Expansion job \(id) finished for snapshot \(job.snapshot). \(status) Later edits are not covered. Read output with graftty remote run --status \(id)."
        let dispatcher = router.teamEventDispatcher
        let repos = router.state.repos
        _ = try? await OffMainIO.run {
            try dispatcher.dispatchTeamMessage(fromWorktree: path, to: path, text: text,
                priority: .normal, repos: repos, recipientRuntime: agent.provider, recipientAgentID: native)
        }
    }
}
