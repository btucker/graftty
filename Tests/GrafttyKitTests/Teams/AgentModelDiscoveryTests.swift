import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyKit

@Suite("@spec AGENT-5.38: When a client requests model suggestions, the execution host shall cache discovered IDs separately for each provider, share concurrent probes and return an empty list if discovery fails or times out.")
struct AgentModelDiscoveryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var environment: [String: String] { ["HOME": root.path, "PATH": root.path] }

    private func fixture(_ provider: TeamHookRuntime, _ script: String) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent(provider.executable)
        try ("#!/bin/sh\nset -eu\necho probe >> \"$HOME/\(provider.executable).calls\"\n" + script)
            .write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    @Test func skipsAliasedLaunchWrappers() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("agent-hooks/bin")
        let alias = root.appendingPathComponent("wrappers")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: bin)
        try fixture(.antigravity, "printf 'real\\tReal\\n'")
        let wrapper = bin.appendingPathComponent("agy")
        try "#!/bin/sh\nprintf 'wrapper\\tWrapper\\n'".write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let path = "\(alias.path):\(bin.path)/:\(root.path)"
        let discovery = AgentModelDiscovery(environment: ["HOME": root.path, "PATH": path])
        #expect(await discovery.models(for: .antigravity) == ["real"])
    }

    @Test func isolatedHostAndProviderCaches() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(.codex, #"""
        [ "$*" = "debug models" ]
        echo '{"models":[{"slug":"c1","visibility":"list"},{"slug":"hidden","visibility":"hide"},{"slug":"c1","visibility":"list"}]}'
        """#)
        try fixture(.claude, #"""
        [ "$*" = "--print --safe-mode --no-session-persistence --strict-mcp-config --input-format stream-json --output-format stream-json --verbose" ]
        read -r request
        [ "$request" = '{"type":"control_request","request_id":"graftty-models","request":{"subtype":"initialize"}}' ]
        if read -r extra; then exit 1; fi
        echo '{"type":"system","subtype":"ui_invalidate"}'
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"graftty-models","response":{"models":[{"value":"default"},{"value":"alias","resolvedModel":"other"}]}}}'
        """#)
        try fixture(.antigravity, #"""
        [ "$*" = "models" ]
        printf 'Fetching available models...\na/1\tFirst model\na/2\tSecond model\n--flag\tIgnored\n'
        """#)
        let discovery = AgentModelDiscovery(environment: environment)
        async let first = discovery.models(for: .codex)
        async let second = discovery.models(for: .codex)
        let results = await [first, second]
        #expect(results == [["c1"], ["c1"]])
        #expect(await discovery.models(for: .codex) == ["c1"])
        #expect(await discovery.models(for: .claude) == ["alias"])
        #expect(await discovery.models(for: .antigravity) == ["a/1", "a/2"])
        #expect(try String(contentsOf: root.appendingPathComponent("codex.calls"), encoding: .utf8) == "probe\n")

        try fixture(.codex, #"echo '{"models":[{"slug":"other","visibility":"list"}]}'"#)
        let otherHost = AgentModelDiscovery(environment: environment)
        #expect(await otherHost.models(for: .codex) == ["other"])
        #expect(await discovery.models(for: .codex) == ["c1"])
    }

    @Test func unavailableProviders() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(.claude, "echo 'malformed'")
        try fixture(.antigravity, #"printf 'unexpected\tIgnored\n'; exit 1"#)
        let discovery = AgentModelDiscovery(environment: environment)
        for provider in TeamHookRuntime.allCases {
            #expect(await discovery.models(for: provider).isEmpty)
        }
        #expect(await discovery.models(for: .claude).isEmpty)
        #expect(try String(contentsOf: root.appendingPathComponent("claude.calls"), encoding: .utf8) == "probe\n")
    }

    @Test func boundedProbe() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try fixture(.antigravity, #"printf 'slow\tSlow model\n'; exec /bin/sleep 2"#)
        let discovery = AgentModelDiscovery(environment: environment, timeout: .milliseconds(100))
        #expect(await discovery.models(for: .antigravity).isEmpty)
    }
}
