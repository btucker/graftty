import Foundation
import Testing
import GrafttyProtocol

struct AgentLinkTests {
    let owner = RemoteDeviceID(value: "origin")
    func row(path: String = "/project", relay: Bool = false, id: String = "stable") -> WorktreePanes {
        WorktreePanes(path: path, displayName: "main", repoDisplayName: "repo", displayBranch: "main",
            state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil, layout: nil,
            origin: .init(deviceID: owner, deviceLabel: "Origin", relayDepth: relay ? 1 : 0),
            sidebar: .init(id: id, projectID: "repo", paneIDs: [relay ? "alias" : "session": "pane"]))
    }

    @Test("@spec PORTS-5.52: When a user activates a loopback link, the application shall classify only HTTP(S) localhost and 127.0.0.1 authorities and preserve the original URL separately from its authorized listener.")
    func exactAuthorities() async throws {
        for other in ["http://localhost.example/", "http://example.localhost/", "http://127.0.0.10/",
                      "http://localhost@outside.example/", "ftp://localhost/", "https://example.com/?q=localhost"] {
            #expect(!AgentLink.handles(URL(string: other)!))
        }
        let url = URL(string: "https://LoCaLhOsT/a%2Fb?x=1&x=2#section")!
        let link = try await AgentLink.resolve(url, in: row(), deviceID: owner) { request in
            #expect(request == .openResource(worktreeID: "/project", request: .port(443, host: "localhost")))
            return .openResource(.url(URL(string: "http://[::1]:443/")!))
        }
        #expect(link.url.absoluteString == url.absoluteString)
        #expect(link.listener.host == "::1")
    }

    @Test("@spec PORTS-5.53: If a link comes from a relay, then the application shall require a unique direct route matching the origin device and stable worktree identity before requesting a port.")
    func selectsOrigin() throws {
        let relay = row(path: "relay-worktree-a", relay: true)
        let other = RemoteDeviceID(value: "intermediate")
        #expect(relay.directSession("alias", in: row()) == "session")
        #expect(relay.directSession("wrong", in: row()) == nil)
        #expect(AgentLink.directRow(for: row(), deviceID: owner, rows: [row()]) == nil)
        #expect(!AgentLink.isDirect(relay, deviceID: other))
        #expect(!AgentLink.isDirect(row(), deviceID: other))
        #expect(AgentLink.directRow(for: relay, deviceID: other, rows: [row()]) == nil)
        #expect(AgentLink.directRow(for: relay, deviceID: owner, rows: [relay, row(id: "wrong"), row()]) == row())
        #expect(AgentLink.directRow(for: relay, deviceID: owner, rows: [row(), row(path: "/other")]) == nil)
    }

    @Test("@spec PORTS-5.54: If the source is unavailable or its port is denied or mismatched, then the application shall stop without opening a browser on another host.")
    func failures() async {
        let url = URL(string: "http://127.0.0.1:3000/")!
        await #expect(throws: AgentLink.Failure.self) {
            try await AgentLink.resolve(url, in: row(relay: true), deviceID: owner) { _ in
                Issue.record("Contacted the intermediary")
                return .ok
            }
        }
        for response in [WorktreeManagementResponse.error(code: "denied", message: "Denied", forceAllowed: false, shortStatus: nil),
                         .openResource(.url(URL(string: "http://[::1]:3000/")!)),
                         .openResource(.url(URL(string: "http://127.0.0.1:3001/")!)), .ok] {
            await #expect(throws: AgentLink.Failure.self) {
                try await AgentLink.resolve(url, in: row(), deviceID: owner) { _ in response }
            }
        }
    }
}
