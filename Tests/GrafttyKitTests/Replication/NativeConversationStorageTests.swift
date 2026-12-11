import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

struct NativeConversationStorageTests {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private var store: NativeConversationStore {
        NativeConversationStore(codex: root.appendingPathComponent("codex"), claude: root.appendingPathComponent("claude"),
                                replicas: root.appendingPathComponent("copies"))
    }

    private func claudeLog(_ cwd: String, time: String, id: String = UUID().uuidString.lowercased()) throws -> (NativeConversation, URL) {
        let row = NativeConversation(provider: .claude, sessionID: id, assignmentID: nil, name: "Fixture")
        let project = cwd.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
        let file = store.claude.appendingPathComponent("projects/" + project + "/" + id + ".jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record = ["type": "user", "cwd": cwd, "sessionId": id, "timestamp": time]
        try (JSONSerialization.data(withJSONObject: record) + Data([10])).write(to: file)
        return (row, file)
    }

    @Test func discoversDescendantsWithinSelectedGenerationAndReportsProviderFailuresIndependently() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fresh = "2026-11-01T00:00:01.000Z"
        let (expected, _) = try claudeLog("/repo/src", time: fresh)
        _ = try claudeLog("/repo/nested/lib", time: fresh)
        _ = try claudeLog("/repo/src", time: "2026-10-01T00:00:00Z")
        _ = try claudeLog("/repo-src", time: fresh)
        try FileManager.default.createDirectory(at: store.codex, withIntermediateDirectories: true)
        try Data().write(to: store.codex.appendingPathComponent("sessions"))
        let cutoff = try #require(ISO8601DateFormatter().date(from: "2026-11-01T00:00:00Z"))
        let rows = try store.discover(.init(path: "/repo", branch: "main"), excluding: ["/repo/nested"], unboundSince: cutoff)
        #expect(rows.compactMap(\.sessionID) == [expected.sessionID!])
        #expect(rows.contains { $0.provider == .codex && $0.issue != nil })
    }

