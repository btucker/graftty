#if os(macOS)
import CryptoKit
import Foundation
import GrafttyProtocol

enum CloudPreview {
    typealias Reference = CloudPreviewReference

    // Cloud checkouts have no local control socket. Give both providers the
    // same small helper, with an output directory specific to the provider.
    static func instructions(codex: Bool) -> String {
        let directory = codex ? "/tmp" : "/mnt/session/outputs"
        return """
        Graftty cloud previews
        When asked to show a file or delivering a finished visual, use self-contained files. \
        For each preview run this Python 3 snippet with the file as argv[1]. \
        Copy the printed line exactly into your reply on its own line outside code fences. \
        Only publish files intended for the user. Limit 20 files, 20 MiB each, 50 MiB total.
        import hashlib, os, pathlib, sys, uuid
        src = pathlib.Path(sys.argv[1])
        assert src.is_file() and src.stat().st_size <= 20971520
        data = src.read_bytes()
        key = uuid.uuid4().hex
        with open("\(directory)/graftty-preview-" + key, "xb", opener=lambda p,f: os.open(p,f,0o600)) as out:
            out.write(data)
        print("graftty-preview:", key, hashlib.sha256(data).hexdigest(), src.name)
        """
    }

    static func reference(_ line: String) -> Reference? {
        let parts = line.split(separator: " ", maxSplits: 3)
        guard parts.count == 4, parts[0] == "graftty-preview:",
              parts[1].utf8.count == 32, parts[2].utf8.count == 64,
              parts[1].allSatisfy({ $0.isASCII && $0.isHexDigit }),
              parts[2].allSatisfy({ $0.isASCII && $0.isHexDigit }),
              parts[3].utf8.count <= 240, parts[3] != ".", parts[3] != "..",
              !parts[3].contains("/"), !parts[3].contains("\\"),
              parts[3].rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return Reference(token: String(parts[1]), digest: parts[2].lowercased(), filename: String(parts[3]))
    }

