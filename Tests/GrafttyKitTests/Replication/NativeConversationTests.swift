import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct NativeConversationTests {
    @Test("@spec REMOTE-27.5: When a worktree moves, the application shall inventory each current and retained conversation independently, including unsupported providers.")
    func inventory() throws {
        var tree = WorktreeEntry(path: "/project", branch: "main")
        let first = UUID().uuidString.lowercased()
        let earlier = UUID().uuidString.lowercased()
        var primary = ManagedAgent(name: "Lead", provider: .codex, parent: nil, isPrimary: true)
        primary.providerSessionID = earlier
        primary.providerSessionID = first
        var second = ManagedAgent(name: "Review", provider: .codex, parent: nil)
        second.providerSessionID = UUID().uuidString.lowercased()
        var claude = ManagedAgent(name: "Claude", provider: .claude, parent: nil, status: .closed)
        claude.providerSessionID = UUID().uuidString.lowercased()
        let unsupported = ManagedAgent(name: "Design", provider: .antigravity, parent: nil)
        var elsewhere = primary
        elsewhere.launchTargetWorktree = "/another"
        tree.agents = [primary, second, claude, unsupported, elsewhere]
        let rows = NativeConversationStore.inventory(tree)
        #expect(rows.count == 5)
        #expect(Set(rows.compactMap(\.sessionID)) == Set([first, earlier, second.providerSessionID!, claude.providerSessionID!]))
        #expect(rows.first(where: { $0.provider == .antigravity })?.issue != nil)
    }

    @Test("@spec REMOTE-27.2: When receiving native session data, the application shall validate a consistent transfer before replacing a previously usable copy and report session and Git replication progress separately.")
    func preservesValidCopy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID().uuidString.lowercased()
        let log = Data(#"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/source"}}"#.utf8) + Data([10])
        let row = NativeConversation(provider: .codex, sessionID: id, assignmentID: nil, name: "Agent")
        let store = NativeConversationStore(codex: root.appendingPathComponent("codex"), claude: root.appendingPathComponent("claude"),
                                            replicas: root.appendingPathComponent("replicas"))
        let snapshot = ConversationSnapshot(conversation: row, sourcePath: "/source", size: log.count,
                                            sha256: NativeConversationStore.digest(log), resumeIssue: nil)
        try store.receive(log, snapshot: snapshot, at: "/destination")
        #expect(throws: (any Error).self) { try store.receive(log.dropLast(), snapshot: snapshot, at: "/destination") }
        try store.install(snapshot, at: "/destination")
        let located = try #require(CodexScrollbackTranscript.logURL(session: UUID(uuidString: id)!, worktree: "/destination", codexHome: store.codex))
        try Data("new destination history".utf8).write(to: located)
        #expect(throws: (any Error).self) { try store.install(snapshot, at: "/destination") }
        #expect(try String(contentsOf: located, encoding: .utf8) == "new destination history")
    }

    func fixture(provider: TeamHookRuntime, id: String, cwd: String, store: NativeConversationStore) throws {
        let time = "2026-12-03T12:34:56.000Z"
        let log: URL
        let rows: [[String: Any]]
        if provider == .codex {
            log = store.codex.appendingPathComponent("sessions/2026/12/03/rollout-2026-12-03T12-34-56-" + id + ".jsonl")
            rows = [
                ["timestamp": time, "type": "session_meta", "payload": ["id": id, "timestamp": time, "cwd": cwd,
                    "originator": "codex_cli_rs", "cli_version": "0.173.0", "source": "cli", "model_provider": "openai",
                    "base_instructions": ["text": "Synthetic test"]]],
                ["timestamp": time, "type": "response_item", "payload": ["type": "message", "role": "user",
                    "content": [["type": "input_text", "text": "Synthetic migration marker"]]]],
                ["timestamp": time, "type": "event_msg", "payload": ["type": "user_message", "message": "Synthetic migration marker", "images": []]]
            ]
        } else {
            let directory = cwd.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
            log = store.claude.appendingPathComponent("projects/" + directory + "/" + id + ".jsonl")
            let user = UUID().uuidString
            let header: [String: Any] = ["sessionId": id, "cwd": cwd, "timestamp": time, "isSidechain": false,
                                        "version": "2.1.335", "userType": "external", "gitBranch": "main"]
            rows = [
                header.merging(["type": "user", "uuid": user, "parentUuid": NSNull(),
                                "message": ["role": "user", "content": "Synthetic migration marker"]]) { _, new in new },
                header.merging(["type": "assistant", "uuid": UUID().uuidString, "parentUuid": user,
                                "message": ["id": "msg_fixture", "role": "assistant", "type": "message", "model": "fixture",
                                            "content": [["type": "text", "text": "Recorded marker."]],
                                            "stop_reason": "end_turn", "usage": ["input_tokens": 1, "output_tokens": 1]]]) { _, new in new }
            ]
        }
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try rows.reduce(into: Data()) { $0.append(try JSONSerialization.data(withJSONObject: $1)); $0.append(10) }
        try data.write(to: log)
    }

    @Test("@spec REMOTE-27.3: When restoring work on another host, the application shall prepare a compatible environment, restore the selected Git and native session data, and invoke the supported native resume mechanism.",
          arguments: [TeamHookRuntime.codex, .claude])
    func restoresNativeLog(provider: TeamHookRuntime) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let home = root.appendingPathComponent("destination-home")
        let worktree = root.appendingPathComponent("new-path")
        try fm.createDirectory(at: worktree, withIntermediateDirectories: true)
        let source = NativeConversationStore(codex: root.appendingPathComponent("original-codex"), claude: root.appendingPathComponent("original-claude"),
                                             replicas: root.appendingPathComponent("source-replicas"))
        let destination = NativeConversationStore(codex: home.appendingPathComponent(".codex"), claude: home.appendingPathComponent(".claude"),
                                                  replicas: root.appendingPathComponent("copies"))
        let row = NativeConversation(provider: provider, sessionID: UUID().uuidString.lowercased(), assignmentID: nil, name: "Fixture")
        let session = try #require(row.sessionID)
        try fixture(provider: provider, id: session, cwd: "/old-path", store: source)
        let (snapshot, bytes) = try source.snapshot(row, path: "/old-path", resumeIssue: nil)
        try destination.receive(bytes, snapshot: snapshot, at: worktree.path)
        try destination.install(snapshot, at: worktree.path)
        let reread = try destination.snapshot(row, path: worktree.path, resumeIssue: nil)
        #expect(String(decoding: reread.1, as: UTF8.self).contains("Synthetic migration marker"))
        try await verifyInstalledRuntime(provider, session: session, home: home, worktree: worktree)
    }

    func verifyInstalledRuntime(_ provider: TeamHookRuntime, session: String, home: URL, worktree: URL) async throws {
        let option = "GRAFTTY_TEST_" + provider.rawValue.uppercased() + "_BINARY"
        if let binary = ProcessInfo.processInfo.environment[option] {
            let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("scripts/verify-native-resume.py")
            _ = try await CLIRunner().run(command: "/usr/bin/env", args: ["python3", script.path, provider.rawValue, binary, home.path, worktree.path, session],
                                          at: worktree.path, timeout: .seconds(60))
            print("Verified " + provider.displayName + " native resume with the original session ID and synthetic conversation marker.")
        }
    }
}
