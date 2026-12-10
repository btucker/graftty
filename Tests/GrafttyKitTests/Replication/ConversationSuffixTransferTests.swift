import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("ConversationSuffixTransfer")
struct ConversationSuffixTransferTests {
    private func makeLine(_ index: Int, sessionID: String, cwd: String, payload: String = "") -> Data {
        let text = "{\"type\":\"user\",\"sessionId\":\"\(sessionID)\",\"cwd\":\"\(cwd)\",\"index\":\(index),\"text\":\"\(payload)\"}\n"
        return Data(text.utf8)
    }

    @Test("""
    @spec REMOTE-27.6: When a conversation backup or live migration requests an append-only suffix transfer with `fromOffset` and `prefixSHA256`, the host shall transfer only the trailing bytes after `fromOffset` whenever the prefix SHA-256 and `NativeConversationStore.suffix(after:in:)` match, and shall transparently fall back to a full offset-0 transfer for older peers or non-matching prefixes.
    """)
    @MainActor
    func backupTransfersOnlyAppendOnlySuffixAndFallsBackOnMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("suffix-backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let sessionUUID = UUID()
        let conversation = NativeConversation(
            provider: .claude,
            sessionID: sessionUUID.uuidString,
            assignmentID: nil,
            name: "Primary",
            primary: true
        )
        let tree = DelegatedConversationWorktree(generation: UUID(), path: "/workspace/demo")
        let commit = "0123456789abcdef0123456789abcdef01234567"

        // Build initial 10 KB JSONL log and a +200 B appended log.
        var initialBytes = Data()
        for i in 0..<80 {
            initialBytes.append(makeLine(i, sessionID: sessionUUID.uuidString, cwd: tree.path, payload: String(repeating: "a", count: 100)))
        }
        let appendedDelta = makeLine(80, sessionID: sessionUUID.uuidString, cwd: tree.path, payload: "new-turn-only")
        let updatedBytes = initialBytes + appendedDelta

        // Verify NativeConversationStore.suffix(after:in:) recognizes the exact suffix.
        let verifyStore = NativeConversationStore(replicas: root.appendingPathComponent("verify"))
        let computedSuffix = try verifyStore.suffix(after: initialBytes, in: updatedBytes)
        #expect(computedSuffix == appendedDelta)

        // Simulate a host responding to ProjectSetupAction over `DelegatedConversationBackup.refresh`.
        var currentBytes = initialBytes
        var readOffsets: [Int] = []
        var totalBytesRead = 0
        var simulateLegacyHost = false
        let exportID = UUID()

        let send: ProjectSetupSend = { request in
            guard case .projectSetup(let action) = request else { return .ok }
            switch action {
            case .conversations(.delegations):
                return .projectSetup(.conversations(.delegations([tree])))
            case .conversations(.inventory):
                return .projectSetup(.conversations(.inventory(commit: commit, rows: [conversation])))
            case .conversations(.export(_, _, _, let fromOffset, let prefixSHA256)):
                let snapshot = ConversationSnapshot(
                    conversation: conversation,
                    sourcePath: tree.path,
                    size: currentBytes.count,
                    sha256: NativeConversationStore.digest(currentBytes),
                    resumeIssue: nil,
                    version: 1
                )
                if !simulateLegacyHost,
                   let offset = fromOffset,
                   let expected = prefixSHA256,
                   offset > 0, offset <= currentBytes.count,
                   NativeConversationStore.digest(Data(currentBytes.prefix(offset))) == expected {
                    return .projectSetup(.conversations(.exportedSuffix(exportID, snapshot, fromOffset: offset)))
                }
                return .projectSetup(.conversations(.exported(exportID, snapshot)))
            case .read(_, let offset):
                readOffsets.append(offset)
                let end = min(currentBytes.count, offset + ProjectSetupAction.chunkSize)
                let chunk = Data(currentBytes[offset..<end])
                totalBytesRead += chunk.count
                return .projectSetup(.bytes(chunk))
            case .close:
                return .ok
            default:
                return .ok
            }
        }

        let backup = DelegatedConversationBackup(root: root.appendingPathComponent("backups"))
        let peer = RemoteMacConnectionSummary.ID(
            deviceID: RemoteDeviceID(value: "runner-1"),
            fingerprint: try RemoteIdentityFingerprint(rawBytes: Data(repeating: 0xAB, count: 32))
        )

        // Pass 1: initial full download from offset 0.
        try await backup.refresh(peer: peer, send: send)
        #expect(readOffsets == [0])
        #expect(totalBytesRead == initialBytes.count)

        // Pass 2: append 1 turn — must download ONLY the appended delta starting at initialBytes.count!
        currentBytes = updatedBytes
        readOffsets.removeAll()
        totalBytesRead = 0
        try await backup.refresh(peer: peer, send: send)
        #expect(readOffsets == [initialBytes.count])
        #expect(totalBytesRead == appendedDelta.count)
        #expect(totalBytesRead < initialBytes.count / 10)

        // Pass 3: legacy host ignores fromOffset/prefixSHA256 and returns .exported — falls back to offset 0!
        simulateLegacyHost = true
        let thirdDelta = makeLine(81, sessionID: sessionUUID.uuidString, cwd: tree.path, payload: "legacy-host-turn")
        currentBytes = updatedBytes + thirdDelta
        readOffsets.removeAll()
        totalBytesRead = 0
        try await backup.refresh(peer: peer, send: send)
        #expect(readOffsets == [0])
        #expect(totalBytesRead == currentBytes.count)
    }

    @Test("ConversationTransferAction and Reply preserve backward-compatible JSON Codable shapes")
    func wireCodableCompatibility() throws {
        // Older client omits fromOffset and prefixSHA256.
        let legacyActionJSON = """
        {"export":{"path":"/repo","conversation":"claude:123","destinationID":null}}
        """
        let decoded = try JSONDecoder.shared.decode(ConversationTransferAction.self, from: Data(legacyActionJSON.utf8))
        #expect(decoded == .export(path: "/repo", conversation: "claude:123", destinationID: nil, fromOffset: nil, prefixSHA256: nil))

        // New client includes fromOffset and prefixSHA256.
        let suffixAction = ConversationTransferAction.export(
            path: "/repo",
            conversation: "claude:123",
            destinationID: nil,
            fromOffset: 4096,
            prefixSHA256: String(repeating: "a", count: 64)
        )
        let encoded = try JSONEncoder.shared.encode(suffixAction)
        let roundTrip = try JSONDecoder.shared.decode(ConversationTransferAction.self, from: encoded)
        #expect(roundTrip == suffixAction)
    }
}
