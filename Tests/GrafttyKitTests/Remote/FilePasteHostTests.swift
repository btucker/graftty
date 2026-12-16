import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct FilePasteHostTests {
    @Test("Both terminal streams advertise a clipboard only on Mac and file uploads only for shared paths", arguments: [false, true])
    func pasteCapabilities(shared: Bool) {
        let root = FileManager.default.temporaryDirectory
        var spawn = ZmxSpawnConfiguration(sessionName: "test", argv: [], env: [:],
            workingDirectory: root, shellReadySignalAvailable: false)
        spawn.sharesHostFileSystem = shared
        let config = ZmxAttachEngine.Config(zmxExecutable: root.appendingPathComponent("zmx"),
            zmxDir: root, sessionName: "test", spawnConfiguration: spawn)
        let streams: [any TerminalIO] = [ZmxAttachEngine(config: config), PagedZmxAttachEngine(config: config)]
        for stream in streams {
            #if os(macOS)
            #expect(stream.usesHostClipboard)
            #else
            #expect(!stream.usesHostClipboard)
            #endif
            #expect(stream.sharesHostFileSystem == shared)
        }
    }

    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var inputs: [Data] = []
        private var errorTexts: [String] = []
        func record(_ event: String) { lock.withLock { events.append(event) } }
        func error(_ text: String) { lock.withLock { errorTexts.append(text); events.append("error") } }
        var errors: [String] { lock.withLock { errorTexts } }
        func input(_ data: Data) { lock.withLock { inputs.append(data); events.append("input") } }
        var snapshot: [String] { lock.withLock { events } }
        var typed: [Data] { lock.withLock { inputs } }
    }

    private static func scratch() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("file-paste-host-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func make(
        _ recorder: Recorder, root: URL, supportsFiles: Bool = true,
        dispatchImageCommit: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { $0() }
    ) -> TerminalAttachCoordinator {
        let coordinator = TerminalAttachCoordinator(
            sessionName: "file-pane", clientID: DisplayClientID("phone"), defaultKind: .ios,
            ownershipStore: SessionDisplayOwnershipStore(),
            broadcaster: DisplayOwnershipBroadcaster(store: SessionDisplayOwnershipStore()),
            sendText: { text in
                switch try? WebControlEnvelope.parse(Data(text.utf8)) {
                case .imagePaste(.result(_, let error)):
                    if let error { recorder.error(error) } else { recorder.record("success") }
                case .imagePaste(.fileAvailable): recorder.record("file-available")
                default: break
                }
            }, resize: { _ in },
            write: { recorder.input($0) },
            supportsImagePaste: false,
            pasteImage: { _ in recorder.record("clipboard"); return true },
            fileStaging: supportsFiles ? HostFileStaging(root: root) : nil,
            dispatchImageCommit: dispatchImageCommit
        )
        coordinator.handleControl(.hello(clientID: DisplayClientID("phone"), kind: .ios,
            role: .interactive, visible: true, cols: 80, rows: 24))
        coordinator.handleControl(.takeControl(clientID: DisplayClientID("phone"), kind: .ios, cols: 80, rows: 24))
        return coordinator
    }

    private func upload(_ bytes: Data, named name: String, to coordinator: TerminalAttachCoordinator) -> UUID {
        let id = UUID()
        coordinator.handleControl(.imagePaste(.begin(id: id, byteCount: bytes.count, fileName: name)))
        coordinator.handleControl(.imagePaste(.chunk(id: id, offset: 0, data: bytes)))
        coordinator.handleControl(.imagePaste(.commit(id: id)))
        return id
    }

    private func waitFor(_ recorder: Recorder, events count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while recorder.snapshot.count < count {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for \(count) events; saw \(recorder.snapshot)")
                return
            }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test("""
    @spec IOS-11.30: When a file upload completes for the controlling client, the host shall write the file into a fresh private folder under its staging directory and send that client's pane the file's shell-quoted host path and a space as a bracketed paste, without touching the clipboard.
    """)
    func fileUploadTypesTheHostPath() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let coordinator = make(recorder, root: root)
        let bytes = Data("%PDF-1.7".utf8)
        let id = upload(bytes, named: "My Report.pdf", to: coordinator)
        try await waitFor(recorder, events: 3)
        #expect(recorder.snapshot == ["file-available", "input", "success"])

        let staged = root.appendingPathComponent(id.uuidString).appendingPathComponent("My Report.pdf")
        #expect(try Data(contentsOf: staged) == bytes)
        let expected = "\u{1B}[200~'\(staged.path)' \u{1B}[201~"
        #expect(recorder.typed == [Data(expected.utf8)])
        let fileMode = try FileManager.default.attributesOfItem(atPath: staged.path)[.posixPermissions] as? Int
        let folderMode = try FileManager.default.attributesOfItem(
            atPath: staged.deletingLastPathComponent().path)[.posixPermissions] as? Int
        #expect(fileMode == 0o600)
        #expect(folderMode == 0o700)
    }

    @Test("""
    @spec IOS-11.31: If an uploaded file's name carries path separators, control characters, a leading dot, or no usable characters, then the host shall reduce it to one safe name inside that upload's folder.
    """)
    func uploadedNamesStayInsideTheirFolder() {
        #expect(HostFileStaging.safeName("../../etc/passwd") == "passwd")
        #expect(HostFileStaging.safeName("a/b\nc.txt") == "b_c.txt")
        #expect(HostFileStaging.safeName(".hidden") == "_hidden")
        #expect(HostFileStaging.safeName("..") == "file")
        #expect(HostFileStaging.safeName("") == "file")
        #expect(HostFileStaging.safeName(String(repeating: "x", count: 400) + ".pdf").utf8.count <= 255)
        #expect(HostFileStaging.safeName(String(repeating: "x", count: 400) + ".pdf").hasSuffix(".pdf"))
        // C1 controls and bidi overrides are control characters too.
        #expect(HostFileStaging.safeName("a\u{9B}b.txt") == "a_b.txt")
        #expect(HostFileStaging.safeName("invoice\u{202E}fdp.exe") == "invoice_fdp.exe")
        #expect(HostFileStaging.safeName("x\u{2066}y.txt") == "x_y.txt")
    }

    @Test("""
    @spec IOS-11.32: When the host stages a file upload, it shall first remove staged uploads older than 24 hours.
    """)
    func stagingSweepsStaleUploads() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = HostFileStaging(root: root)
        let old = try staging.stage(Data([1]), named: "old.txt", id: UUID())
        let oldFolder = old.deletingLastPathComponent()
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-25 * 60 * 60)], ofItemAtPath: oldFolder.path)
        let fresh = try staging.stage(Data([2]), named: "new.txt", id: UUID())
        #expect(!FileManager.default.fileExists(atPath: oldFolder.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    @Test("@spec IOS-11.38: While file and image uploads are in flight, the host shall reserve their declared byte counts against one shared budget until the corresponding buffers are released.")
    func reservesUploadCapacity() throws {
        let budget = HostUploadBudget(limit: 10)
        do {
            let first = try budget.reserve(6, id: UUID())
            defer { withExtendedLifetime(first) {} }
            #expect(throws: (any Error).self) { try budget.reserve(5, id: UUID()) }
        }
        _ = try budget.reserve(10, id: UUID())
    }

    @Test("@spec IOS-11.37: When an upload would exceed the host staging byte or file quota, the host shall evict the oldest complete uploads before writing the new one.")
    func stagingEnforcesQuotas() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = HostFileStaging(root: root, maximumBytes: 4, maximumFiles: 2)
        let a = try staging.stage(Data([1, 2, 3]), named: "a", id: UUID())
        let b = try staging.stage(Data([4, 5]), named: "b", id: UUID())
        #expect(!FileManager.default.fileExists(atPath: a.path))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: b.deletingLastPathComponent().path)
        _ = try staging.stage(Data([6]), named: "c", id: UUID())
        _ = try staging.stage(Data([7]), named: "d", id: UUID())
        #expect(!FileManager.default.fileExists(atPath: b.path))
        #expect(throws: (any Error).self) { try staging.stage(Data(count: 5), named: "e", id: UUID()) }
    }

    @Test func quotaProtectsAnUploadWaitingForTransport() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = HostFileStaging(root: root, maximumBytes: 2, maximumFiles: 1)
        let pending = try staging.stageForPaste(Data([1]), named: "pending", id: UUID())
        defer { withExtendedLifetime(pending) {} }
        #expect(throws: HostFileStaging.StagingError.quotaExceeded) {
            try staging.stage(Data([2]), named: "next", id: UUID())
        }
        let bytes = try Data(contentsOf: pending.url)
        #expect(bytes == Data([1]))
    }

    @Test("""
    @spec IOS-11.33: If a pane's shell cannot read the host's files, such as a pane relayed from another machine or one running in a dev container, then the host shall not advertise file uploads and shall reject one without writing a file or typing a path.
    """)
    func relayedPaneRejectsFileUpload() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let coordinator = make(recorder, root: root, supportsFiles: false)
        _ = upload(Data([1, 2, 3]), named: "a.pdf", to: coordinator)
        try await waitFor(recorder, events: 1)
        #expect(recorder.snapshot.allSatisfy { $0 == "error" })
        #expect(recorder.typed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    final class CoordinatorBox: @unchecked Sendable {
        var coordinator: TerminalAttachCoordinator?
    }

    /// The path is never typed when the paste is cancelled while the host
    /// writes the file, so the staged copy must not outlive the upload.
    @Test
    func stagedFileIsRemovedWhenItsPathIsNotTyped() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let box = CoordinatorBox()
        let pending = PendingUpload()
        let coordinator = make(recorder, root: root, dispatchImageCommit: { action in
            // The phone gives up (IOS-11.34 timeout) before the host types.
            if let id = pending.id { box.coordinator?.handleControl(.imagePaste(.cancel(id: id))) }
            action()
            recorder.record("commit-finished")
        })
        box.coordinator = coordinator
        let id = UUID()
        pending.id = id
        coordinator.handleControl(.imagePaste(.begin(id: id, byteCount: 3, fileName: "a.pdf")))
        coordinator.handleControl(.imagePaste(.chunk(id: id, offset: 0, data: Data([1, 2, 3]))))
        coordinator.handleControl(.imagePaste(.commit(id: id)))
        try await waitFor(recorder, events: 3)
        #expect(recorder.snapshot == ["file-available", "error", "commit-finished"])
        #expect(recorder.typed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(recorder.errors.allSatisfy { !$0.localizedCaseInsensitiveContains("image") })
    }

    final class PendingUpload: @unchecked Sendable {
        var id: UUID?
    }

    @Test
    func rejectedFileUploadDoesNotMentionImages() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let coordinator = make(recorder, root: root, supportsFiles: false)
        _ = upload(Data([1]), named: "a.pdf", to: coordinator)
        try await waitFor(recorder, events: 1)
        #expect(!recorder.errors.isEmpty)
        #expect(recorder.errors.allSatisfy { !$0.localizedCaseInsensitiveContains("image") })
    }

    @Test
    func imageUploadIsNotStagedAsAFile() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let recorder = Recorder()
        let coordinator = make(recorder, root: root)
        let id = UUID()
        coordinator.handleControl(.imagePaste(.begin(id: id, byteCount: 1)))
        coordinator.handleControl(.imagePaste(.chunk(id: id, offset: 0, data: Data([1]))))
        coordinator.handleControl(.imagePaste(.commit(id: id)))
        try await waitFor(recorder, events: 2)
        // Image uploads are disabled for this coordinator; the file path must not take them.
        #expect(recorder.snapshot.first == "file-available")
        #expect(recorder.snapshot.dropFirst().allSatisfy { $0 == "error" })
        #expect(recorder.typed.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
