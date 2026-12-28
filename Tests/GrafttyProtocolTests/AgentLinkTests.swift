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

    @Test("@spec PORTS-5.52: When a user activates a link, the application shall treat HTTP(S) links to localhost, a name that ends in .localhost, ::1 or any 127.0.0.0/8 address, in any form that browsers read as one of these, as links to the agent's host, match localhost and those names to that host's loopback listeners and a numeric address only to a listener at that exact address, and preserve the original URL separately from its authorized listener.")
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
        for (address, host) in [("[::1]", "::1"), ("[0:0:0:0:0:0:0:1]", "::1"), ("127.0.0.10", "127.0.0.10"), ("127.10", "127.0.0.10"),
                                ("2130706442", "127.0.0.10"), ("[::ffff:7f00:a]", "127.0.0.10")] {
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

    @Test("@spec PORTS-5.105: When a link or endpoint names a numeric host, the application shall read it as browsers do before applying any address rule: an IPv4 address as one to four decimal, octal or hexadecimal parts, and an IPv4-mapped IPv6 address as its IPv4 address; it shall reject a host whose last part is a number if the host isn't a valid IPv4 address, and shall otherwise use the name's ASCII form, however its characters are encoded.")
    func numericHosts() throws {
        func host(_ text: String) -> String? { BrowserDestination(host: text, port: 3000)?.host }
        for loopback in ["127.1", "127.0.1", "2130706433", "0x7f000001", "0X7F.1", "0177.0.0.1", "017700000001", "127.0.0.01", "127.1.",
                         "[::ffff:127.0.0.1]", "[::ffff:7f00:1]", "0:0:0:0:0:ffff:7f00:1"] {
            #expect(host(loopback) == "127.0.0.1", "\(loopback)")
            #expect(BrowserDestination(host: loopback, port: 3000)?.isLoopback == true, "\(loopback)")
            #expect(WorktreeAuthenticationURL.canonicalLoopbackHost(loopback) == "127.0.0.1", "\(loopback)")
        }
        for (text, address) in [("0", "0.0.0.0"), ("0x", "0.0.0.0"), ("0.0", "0.0.0.0"), ("[::ffff:0:0]", "0.0.0.0"), ("[::]", "::"),
                                ("2852039166", "169.254.169.254"), ("0xa9fea9fe", "169.254.169.254"), ("169.254.43518", "169.254.169.254"),
                                ("[::ffff:a9fe:a9fe]", "169.254.169.254"), ("[fe80::1%en0]", "fe80::1")] {
            #expect(host(text) == address, "\(text)")
            #expect(BrowserDestination(host: text, port: 3000)?.isBlocked == true, "\(text)")
        }
        for (text, address) in [("192.168.257", "192.168.1.1"), ("8.8.2056", "8.8.8.8"), ("4294967295", "255.255.255.255")] {
            #expect(host(text) == address, "\(text)")
        }
        for invalid in ["4294967296", "256.0.0.1", "127.0.0.256", "127.0.65536", "1.2.3.4.5", "08", "127..1", "example.1", "example.0x7f",
                        "99999999999999999999999999", "0x7g.1", "0x100000000"] {
            #expect(host(invalid) == nil, "\(invalid)")
        }
        // Each spelling is also written raw, as a decoded redirect address can be.
        for (encoded, plain) in [("%EF%BC%91%EF%BC%92%EF%BC%97.0.0.1", "127.0.0.1"), ("127%E3%80%820%E3%80%820%E3%80%821", "127.0.0.1"),
                                 ("%E2%91%A0%E2%91%A1%E2%91%A6.1", "127.0.0.1"), ("%EF%BD%8Cocalhost", "localhost"),
                                 ("local%C2%ADhost", "localhost"), ("local%E2%80%8Bhost", "localhost"), ("%EF%BC%90", "0.0.0.0"),
                                 (String(repeating: "0", count: 300) + "177.0.0.1", "127.0.0.1"),
                                 ("0x" + String(repeating: "0", count: 300) + "7f.1", "127.0.0.1")] {
            #expect(host(try #require(encoded.removingPercentEncoding)) == plain, "\(encoded)")
            let url = try #require(URL(string: "http://\(encoded):3000/a"))
            #expect(BrowserDestination(url: url)?.host == plain, "\(encoded)")
            #expect(AgentLink.handles(url), "\(encoded)")
            #expect(DeviceBrowserLink(url: url) == (plain == "0.0.0.0" ? .unopenable : .hostPage), "\(encoded)")
        }
        for (name, ascii) in [("münchen.de", "xn--mnchen-3ya.de"), ("m%C3%BCnchen.de", "xn--mnchen-3ya.de"),
                              ("例え.jp", "xn--r8jz45g.jp"), ("%E4%BE%8B%E3%81%88.jp", "xn--r8jz45g.jp")] {
            let url = try #require(URL(string: "https://\(name)/a"))
            #expect(BrowserDestination(url: url)?.host == ascii, "\(name)")
            #expect(!AgentLink.handles(url) && DeviceBrowserLink(url: url) == .publicPage, "\(name)")
        }
        for unreadable in ["127.0.0.1/", "example.com/@127.0.0.1", "a b.com", "１２７.0.0.1#", "::1／"] {
            #expect(host(unreadable) == nil, "\(unreadable)")
        }
        for name in ["1password.com", "0x7f000001.example.com", "127.0.0.1.example.com", "3com", "0xyz", "1.2.3.4a", "xn--e1afmkfd.com", "mini-1", "127.0.0.1a"] {
            #expect(host(name) == name, "\(name)")
            #expect(!AgentLink.handles(URL(string: "http://\(name):3000/")!), "\(name)")
        }
    }

    @Test("@spec PORTS-5.106: If a link from an agent on another host names an address that means something else on each machine, such as 0.0.0.0, a link-local address or a cloud metadata address, in any form that browsers read as one, or has no host that can be checked, then the application shall refuse it with an explanation, suggest localhost in place of 0.0.0.0 or [::], and never open it in this device's browser.", arguments: [
        ("http://0.0.0.0:3000/a?b=1", "http://localhost:3000/a?b=1"), ("http://0:3000", "http://localhost:3000"),
        ("http://[::]:3000/", "http://localhost:3000/"), ("http://[::ffff:0:0]:3000/", "http://localhost:3000/"),
        ("http://169.254.169.254/", nil), ("http://2852039166/", nil), ("http://[fe80::1]/", nil),
        ("http:127.0.0.1:3000/", nil), ("http:///127.0.0.1:3000/", nil), ("http:/127.0.0.1:3000/", nil),
        ("http://%EF%BC%90:3000/", "http://localhost:3000/"), ("http://127.0.0.1%2F:3000/", nil), ("http://a%20b.com/", nil), ("http://%FF.com/", nil),
    ] as [(String, String?)])
    func unopenableLinks(text: String, replacement: String?) async throws {
        let url = try #require(URL(string: text))
        #expect(AgentLink.handles(url))
        let direct = await #expect(throws: AgentLink.Failure.self) {
            try await AgentLink.resolve(url, in: row(), deviceID: owner) { _ in
                Issue.record("Asked the host")
                return .openResource(.agentPort(url))
            }
        }
        let relayed = #expect(throws: AgentLink.Failure.self) { try AgentLink.relayed(url, response: .openResource(.agentPort(url))) }
        #expect(direct?.message == BrowserPlace.cannotOpen(url, on: "This device"))
        #expect(relayed?.message == direct?.message)
        if let replacement { #expect(direct?.message.contains("Use \(replacement) instead") == true) }
        else { #expect(direct?.message.contains("instead") == false) }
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
