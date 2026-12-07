import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct FilePasteHostTests {
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var inputs: [Data] = []
        func record(_ event: String) { lock.withLock { events.append(event) } }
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
        _ recorder: Recorder, root: URL, supportsFiles: Bool = true
    ) -> TerminalAttachCoordinator {
        let coordinator = TerminalAttachCoordinator(
            sessionName: "file-pane", clientID: DisplayClientID("phone"), defaultKind: .ios,
            ownershipStore: SessionDisplayOwnershipStore(),
            broadcaster: DisplayOwnershipBroadcaster(store: SessionDisplayOwnershipStore()),
            sendText: { text in
                switch try? WebControlEnvelope.parse(Data(text.utf8)) {
                case .imagePaste(.result(_, let error)): recorder.record(error == nil ? "success" : "error")
                case .imagePaste(.fileAvailable): recorder.record("file-available")
                default: break
                }
            }, resize: { _ in },
            write: { recorder.input($0) },
            supportsImagePaste: false,
            pasteImage: { _ in recorder.record("clipboard"); return true },
            fileStaging: supportsFiles ? HostFileStaging(root: root) : nil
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
        for _ in 0..<500 where recorder.snapshot.count < count {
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

    @Test("""
    @spec IOS-11.33: If a pane's shell cannot read the host's files, such as a pane relayed from another machine, then the host shall not advertise file uploads and shall reject one without writing a file or typing a path.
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
