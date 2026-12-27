import Foundation
import GrafttyProtocol
import Testing
@testable import GrafttyMobileKit

struct WorktreePortClientTests {
    private let port = WorktreePort(port: 3000, scope: .loopback, processName: "vite")
    private func row(route: WorktreeRoute? = nil, ports: [WorktreePort]? = nil) -> WorktreePanes {
        WorktreePanes(path: "/project", displayName: "main", repoDisplayName: "repo",
            displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil,
            stats: nil, attentionText: nil, layout: nil, route: route, ports: ports ?? [port])
    }

    #if canImport(UIKit)
    @MainActor
    @Test("@spec PORTS-5.59: When a mobile link comes from a relayed pane, the application shall use the paired origin and its corresponding session even if the delivering host advertises the same project and port.")
    func mobileAgentOrigin() throws {
        let device = RemoteDeviceID(value: "origin")
        let origin = Host(label: "Origin", baseURL: URL(string: "tailcat:")!, remoteDeviceID: device)
        let relay = Host(label: "Relay", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .init(value: "relay"))
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in nil })
        feed.setHosts([relay, origin])
        func snapshot(relayed: Bool) -> WorktreePanes {
            WorktreePanes(path: relayed ? "relay-worktree-a" : "/project", displayName: "main", repoDisplayName: "repo",
                displayBranch: "main", state: .running, isMainCheckout: true, prBadge: nil, stats: nil,
                attentionText: nil, layout: nil,
                origin: .init(deviceID: device, deviceLabel: "Origin", relayDepth: relayed ? 1 : 0),
                sidebar: .init(id: "stable", projectID: "repo", paneIDs: [relayed ? "alias" : "origin-pane": "pane"]),
                ports: [port])
        }
        let source = snapshot(relayed: true)
        feed.receive(.frame(.snapshot([row(), source])), from: relay)
        let link = MobileAgentLink(url: URL(string: "http://localhost:3000/")!, host: relay, worktree: source, session: "alias")
        #expect(throws: AgentLink.Failure.self) { try link.route(feed: feed) }
        feed.receive(.frame(.snapshot([snapshot(relayed: false)])), from: origin)
        let (host, target, session) = try link.route(feed: feed)
        #expect(host.id == origin.id)
        #expect(target.path == "/project")
        #expect(session == "origin-pane")
        let direct = MobileAgentLink(url: link.url, host: relay, worktree: row(), session: "direct")
        #expect(try direct.route(feed: feed).0.id == relay.id)
    }
    @MainActor
    @Test("@spec PORTS-5.63: If only a relay has a live mobile feed, then the application shall require a single saved origin and a current agent alias and prefer the direct feed when it returns.")
    func relaySelection() throws {
        let device = RemoteDeviceID.generate()
        let origin = Host(label: "Origin", baseURL: URL(string: "tailcat:")!, remoteDeviceID: device)
        let relay = Host(label: "Relay", baseURL: URL(string: "tailcat:")!, remoteDeviceID: .generate())
        let feed = MultiHostFeed(coordinator: nil, updates: { _ in nil })
        func snapshot(_ relayed: Bool, assignment: String = "live") -> WorktreePanes {
            let path = relayed ? "relay-worktree-fixture" : "/fixture"
            let session = relayed ? "relay-pane-fixture" : "fixture"
            return WorktreePanes(path: path, displayName: "main", repoDisplayName: "repo", displayBranch: "main",
                state: .running, isMainCheckout: true, prBadge: nil, stats: nil, attentionText: nil,
                layout: .leaf(sessionName: session, title: "", attentionText: nil, isBusy: false, attentionSource: nil),
                origin: .init(deviceID: device, deviceLabel: "Origin", relayDepth: relayed ? 1 : 0),
                route: relayed ? .init(repositoryID: "relay-repository-fixture", worktreeID: path) : nil,
                sidebar: .init(id: "stable", projectID: "repo", paneIDs: [session: "pane"]),
                agents: [.init(id: "agent", name: "Fixture", provider: "codex", status: "running",
                               sessionName: session, assignmentID: assignment)])
        }
        let source = snapshot(true)
        let request = MobileAgentLink(url: URL(string: "https://localhost:3000/")!, host: relay,
                                      worktree: source, session: "relay-pane-fixture")
        feed.setHosts([relay])
        feed.receive(.frame(.snapshot([source])), from: relay)
        #expect(throws: AgentLink.Failure.self) { try request.relayRoute(feed: feed) }
        feed.setHosts([relay, origin])
        let (hop, owner, route) = try #require(try request.relayRoute(feed: feed))
        #expect(hop.id == relay.id && owner.id == origin.id && route.target.device == device)
        feed.receive(.frame(.snapshot([snapshot(true, assignment: "replaced")])), from: relay)
        #expect(throws: AgentLink.Failure.self) { try request.relayRoute(feed: feed) }
        feed.receive(.frame(.snapshot([source])), from: relay)
        feed.receive(.frame(.snapshot([snapshot(false)])), from: origin)
        #expect(try request.relayRoute(feed: feed) == nil)
        #expect(try request.route(feed: feed).2 == "fixture")
    }
    #endif

    @Test("@spec PORTS-5.4: When an iPhone or iPad user taps a worktree port, the application shall request approval for that worktree's listener and open the returned URL in the paired host browser through the authenticated connection.")
    func tapRequestsWorktreeScopedApproval() async throws {
        var requests: [WorktreeManagementRequest] = []
        let url = try await WorktreePortClient.open(port, in: row()) { request in
            requests.append(request)
            return .openResource(.url(try #require(port.url)))
        }
        #expect(url == port.url)
        #expect(requests == [.openResource(worktreeID: "/project", request: .port(3000))])
    }

    @Test("@spec PORTS-5.5: If a worktree port is stale, denied, or belongs to a relayed Mac without a browser route, then the application shall report the failure and shall not open a URL on the wrong host.")
    func rejectsStaleRelayedAndDeniedPorts() async throws {
        for worktree in [row(ports: []), row(route: .init(repositoryID: "relay-repository-1", worktreeID: "relay-worktree-1"))] {
            await #expect(throws: WorktreePortClient.Failure.self) {
                try await WorktreePortClient.open(port, in: worktree) { _ in
                    Issue.record("An unavailable port must not request a tunnel")
                    return .openResource(.url(try #require(port.url)))
                }
            }
        }
        do {
            _ = try await WorktreePortClient.open(port, in: row()) { _ in
                .error(code: "port-tunnel-disabled", message: "Port tunnels are disabled.", forceAllowed: false, shortStatus: nil)
            }
            Issue.record("Denied ports must fail")
        } catch { #expect(error.localizedDescription == "Port tunnels are disabled.") }
        await #expect(throws: WorktreePortClient.Failure.self) {
            try await WorktreePortClient.open(port, in: row()) { _ in
                .openResource(.url(URL(string: "http://localhost:9000/")!))
            }
        }
    }
    @Test func authenticationPreservesTheURLAndRejectsMismatchedHosts() async throws {
        let url = URL(string: "https://example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A43210%2Fcallback&state=unchanged")!
        var sent: WorktreeManagementRequest?
        let preview = try await WorktreePortClient.authenticate(url, in: "/project") { request in
            sent = request
            return .openResource(.authentication(url: url, callbackHost: "127.0.0.1"))
        }
        #expect(sent == .openResource(worktreeID: "/project", request: .authenticate(url)))
        #expect(preview.url == url && preview.callbackHost == "127.0.0.1")
        for host in ["example.com", "::1"] {
            await #expect(throws: WorktreePortClient.Failure.self) {
                try await WorktreePortClient.authenticate(url, in: "/project") { _ in
                    .openResource(.authentication(url: url, callbackHost: host))
                }
            }
        }
        await #expect(throws: WorktreePortClient.Failure.self) {
            try await WorktreePortClient.authenticate(url, in: "relay-worktree-other") { _ in
                Issue.record("Relayed authentication must not route to the intermediary")
                return .ok
            }
        }
    }

}
