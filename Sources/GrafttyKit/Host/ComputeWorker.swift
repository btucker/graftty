import Foundation
import GrafttyProtocol

/// @spec REMOTE-13.92
/// While a paired host has a compute reservation, the application shall reject competing reservations and only return a job’s result to its authenticated owner.
struct ComputeReservations {
    typealias Owner = RemoteMacConnectionSummary.ID
    private struct Slot {
        let id: UUID
        let owner: Owner
        let repository: String
        let expiry: Double
        var running = false
    }
    private var slot: Slot?
    private var completed: [(id: UUID, owner: Owner, result: ComputeResult)] = []

    func available(at now: Double) -> Bool {
        guard let slot else { return true }
        return !slot.running && now >= slot.expiry
    }
    mutating func reserve(owner: Owner, repository: String, now: Double) -> UUID? {
        guard available(at: now) else { return nil }
        let id = UUID()
        slot = Slot(id: id, owner: owner, repository: repository, expiry: now + 45)
        return id
    }
    mutating func start(_ id: UUID, owner: Owner, now: Double) -> String? {
        guard let current = slot, current.owner == owner, current.id == id,
              !current.running, current.expiry > now else { return nil }
        slot?.running = true
        return current.repository
    }
    mutating func finish(_ id: UUID, result: ComputeResult) {
        guard let current = slot, current.id == id, current.running else { return }
        completed.append((id, current.owner, result))
        if completed.count > 32 { completed.removeFirst() }
        slot = nil
    }
    func status(_ id: UUID, owner: Owner) -> ComputeReply? {
        if let slot, slot.id == id, slot.owner == owner, slot.running { return .running }
        return completed.first { $0.id == id && $0.owner == owner }.map { .finished($0.result) }
    }
}

/// One slot per process across all direct connections. A lost start reply is
/// reconciled by status. Neither a replay nor a restart can mint the same ID.
@MainActor public final class ComputeWorker {
    public static let shared = ComputeWorker()
    private var slots = ComputeReservations()
    private var reservedBase: String?
    private var reservedOrigin: String?
    private let sampler = HostResourceSampler()
    private let measure: (() async -> HostResourceSnapshot?)?
    init(measure: (() async -> HostResourceSnapshot?)? = nil) { self.measure = measure }
    private var now: Double { Date().timeIntervalSince1970 }

    private func capacity() async -> HostResourceSnapshot? {
        if let measure { return await measure() }
        let disk = FileManager.default.temporaryDirectory.path
        _ = await sampler.sample(diskPath: disk, activeWorktrees: 0, pendingOperations: 0)
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return nil }
        let sample = await sampler.sample(diskPath: disk, activeWorktrees: 0, pendingOperations: 0)
        guard (sample.cpuUtilization ?? 1) < 0.7, (sample.diskAvailableBytes ?? 0) >= 2 << 30 else { return nil }
        #if os(macOS)
        guard !HostResourceSampler.memoryPressure else { return nil }
        #else
        guard (sample.memoryAvailableBytes ?? 0) >= 2 << 30 else { return nil }
        #endif
        return sample
    }

    public func handle(_ request: ComputeRequest, store: TrustedPeerStore, repositories: [RepoEntry],
                       accepting: Bool = true) async -> WorktreeManagementResponse {
        guard let owner = PairedHostRequest.identity,
              PairedHostRequest.canManageWorktrees(from: owner.deviceID, in: store) else {
            return .error(code: "compute-forbidden", message: "Compute requires a paired computer with terminal and worktree access.",
                          forceAllowed: false, shortStatus: nil)
        }
        let busy = WorktreeManagementResponse.compute(.unavailable("No compatible capacity"))
        switch request {
        case .status(let id):
            guard let status = slots.status(id, owner: owner) else { return .compute(.unavailable("Unknown job")) }
            return .compute(status)
        case .probe, .reserve:
            guard accepting, slots.available(at: now), let sample = await capacity(),
                  let system = sample.operatingSystem, let arch = sample.architecture else { return busy }
            let projects = repositories.filter(\.isGitTracked)
            if case .probe = request {
                return .compute(.available(origins: projects.compactMap(\.originKey), system: system, architecture: arch))
            }
            guard case let .reserve(origin, base, requiredSystem, requiredArch) = request,
                  requiredSystem == nil || requiredSystem == system, requiredArch == nil || requiredArch == arch,
                  ComputeCheckout.validID(base) else { return busy }
            let matches = projects.filter { $0.originKey == origin }
            guard matches.count == 1, let path = matches.first?.path,
                  let actual = try? await GitRepositoryOrigin.advertised(repoPath: path), actual.identityKey == origin,
                  (try? await GitRunner.capture(args: ["cat-file", "-e", base + "^{commit}"], at: path, timeout: .seconds(4)))?.exitCode == 0,
                  let id = slots.reserve(owner: owner, repository: path, now: now) else { return busy }
            reservedBase = base
            reservedOrigin = origin
            return .compute(.reserved(id))
        case let .start(id, snapshot, directory, arguments):
            if let existing = slots.status(id, owner: owner) { return .compute(existing) }
            guard accepting, reservedBase == snapshot.base, let origin = reservedOrigin,
                  snapshot.patch.count <= ComputeCheckout.limit, await capacity() != nil,
                  reservedBase == snapshot.base, reservedOrigin == origin,
                  let path = slots.start(id, owner: owner, now: now) else { return busy }
            // The task belongs to the host. Losing the requesting channel does not restart it.
            Task {
                let result: ComputeResult
                do {
                    guard repositories.contains(where: { $0.path == path && $0.originKey == origin }),
                          try await GitRepositoryOrigin.advertised(repoPath: path)?.identityKey == origin
                    else { throw ComputeCheckout.Failure.incompatible }
                    result = try await ComputeCheckout.execute(repository: path, snapshot: snapshot, directory: directory,
                        arguments: arguments, authorized: {
                            PairedHostRequest.canManageWorktrees(from: owner.deviceID, in: store)
                        })
                } catch {
                    result = .init(exitCode: 125, stdout: Data(), stderr: Data("Compute setup or execution failed. Check inputs and host permissions.\n".utf8))
                }
                slots.finish(id, result: result)
            }
            return .compute(.running)
        }
    }
}