    @Test func repairsCorruptDigestCopyAndPreservesLongerRevision() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (row, file) = try claudeLog("/source", time: "2026-11-01T00:00:00Z")
        let (short, data) = try store.snapshot(row, path: "/source", resumeIssue: nil)
        try store.receive(data, snapshot: short, at: "/destination")
        let archived = try #require(FileManager.default.enumerator(at: store.replicas, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.first { $0.lastPathComponent.hasPrefix(short.sha256) })
        try Data(repeating: 0, count: data.count).write(to: archived)
        #expect(!store.hasCopy(short, at: "/destination"))
        try store.receive(data, snapshot: short, at: "/destination")
        #expect(store.hasCopy(short, at: "/destination"))
        try (data + data).write(to: file)
        let (long, next) = try store.snapshot(row, path: "/source", resumeIssue: nil)
        try store.receive(next, snapshot: long, at: "/destination")
        #expect(store.supersedes(short, with: long, at: "/destination"))
        #expect(!store.supersedes(long, with: short, at: "/destination"))
    }

    @Test func accountsForUnknownProvidersAndEveryUnboundHistoryRecord() throws {
        var tree = WorktreeEntry(path: "/selected", branch: "main")
        let conversation = UUID().uuidString.lowercased()
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        tree.recordAgentResponse(.init(id: "first", text: "Synthetic", at: time, runtime: "other-cli", sessionID: conversation))
        tree.recordAgentResponse(.init(id: "second", text: "Synthetic", at: time, runtime: "other-cli", sessionID: conversation))
        tree.recordAgentResponse(.init(id: "missing-1", text: "Synthetic", at: time, runtime: "claude"))
        tree.recordAgentResponse(.init(id: "missing-2", text: "Synthetic", at: time, runtime: "claude"))
        let rows = NativeConversationStore.inventory(tree)
        #expect(Set(rows.map(\.id)).count == 3)
        #expect(rows.allSatisfy { $0.issue != nil })
        let unknown = try #require(rows.first { $0.sessionID == conversation })
        #expect(unknown.providerLabel == "other-cli")
        #expect(throws: (any Error).self) { _ = try store.snapshot(unknown, path: tree.path, resumeIssue: nil) }
    }

    @Test func rejectsLinksSpecialFilesAndUnregisteredNestedGitRoots() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let worktree = root.appendingPathComponent("outer")
        let nested = worktree.appendingPathComponent("inner")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("gitdir: /fixture".utf8).write(to: nested.appendingPathComponent(".git"))
        let time = "2026-10-01T00:00:00Z"
        _ = try claudeLog(nested.path + "/src", time: time)
        let (owned, log) = try claudeLog(worktree.path, time: time)
        let rows = try store.discover(.init(path: worktree.path, branch: "main"))
        #expect(rows.compactMap(\.sessionID) == [owned.sessionID!])
        let alias = log.deletingLastPathComponent().appendingPathComponent("alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: log)
        #expect(throws: (any Error).self) { _ = try NativeHistoryFile.read(alias, under: store.claude) }
        let directory = alias.deletingLastPathComponent()
        #expect(throws: (any Error).self) { _ = try NativeHistoryFile.read(directory, under: store.claude) }
        let linked = directory.appendingPathComponent("hardlink")
        try fm.linkItem(at: log, to: linked)
        #expect(throws: (any Error).self) { _ = try NativeHistoryFile.read(log, under: store.claude) }
    }

    @Test func containerDiscoveryRespectsNestedGitRootsInTheHostMount() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let mount = root.appendingPathComponent("host-checkout")
        try FileManager.default.createDirectory(at: mount.appendingPathComponent("other/.git"), withIntermediateDirectories: true)
        let (selected, _) = try claudeLog("/workspace/src", time: "2026-11-01T00:00:00Z")
        _ = try claudeLog("/workspace/other", time: "2026-11-01T00:00:00Z")
        let container = NativeConversationStore(codex: store.codex, claude: store.claude, replicas: store.replicas, mountedWorkspace: mount.path)
        let rows = try container.discover(WorktreeEntry(path: mount.path, branch: "main"), nativePath: "/workspace")
        #expect(rows.compactMap(\.sessionID) == [selected.sessionID])
    }

    @Test func authenticatedReturnAdoptsOnlyCanonicalExtensionsAndKeepsAdvancedRetries() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (row, original) = try claudeLog("/source/subdir", time: "2026-11-01T00:00:00Z")
        let (first, bytes) = try store.snapshot(row, path: "/source", resumeIssue: nil)
        try store.receive(bytes, snapshot: first, at: "/other")
        try store.install(first, at: "/other")
        let away = store.claude.appendingPathComponent("projects/-other/" + row.sessionID! + ".jsonl")
        let initial = try Data(contentsOf: away)
        try (initial + initial).write(to: away)
        try store.install(first, at: "/other", previouslyAccepted: true)
        #expect(try Data(contentsOf: away) == initial + initial)
        let (returned, next) = try store.snapshot(row, path: "/other", resumeIssue: nil)
        try store.receive(next, snapshot: returned, at: "/source")
        try store.install(returned, at: "/source", returning: true)
        #expect(try Data(contentsOf: original) == bytes)
        let resumed = store.claude.appendingPathComponent("projects/-source/" + row.sessionID! + ".jsonl")
        let result = try Data(contentsOf: resumed)
        #expect(result.split(separator: 10).count == 2)
        let latest = try store.snapshot(row, path: "/source", resumeIssue: nil)
        #expect(latest.1 == result)
        let changed = Data(String(decoding: result, as: UTF8.self).replacingOccurrences(of: "2026-11", with: "2026-12").utf8)
        try changed.write(to: original)
        #expect(throws: (any Error).self) { try store.install(returned, at: "/source", returning: true) }
        #expect(throws: (any Error).self) { _ = try store.snapshot(row, path: "/source", resumeIssue: nil) }
        #expect(try Data(contentsOf: original) == changed)
    }

    @Test func restoresClaudeSubagentAtDifferentPath() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (row, main) = try claudeLog("/source/code", time: "2026-11-01T00:00:00Z")
        let sidecar = main.deletingPathExtension().appendingPathComponent("subagents/agent-abcd1234.jsonl")
        try FileManager.default.createDirectory(at: sidecar.deletingLastPathComponent(), withIntermediateDirectories: true)
        let sideRecord: [String: Any] = ["type": "user", "cwd": "/source/code", "agentId": "abcd1234",
                                         "isSidechain": true, "sessionId": row.sessionID!]
        try (JSONSerialization.data(withJSONObject: sideRecord) + Data([10])).write(to: sidecar)
        let metadata = sidecar.deletingPathExtension().appendingPathExtension("meta.json")
        let details = Data(#"{"agentType":"Explore","description":"Synthetic review"}"#.utf8)
        try details.write(to: metadata)
        let (snapshot, data) = try store.snapshot(row, path: "/source", resumeIssue: nil)
        #expect(snapshot.version == 2 && snapshot.resumeIssue == nil)
        try store.receive(data, snapshot: snapshot, at: "/other")
        try store.install(snapshot, at: "/other")
        let restored = store.claude.appendingPathComponent("projects/-other/" + row.sessionID! + "/subagents/agent-abcd1234.jsonl")
        let record = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: restored)) as? [String: Any])
        #expect(record["cwd"] as? String == "/other/code")
        #expect(try Data(contentsOf: restored.deletingPathExtension().appendingPathExtension("meta.json")) == details)
    }
}

