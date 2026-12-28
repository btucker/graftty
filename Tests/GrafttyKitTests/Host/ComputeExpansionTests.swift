import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct ComputeExpansionTests {
    @Test("@spec REMOTE-13.89: When the agent Mac sustains pressure, the application shall offer expansion once per busy period and stop dispatch after sustained recovery or stale measurements.")
    func pressure() {
        var pressure = ComputePressure()
        func sample(_ time: Double, _ cpu: Double, memory: Bool = false) {
            pressure.observe(cpu: cpu, memoryPressure: memory, at: time)
        }
        sample(100, 0.96)
        sample(105, 0.2)
        #expect(!pressure.busy(at: 105))
        for t in stride(from: 110.0, through: 125, by: 5) { sample(t, 0.95) }
        #expect(pressure.busy(at: 125))
        pressure.decline()
        #expect(!pressure.canAsk(at: 125))
        sample(130, 0.55)
        sample(135, 0.78)
        #expect(pressure.busy(at: 135))
        for t in stride(from: 140.0, through: 155, by: 5) { sample(t, 0.2) }
        #expect(!pressure.busy(at: 155))
        for t in stride(from: 160.0, through: 175, by: 5) { sample(t, 0.2, memory: true) }
        #expect(pressure.canAsk(at: 175))
        for t in [180.0, 185, 190] { pressure.observe(cpu: nil, memoryPressure: false, at: t) }
        #expect(!pressure.busy(at: 190))
        #expect(!pressure.busy(at: 205))
        sample(210, 0.98)
        #expect(!pressure.busy(at: 210))
    }

    @Test("@spec REMOTE-13.90: When a user allows Compute Expansion, the application shall remember the paired identity and approved project across restarts and stop new transfers on revocation or unpairing.")
    @MainActor func consent() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = RemoteMacConnectionSummary.ID(deviceID: .generate(), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let replaced = RemoteMacConnectionSummary.ID(deviceID: peer.deviceID, fingerprint: try .init(rawBytes: Data(repeating: 2, count: 32)))
        let project = UUID()
        let grants = ComputePermissions(defaults: defaults)
        grants.allow(peer, project: project, origin: "example/repo")
        let restored = ComputePermissions(defaults: defaults)
        #expect(restored.allows(peer, project: project, origin: "example/repo"))
        #expect(!restored.allows(replaced, project: project, origin: "example/repo"))
        #expect(!restored.allows(peer, project: UUID(), origin: "example/repo"))
        #expect(!restored.allows(peer, project: project, origin: "example/other"))
        restored.revoke(peer)
        #expect(!restored.allows(peer, project: project, origin: "example/repo"))
        #expect(restored.blocked(peer))
        restored.forget(peer)
        #expect(!ComputePermissions(defaults: defaults).blocked(peer))
    }
}
extension ComputeExpansionTests {
    @Test("@spec REMOTE-13.91: When an agent offers independent work, the application shall use a private verified working copy, preserve the relative directory and arguments, exclude ignored files, and leave subsequent edits untouched.")
    func snapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func git(_ args: String...) async throws {
            _ = try await GitRunner.run(args: args, at: root.path)
        }
        try await git("init")
        try Data("secret\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        try Data("base".utf8).write(to: folder.appendingPathComponent("item"))
        try Data().write(to: root.appendingPathComponent("gone"))
        try await git("add", ".")
        try await git("-c", "user.name=Tester", "-c", "user.email=test@example.com", "commit", "-m", "base")
        try FileManager.default.removeItem(at: root.appendingPathComponent("gone"))
        try Data("first".utf8).write(to: folder.appendingPathComponent("item"))
        try await git("add", "sub/item")
        try Data("second".utf8).write(to: folder.appendingPathComponent("item"))
        try Data([0, 255, 32]).write(to: folder.appendingPathComponent("new"))
        try Data("private".utf8).write(to: folder.appendingPathComponent("secret"))
        let snapshot = try await ComputeCheckout.capture(at: root.path)
        try Data("third".utf8).write(to: folder.appendingPathComponent("item"))
        let result = try await ComputeCheckout.execute(repository: root.path, snapshot: snapshot, directory: "sub",
            arguments: ["sh", "-c", "test ! -e ../gone && test ! -e secret && cat item new && printf '%s' \"$1\"", "sh", "a $b"])
        #expect(result.exitCode == 0)
        #expect(result.stdout == Data("second".utf8) + Data([0, 255, 32]) + Data("a $b".utf8))
        #expect(try Data(contentsOf: folder.appendingPathComponent("item")) == Data("third".utf8))
        #expect(try await GitRunner.run(args: ["show", ":sub/item"], at: root.path) == "first")
        await #expect(throws: (any Error).self) {
            try await ComputeCheckout.execute(repository: root.path, snapshot: snapshot, directory: "../", arguments: ["true"])
        }
        try Data("sensitive".utf8).write(to: root.appendingPathComponent(".env.local"))
        await #expect(throws: (any Error).self) { try await ComputeCheckout.capture(at: root.path) }
    }

    @Test("@spec REMOTE-13.92: While a paired host has a compute reservation, the application shall reject competing reservations and only return a job’s result to its authenticated owner.")
    func reservation() throws {
        let fingerprint = try RemoteIdentityFingerprint(rawBytes: Data(repeating: 4, count: 32))
        let owner = RemoteMacConnectionSummary.ID(deviceID: .generate(), fingerprint: fingerprint)
        let other = RemoteMacConnectionSummary.ID(deviceID: .generate(), fingerprint: fingerprint)
        var slots = ComputeReservations()
        let reserved = slots.reserve(owner: owner, repository: "/tmp", now: 100)
        let id = try #require(reserved)
        #expect(slots.reserve(owner: other, repository: "/tmp", now: 101) == nil)
        #expect(slots.start(id, owner: other, now: 102) == nil)
        #expect(slots.start(id, owner: owner, now: 103) == "/tmp")
        #expect(slots.start(id, owner: owner, now: 104) == nil)
        #expect(slots.reserve(owner: other, repository: "/tmp", now: 500) == nil)
        slots.finish(id, result: .init(exitCode: 42, stdout: Data(), stderr: Data()))
        #expect(slots.status(id, owner: other) == nil)
        #expect(slots.status(id, owner: owner) != nil)
        let later = slots.reserve(owner: other, repository: "/tmp", now: 502)
        let next = try #require(later)
        #expect(slots.start(next, owner: other, now: 600) == nil)
    }
}
extension ComputeExpansionTests {
    @Test("@spec REMOTE-13.93: When local pressure changes, the application shall give supported agents temporary guidance at an existing hook without dropping inbox context or changing stop decisions.")
    func hooks() {
        var hints = ComputeHints()
        var request = TeamHookRequest(callerWorktree: "/r", callerAgentID: "claude-1", runtime: .claude, event: .postToolUse,
            sessionID: "session", paneSessionName: nil, attentionReason: nil, stopHookActive: false)
        let inbox = #"{"hookSpecificOutput":{"additionalContext":"existing"}}"#
        #expect(hints.update(request, available: false, output: inbox) == inbox)
        // A subagent's hook shares the session but discards its reply, so it must not use up the parent's hint.
        var subagent = request
        subagent.subagentID = "sub-a"
        #expect(hints.update(subagent, available: true, output: "{}") == "{}")
        let first = hints.update(request, available: true, output: inbox)
        #expect(first.contains("GRAFTTY.md") && first.contains("existing"))
        #expect(hints.update(request, available: true, output: inbox) == inbox)
        #expect(hints.update(request, available: false, output: inbox).contains("local"))
        request.event = .stop
        #expect(hints.update(request, available: true, output: inbox) == inbox)
        request.runtime = .codex
        request.event = .postToolUse
        #expect(hints.update(request, available: true, output: inbox) == inbox)
        request.event = .userPromptSubmit
        #expect(hints.update(request, available: true, output: inbox).contains("GRAFTTY.md"))
    }

