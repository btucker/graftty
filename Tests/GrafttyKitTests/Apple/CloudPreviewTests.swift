import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct CloudPreviewTests {
    let token = "0123456789abcdef0123456789abcdef"
    let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    var marker: String { "graftty-preview: \(token) \(digest) demo file.html" }

    @Test("@spec AGENT-6.302: When a hosted agent marks preview files in a completed reply, the host shall offer only well-formed snapshot references and keep ordinary messages intact.")
    func references() throws {
        var row = AgentChatItem(id: "a", turnID: nil, kind: .agent, text: "Ready\n" + marker, isComplete: true)
        CloudPreview.parse(&row)
        #expect(row.text == "Ready")
        #expect(row.cloudPreviews?.first?.filename == "demo file.html")
        for text in [marker + "/../secret", marker.replacingOccurrences(of: token, with: "../bad"), "hello"] {
            var invalid = AgentChatItem(id: "b", turnID: nil, kind: .agent, text: text, isComplete: true)
            CloudPreview.parse(&invalid)
            #expect(invalid.text == text)
            #expect(invalid.cloudPreviews == nil)
        }
        let example = "```text\n" + marker + "\n```"
        var code = AgentChatItem(id: "code", turnID: nil, kind: .agent, text: example, isComplete: true)
        CloudPreview.parse(&code)
        #expect(code.text == example)
        #expect(code.cloudPreviews == nil)
        var user = AgentChatItem(id: "c", turnID: nil, kind: .user, text: marker, isComplete: true)
        CloudPreview.parse(&user)
        #expect(user.cloudPreviews == nil)
    }

    @Test("@spec AGENT-6.303: When opening a Codex Cloud preview, the Mac shall use a locally selected SSH profile and accept only bounded bytes matching the offered digest.")
    func ssh() throws {
        let ref = try #require(CloudPreview.reference(marker))
        let args = try CloudPreview.sshArguments(profile: "cloud-demo", reference: ref)
        #expect(args.contains("cloud-demo"))
        #expect(args.contains("-T"))
        #expect(args.contains("-x"))
        #expect(args.contains("ControlMaster=no"))
        #expect(args.joined(separator: " ").contains("-S none"))
        #expect(!args.joined().contains(ref.filename))
        for profile in ["-F", "user@host", "x y", "x;echo", ""] {
            #expect(throws: ProviderError.self) { try CloudPreview.sshArguments(profile: profile, reference: ref) }
        }
        #expect(try CloudPreview.verify(Data("abc".utf8), reference: ref).filename == ref.filename)
        #expect(throws: ProviderError.self) { try CloudPreview.verify(Data("abd".utf8), reference: ref) }
        #expect(throws: ProviderError.self) { try CloudPreview.verify(Data(count: RemoteOpenOffer.maxBytes + 1), reference: ref) }
    }

    @Test func helperAndReaderPreserveBinaryOutput() async throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        let original = Data((0...255).map(UInt8.init))
        try original.write(to: fixture)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let helper = CloudPreview.instructions(codex: true)
        let start = try #require(helper.range(of: "import hashlib"))
        let result = try await Subprocess.run(.init(executable: "/usr/bin/python3",
            arguments: ["-I", "-S", "-c", String(helper[start.lowerBound...]), fixture.path],
            timeout: .seconds(10), timeoutLabel: "Test preview publisher"))
        #expect(result.status == 0)
        let marker = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
        let ref = try #require(CloudPreview.reference(marker))
        let output = URL(fileURLWithPath: "/tmp").appendingPathComponent(ref.output)
        defer { try? FileManager.default.removeItem(at: output) }
        let args = try CloudPreview.sshArguments(profile: "example", reference: ref)
        let command = try #require(args.last)
        let read = try await Subprocess.run(.init(executable: "/bin/sh", arguments: ["-c", command],
            timeout: .seconds(10), timeoutLabel: "Test preview reader"))
        #expect(read.status == 0)
        #expect(try CloudPreview.verify(read.stdout, reference: ref).bytes == original)
    }

    @Test @MainActor func abandonedTransfersReleaseTheirSnapshots() async throws {
        let transfer = CloudPreviewTransfer(lifetime: .zero)
        let file = FilePreviewLoader.Snapshot(filename: "a.txt", bytes: Data([1]))
        let result = await transfer.respond(.prepare(itemID: "demo"), allowed: { true }) { _ in [file] }
        guard case .offers = result else { Issue.record("Expected an offer"); return }
        for _ in 0..<100 where transfer.hasPendingFiles { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!transfer.hasPendingFiles)
    }

    @Test func profileMustResolveToCodexTunnel() {
        let profile = """
        hostname env-test
        hostkeyalias env-test
        proxycommand '/Applications/ChatGPT.app/Contents/Resources/codex' tcp-tunnel --proxy-url https://codex-portals.api.openai.com --environment-id env-test --port %p
        """
        #expect(CloudPreview.isCodexProfile(profile))
        #expect(CloudPreview.isCodexProfile(profile.replacingOccurrences(of: "--environment-id env-test", with: "--environment-id env-TEST")))
        #expect(!CloudPreview.isCodexProfile("hostname some-host"))
        #expect(!CloudPreview.isCodexProfile(profile.replacingOccurrences(of: "hostkeyalias env-test", with: "hostkeyalias other")))
        #expect(!CloudPreview.isCodexProfile(profile.replacingOccurrences(of: "--environment-id env-test", with: "--environment-id other")))
    }

    @Test func profilePersistsOnlyOnTheMac() async throws {
        try await MainActor.run {
            let suite = UUID().uuidString
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let library = CloudLibrary(defaults: defaults)
            var config = CloudConnection()
            config.auth = .codex
            config.allowPaired = true
            try library.save(config, key: "", replacing: nil)
            let session = try library.linkCodexThread(UUID().uuidString, config: config, path: "/repo", name: "Demo")
            try library.setPreviewProfile("test-alias", for: session)
            #expect(CloudLibrary(defaults: defaults).sessions.first?.previewSSHProfile == "test-alias")
            let shared = try JSONEncoder().encode(library.sharedSessions(path: "/repo"))
            #expect(!String(decoding: shared, as: UTF8.self).contains("test-alias"))
            try library.setPreviewProfile("", for: session)
            #expect(library.sessions.first?.previewSSHProfile == nil)
        }
    }

    @Test func claudeListsOnlyDownloadableSessionOutputs() async throws {
        var config = CloudConnection()
        config.auth = .direct
        let ref = try #require(CloudPreview.reference(marker))
        let client = CloudClient(config, unsavedKey: "example") { request in
            let url = try #require(request.url)
            #expect(url.path == "/v1/files")
            #expect(url.query?.contains("scope_id=sesn_one") == true)
            let json = """
            {"data":[
                {"id":"file_hidden","filename":"\(ref.output)","downloadable":false},
                {"id":"file_other","filename":"other","downloadable":true},
                {"id":"file_one","filename":"outputs/\(ref.output)","downloadable":true}
            ]}
            """
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let files = try await client.files(session: "sesn_one")
        #expect(try CloudPreview.resolve(ref, in: files).id == "file_one")
    }

    @Test func agentMessagesCarryPreviewReferencesOnly() throws {
        var log = CloudHistory()
        var prompt = CloudLaunch.message("Show the diagram")
        prompt["id"] = "prompt"
        guard case .item(let user) = log.apply(prompt).first else { Issue.record("Missing user message"); return }
        #expect(user.text == "Show the diagram")
        let message: [String: Any] = ["type": "agent.message", "id": "result", "content": [["text": marker]]]
        guard case .item(let reply) = log.apply(message).first else { Issue.record("Missing reply"); return }
        #expect(reply.cloudPreviews?.first?.token == token)
        #expect(!reply.text.contains(digest))
        #expect(log.apply(message).isEmpty)
    }

    @Test("@spec AGENT-6.304: While a hosted preview is transferring, the host shall limit reads to the originating Chat connection and reject further reads after revocation.")
    @MainActor func scopedReads() async throws {
        let transfer = CloudPreviewTransfer()
        let other = CloudPreviewTransfer()
        let file = FilePreviewLoader.Snapshot(filename: "a.txt", bytes: Data("abc".utf8))
        let response = await transfer.respond(.prepare(itemID: "a"), allowed: { true }) { _ in [file] }
        guard case .offers(let offers) = response, let id = offers.first?.id else {
            Issue.record("Expected an offer")
            return
        }
        let read = CloudPreviewRequest.read(id: id, offset: 1)
        #expect(await transfer.respond(.read(id: id, offset: -1), allowed: { true }) { _ in [] } == .unavailable)
        #expect(await transfer.respond(read, profile: "another-host", allowed: { true }) { _ in [] } == .unavailable)
        #expect(await other.respond(read, allowed: { true }) { _ in [] } == .unavailable)
        #expect(await transfer.respond(read, allowed: { true }) { _ in [] } == .chunk(Data("bc".utf8)))
        var shared = true
        let denied = await transfer.respond(.prepare(itemID: "b"), allowed: { shared }) { _ in
            shared = false
            return [file]
        }
        #expect(denied == .unavailable)
        guard case .offers(let next) = await transfer.respond(.prepare(itemID: "a"), allowed: { true }, load: { _ in [file] }),
              let nextID = next.first?.id else { Issue.record("Missing second offer"); return }
        let revoked = CloudPreviewRequest.read(id: nextID, offset: 0)
        #expect(await transfer.respond(revoked, allowed: { false }) { _ in [] } == .unavailable)
        #expect(await transfer.respond(revoked, allowed: { true }) { _ in [] } == .unavailable)
    }

    @Test("@spec AGENT-6.305: When a Claude Managed Agent offers a preview, the Mac shall resolve one matching downloadable output within that session and verify its content.")
    func claude() throws {
        let ref = try #require(CloudPreview.reference(marker))
        let file = CloudResource(id: "file_one", name: "graftty-preview-" + token)
        #expect(try CloudPreview.resolve(ref, in: [file]).id == file.id)
        #expect(throws: ProviderError.self) { try CloudPreview.resolve(ref, in: []) }
        #expect(throws: ProviderError.self) { try CloudPreview.resolve(ref, in: [file, file]) }
    }

    @Test("@spec AGENT-6.306: When adding role instructions to a cloud launch, the Mac shall offer only the shared sections applying to the selected worktree for review.")
    func roles() {
        let set = InstructionSet(documents: [
            "GRAFTTY.md": .parse("Project\n## Private\nhidden"),
            "support/GRAFTTY.md": .parse("Role\n## Private\nsecret"),
            "other/GRAFTTY.md": .parse("Unrelated")
        ])
        #expect(CloudLaunch.sharedRole(in: set, key: "support") == "Project\n\nRole")
        #expect(CloudLaunch.sharedRole(in: set, key: nil) == "Project")
    }
}