    static func parse(_ item: inout AgentChatItem) {
        guard item.kind == .agent, item.isComplete, item.text.contains("graftty-preview:") else { return }
        var refs: [Reference] = []
        var body = ""
        var fence: String?
        item.text.enumerateLines { line, stop in
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let closing = fence {
                if trimmed.hasPrefix(closing) { fence = nil }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(while: { $0 == trimmed.first }))
            } else if line.hasPrefix("graftty-preview:"), let ref = reference(line) {
                refs.append(ref)
                stop = refs.count > FilePreviewLoader.maximumFiles
                return
            }
            body += line + "\n"
        }
        guard (1...FilePreviewLoader.maximumFiles).contains(refs.count) else { return }
        item.cloudPreviews = refs
        item.text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.text.isEmpty { item.text = "Files ready for preview" }
    }

    static func verify(_ bytes: Data, reference: Reference) throws -> FilePreviewLoader.Snapshot {
        guard bytes.count <= RemoteOpenOffer.maxBytes,
              SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == reference.digest else {
            throw ProviderError("The preview is too large or its contents changed. Ask for another preview.")
        }
        return .init(filename: reference.filename, bytes: bytes)
    }

    static func resolve(_ reference: Reference, in files: [CloudResource]) throws -> CloudResource {
        let matches = files.filter { $0.name == reference.output }
        guard matches.count == 1, let file = matches.first else {
            throw ProviderError("Claude hasn’t published a unique matching file yet. Try again shortly.")
        }
        return file
    }

    static func validProfile(_ profile: String) -> Bool {
        CloudConnection.validID(profile) && !profile.hasPrefix("-") && !profile.hasPrefix("_")
    }

    // Refuse raw hostnames and stale aliases. Desktop pins the environment's
    // host key under the same ID it passes to the Codex tunnel.
    static func isCodexProfile(_ config: String) -> Bool {
        let lines = config.split(separator: "\n")
        func value(_ key: String) -> String? {
            lines.first { $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) }
        }
        guard let host = value("hostname"), CloudConnection.validID(host),
              host == value("hostkeyalias"), let proxy = value("proxycommand") else { return false }
        let words = proxy.split(separator: " ")
        guard words.contains("tcp-tunnel"), let index = words.firstIndex(of: "--environment-id"),
              words.indices.contains(index + 1) else { return false }
        // OpenSSH folds HostName and HostKeyAlias to lowercase in -G
        // output, preserving the original case of ProxyCommand arguments.
        let environment = String(words[index + 1])
        return CloudConnection.validID(environment) && environment.lowercased() == host.lowercased()
    }

    private static func checkProfile(_ name: String) async throws {
        guard validProfile(name) else {
            throw ProviderError("Select Preview SSH on the host Mac and enter this task’s Codex Desktop SSH profile.")
        }
        let result = try await Subprocess.run(.init(executable: "/usr/bin/ssh", arguments: ["-G", "-T", name],
            standardInput: URL(fileURLWithPath: "/dev/null"), captureLimit: 65536, stdoutOnly: true,
            timeout: .seconds(10), timeoutLabel: "Check SSH profile", terminatesOnCancellation: true))
        guard result.status == 0, isCodexProfile(String(decoding: result.stdout, as: UTF8.self)) else {
            throw ProviderError("This SSH profile does not match a Codex Cloud tunnel. Set up SSH for the task in Codex Desktop.")
        }
    }

    static func sshArguments(profile: String, reference: Reference) throws -> [String] {
        guard validProfile(profile), reference.token.utf8.count == 32,
              reference.token.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
            throw ProviderError("Set up this thread’s SSH profile in Codex Desktop, then select it in the Mac’s Cloud Chat.")
        }
        // No filename or agent-supplied path reaches the shell. The only
        // variable part of the remote command is the validated hex token.
        let script = """
        import os,stat,sys
        fd=os.open("/tmp/\(reference.output)",os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
        info=os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size>\(RemoteOpenOffer.maxBytes): sys.exit(1)
        sys.stdout.buffer.write(os.fdopen(fd,"rb").read(\(RemoteOpenOffer.maxBytes + 1)))
        """
        return ["-T", "-x", "-S", "none", "-o", "ControlMaster=no",
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
                "-o", "ClearAllForwardings=yes", "-o", "ConnectTimeout=15", profile, "python3 -I -S -c '\(script)'"]
    }

    static func fetch(_ refs: [Reference], config: CloudConnection, session: CloudSession) async throws -> [FilePreviewLoader.Snapshot] {
        try await withThrowingTaskGroup(of: [FilePreviewLoader.Snapshot].self) { group in
            group.addTask { try await download(refs, config: config, session: session) }
            group.addTask {
                try await Task.sleep(for: CloudPreviewRequest.prepareTimeout)
                throw ProviderError("The preview timed out. Try a smaller collection.")
            }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    private static func download(_ refs: [Reference], config: CloudConnection,
                                 session: CloudSession) async throws -> [FilePreviewLoader.Snapshot] {
        let client = CloudClient(config)
        var files: [CloudResource] = []
        if config.isCodex {
            try await checkProfile(session.previewSSHProfile ?? "")
        } else {
            for attempt in 0...3 {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                files = try await client.files(session: session.sessionID)
                if refs.allSatisfy({ ref in files.contains { $0.name == ref.output } }) { break }
            }
        }
        var result: [FilePreviewLoader.Snapshot] = []
        var remaining = FilePreviewLoader.maximumTotalBytes
        for ref in refs {
            try Task.checkCancellation()
            let bytes: Data
            if config.isCodex {
                let args = try sshArguments(profile: session.previewSSHProfile ?? "", reference: ref)
                let process = try await Subprocess.run(.init(executable: "/usr/bin/ssh", arguments: args,
                    standardInput: URL(fileURLWithPath: "/dev/null"), captureLimit: RemoteOpenOffer.maxBytes + 1,
                    stdoutOnly: true, timeout: .seconds(45), timeoutLabel: "Cloud preview", terminatesOnCancellation: true))
                guard process.status == 0 else {
                    throw ProviderError("Couldn’t read the preview. Check the Codex SSH profile, active environment and Python 3.")
                }
                bytes = process.stdout
            } else {
                bytes = try await client.previewBytes(try resolve(ref, in: files))
            }
            guard bytes.count <= remaining else { throw FilePreviewLoader.Failure.tooLarge }
            remaining -= bytes.count
            result.append(try verify(bytes, reference: ref))
        }
        return result
    }
}
#endif
