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

    @Test("@spec PORTS-5.52: When a user activates a link, the application shall treat HTTP(S) links to localhost, a name that ends in .localhost, ::1 or any 127.0.0.0/8 address as links to the agent's host, match localhost and those names to that host's loopback listeners and a numeric address only to a listener at that exact address, and preserve the original URL separately from its authorized listener.")
    func exactAuthorities() async throws {
        for other in ["http://localhost.example/", "http://examplelocalhost/", "http://127.0.0.256/", "http://128.0.0.1/", "http://[::2]/",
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
        for name in ["app.localhost", "A.B.LocalHost", "localhost.", "app.localhost."] {
            let url = try #require(URL(string: "http://\(name):3000/a"))
            #expect(AgentLink.handles(url) && DeviceBrowserLink(url: url) == .hostPage)
            let link = try await AgentLink.resolve(url, in: row(), deviceID: owner) { request in
                // An older host knows only the plain name.
                #expect(request == .openResource(worktreeID: "/project", request: .port(3000, host: "localhost")))
                return .openResource(.agentPort(URL(string: "http://127.0.0.1:3000/")!))
            }
            #expect(link.url == url && link.listener.host == "127.0.0.1")
            for host in ["localhost", "127.0.0.1", "::1"] {
                #expect(AgentLink.accepts(try #require(BrowserDestination(host: host, port: 3000)), for: name))
            }
            #expect(!AgentLink.accepts(try #require(BrowserDestination(host: "127.0.0.10", port: 3000)), for: name))
        }
        for (address, host) in [("[::1]", "::1"), ("[0:0:0:0:0:0:0:1]", "::1"), ("127.0.0.10", "127.0.0.10")] {
            let url = try #require(URL(string: "http://\(address):3000/a?redirect_uri=http%3A%2F%2Flocalhost%3A9999%2Fcb"))
            #expect(AgentLink.handles(url) && DeviceBrowserLink(url: url) == .hostPage)
            let link = try await AgentLink.resolve(url, in: row(), deviceID: owner) { request in
                #expect(request == .openResource(worktreeID: "/project", request: .port(3000, host: host)))
                return .openResource(.agentPort(url))
            }
            #expect(link.url == url && link.listener == BrowserDestination(host: host, port: 3000))
            for other in ["localhost", "127.0.0.1", "127.0.0.11"] {
                let listener = try #require(URL(string: "http://\(other):3000/"))
                await #expect(throws: AgentLink.Failure.self) {
                    try await AgentLink.resolve(url, in: row(), deviceID: owner) { _ in .openResource(.agentPort(listener)) }
                }
                #expect(throws: AgentLink.Failure.self) {
                    try AgentLink.relayed(url, response: .openResource(.agentPort(listener)))
                }
            }
        }
        #expect(!AgentLink.accepts(try #require(BrowserDestination(host: "127.0.0.10", port: 3000)), for: "localhost"))
    }

    @Test("@spec PORTS-5.53: When a direct route is available for a relayed link, the application shall prefer a unique match for the origin device and stable worktree identity.")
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

    @Test("@spec PORTS-5.60: If a relayed agent pane has changed assignments or stopped, then the application shall refuse the link even when the pane ID still matches.")
    func staleAssignment() {
        func agentRow(relayed: Bool, assignment: String, status: String = "running") -> WorktreePanes {
            let session = relayed ? "alias" : "session"
            return row(path: relayed ? "relay-worktree-a" : "/project", relay: relayed).with(
                layout: .leaf(sessionName: session, title: "", attentionText: nil, isBusy: false, attentionSource: nil),
                agents: [.init(id: "agent", name: "Fixture", provider: "codex", status: status,
                               sessionName: session, assignmentID: assignment)])
        }
        let source = agentRow(relayed: true, assignment: "A")
        #expect(source.directSession("alias", in: agentRow(relayed: false, assignment: "A")) == "session")
        #expect(source.directSession("alias", in: agentRow(relayed: false, assignment: "B")) == nil)
        #expect(source.directSession("alias", in: agentRow(relayed: false, assignment: "A", status: "exited")) == nil)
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