    @Test("@spec REMOTE-13.94: While a paired viewer is connected, the application shall include compute activity in host summaries and preserve compute requests and results across both control channels.")
    func wire() throws {
        func check<T: Codable & Equatable>(_ value: T) throws {
            #expect(try JSONDecoder().decode(T.self, from: JSONEncoder().encode(value)) == value)
        }
        let id = UUID()
        try check(NotificationMessage.compute(.run(directory: "/r", arguments: ["tool", "--help"], system: nil, architecture: nil, agentID: nil)))
        try check(WorktreeManagementRequest.compute(.start(id, .init(base: "base", tree: "tree", patch: Data([0,255])), directory: "", arguments: ["tool"])))
        let result = ComputeReply.finished(.init(exitCode: 4, stdout: Data([255]), stderr: Data()))
        try check(ResponseMessage.compute(result))
        try check(WorktreeManagementResponse.compute(result))
        let summary = RemoteMacConnectionSummary(deviceID: .generate(), fingerprint: try .init(rawBytes: Data(repeating: 7, count: 32)),
            label: "Mac", lastKnownHost: nil, state: .connected, computeStatus: "Helping")
        try check(summary)
        #expect(summary.computeStatus == "Helping")
    }
}
extension ComputeExpansionTests {
    @Test("@spec REMOTE-13.96: When a directly paired computer submits a compute job, the host shall verify terminal and worktree access, require the matching project and commit, and reconcile repeated starts without running twice.")
    @MainActor func worker() async throws {
        let worker = ComputeWorker(measure: {
            .init(sampledAt: Date().timeIntervalSince1970, architecture: "arm64", operatingSystem: "macos", diskPath: "/")
        })
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let project = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TrustedPeerStore(directory: root.appendingPathComponent("trust"))
        let peer = TrustedPeer(id: .generate(), kind: .mac, publicKey: try .init(rawRepresentation: Data(repeating: 3, count: 32)),
            displayName: "Mac", capabilities: .defaultsAfterPairing, pairedAt: Date(), lastSeenAt: nil)
        try store.add(peer)
        let owner = RemoteMacConnectionSummary.ID(deviceID: peer.id, fingerprint: peer.fingerprint)
        let origin = "https://example.org/team/project"
        var repo = RepoEntry(path: project.path, displayName: "Project")
        repo.originKey = origin
        func git(_ args: String...) async throws { _ = try await GitRunner.run(args: args, at: project.path) }
        try await git("init")
        try await git("remote", "add", "origin", origin)
        try await git("-c", "user.name=Tester", "-c", "user.email=test@example.com", "commit", "--allow-empty", "-m", "base")
        try Data("new content".utf8).write(to: project.appendingPathComponent("new-file"))
        let snapshot = try await ComputeCheckout.capture(at: project.path)
        func call(_ request: ComputeRequest) async -> WorktreeManagementResponse {
            await worker.handle(request, store: store, repositories: [repo])
        }
        let reserve = ComputeRequest.reserve(origin: origin, base: snapshot.base, system: "macos", architecture: "arm64")
        guard case .error = await call(reserve) else { Issue.record("Unauthenticated request admitted"); return }
        try await PairedHostRequest.$identity.withValue(owner) {
            guard case .compute(.unavailable) = await call(.reserve(origin: origin, base: snapshot.base, system: "linux", architecture: nil)),
                  case .compute(.unavailable) = await call(.reserve(origin: "other", base: snapshot.base, system: nil, architecture: nil)),
                  case .compute(.reserved(let id)) = await call(reserve) else {
                Issue.record("Reservation checks failed"); return
            }
            let counter = root.appendingPathComponent("counter")
            let start = ComputeRequest.start(id, snapshot, directory: "", arguments: ["sh", "-c", "echo started >> \"$1\"; cat new-file", "sh", counter.path])
            #expect(await call(start) == .compute(.running))
            for _ in 0..<200 {
                if case let .compute(.finished(result)) = await call(.status(id)) {
                    #expect(result.stdout == Data("new content".utf8))
                    #expect(result.exitCode == 0)
                    #expect(await call(start) == .compute(.finished(result)))
                    #expect(try String(contentsOf: counter, encoding: .utf8) == "started\n")
                    try store.remove(id: owner.deviceID)
                    guard case .error = await call(.status(id)) else { Issue.record("Unpaired caller read output"); return }
                    return
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            Issue.record("Job did not complete")
        }
    }
}
extension ComputeExpansionTests {
    @Test("@spec REMOTE-13.97: When the agent Mac restarts with pending work, the application shall recover the original host, job, snapshot and assignment without replaying source or arguments.")
    func recovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let peer = RemoteMacConnectionSummary.ID(deviceID: .generate(), fingerprint: try .init(rawBytes: Data(repeating: 5, count: 32)))
        let receipt = ComputeReceipt(peer: peer, worktree: UUID(), snapshot: "tree", agentID: "session",
                                     assignment: UUID(), created: Date(timeIntervalSince1970: 100))
        let id = UUID()
        let journal = ComputeJournal(directory: root)
        try await journal.record(id, receipt: receipt)
        let recovered = ComputeJournal(directory: root)
        #expect(try await recovered.pending() == [id: receipt])
        try await recovered.finish(id)
        #expect(try await ComputeJournal(directory: root).pending().isEmpty)
    }
}