extension NativeConversationStorageTests {
    @MainActor
    @Test("@spec REMOTE-27.1: While a delegated host is reachable, the application shall regularly copy worktree-associated native Claude and Codex session data to the recorded parent, excluding authentication files.")
    func backsUpOnlySelectedHistoriesAndKeepsTheLastCompleteRevision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let sourcePath = "/delegated"
        let (claude, file) = try claudeLog(sourcePath, time: "2026-11-01T00:00:00Z")
        _ = try claudeLog("/another", time: "2026-11-01T00:00:00Z")
        let short = try Data(contentsOf: file)
        try (short + short).write(to: file)
        let codexID = UUID().uuidString.lowercased()
        let codex = NativeConversation(provider: .codex, sessionID: codexID, assignmentID: nil, name: "codex")
        let rollout = store.codex.appendingPathComponent("archived_sessions/rollout-fixture-" + codexID + ".jsonl")
        try fm.createDirectory(at: rollout.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (JSONSerialization.data(withJSONObject: ["type": "session_meta", "payload": ["cwd": sourcePath, "id": codexID]]) + Data([10])).write(to: rollout)
        let credential = Data("SYNTHETIC AUTH STORE".utf8)
        try credential.write(to: store.codex.appendingPathComponent("auth.json"))
        try credential.write(to: store.claude.appendingPathComponent(".credentials.json"))
        let delegated = DelegatedConversationWorktree(generation: UUID(), path: sourcePath)
        let commit = String(repeating: "a", count: 40)
        var staged = [UUID: Data]()
        var exported: [String] = []
        let send: ProjectSetupSend = { request in
            switch request {
            case .projectSetup(.conversations(.delegations)):
                return .projectSetup(.conversations(.delegations([delegated])))
            case let .projectSetup(.conversations(.inventory(path, generation))) where path == sourcePath && generation == delegated.generation:
                let rows = try store.discover(.init(path: path, branch: "main"))
                return .projectSetup(.conversations(.inventory(commit: commit, rows: rows)))
            case let .projectSetup(.conversations(.export(path, key, destination, _, _))) where path == sourcePath && destination == nil:
                let row = try #require([claude, codex].first(where: { $0.id == key }))
                let (snapshot, bytes) = try store.snapshot(row, path: path, resumeIssue: nil)
                let token = UUID()
                staged[token] = bytes
                exported.append(row.id)
                return .projectSetup(.conversations(.exported(token, snapshot)))
            case let .projectSetup(.read(token, offset)):
                let bytes = try #require(staged[token])
                return .projectSetup(.bytes(bytes.dropFirst(offset).prefix(ProjectSetupAction.chunkSize)))
            case let .projectSetup(.close(token)):
                staged[token] = nil
                return .ok
            default:
                throw CocoaError(.fileReadUnknown)
            }
        }
        let peer = RemoteMacConnectionSummary.ID(deviceID: .init(value: "parent"), fingerprint: try .init(rawBytes: Data(repeating: 1, count: 32)))
        let directory = root.appendingPathComponent("backup")
        let backup = DelegatedConversationBackup(root: directory)
        try await backup.refresh(peer: peer, send: send)
        #expect(Set(exported) == [claude.id, codex.id])
        let files = try #require(fm.enumerator(at: directory, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL })
        let receipt = try #require(files.first { $0.lastPathComponent == NativeConversationStore.digest(Data(claude.id.utf8)) + ".json" })
        let before = try JSONDecoder().decode(DelegatedConversationBackup.Receipt.self, from: Data(contentsOf: receipt))
        #expect(before.peerFingerprint == peer.fingerprint)
        #expect(before.worktreePath == sourcePath && before.sourceCommit == commit)
        for copy in files where copy.pathExtension == "jsonl" { #expect(try Data(contentsOf: copy).range(of: credential) == nil) }
        let auxiliary = file.deletingPathExtension().appendingPathComponent("tool-results")
        try fm.createDirectory(at: auxiliary, withIntermediateDirectories: true)
        try await backup.refresh(peer: peer, send: send)
        let sameDigest = try JSONDecoder().decode(DelegatedConversationBackup.Receipt.self, from: Data(contentsOf: receipt))
        #expect(sameDigest.received == before.received && sameDigest.source.resumeIssue == nil)
        try fm.removeItem(at: auxiliary)
        try short.write(to: file)
        try await backup.refresh(peer: peer, send: send)
        let retained = try JSONDecoder().decode(DelegatedConversationBackup.Receipt.self, from: Data(contentsOf: receipt))
        #expect(retained.source.sha256 == before.source.sha256)
        let preserved = NativeConversationStore(replicas: receipt.deletingLastPathComponent().appendingPathComponent("history"))
        #expect(try preserved.archive(retained.source, at: sourcePath) == short + short)
        let failures = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: receipt.deletingLastPathComponent().appendingPathComponent("failures.json")))
        #expect(failures[claude.id] != nil)
        #expect(staged.isEmpty)
    }
}
