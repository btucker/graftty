#if os(macOS)
import Foundation
import GrafttyProtocol
import Testing
import os
@testable import GrafttyKit

/// Answers provider requests by path and remembers every request made.
final class CloudAgentFixtureTransport: Sendable {
    typealias Reply = (status: Int, body: String)
    private let requests = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let reply: @Sendable (URL) async throws -> Reply

    init(_ reply: @escaping @Sendable (URL) async throws -> Reply) { self.reply = reply }

    var recorded: [URLRequest] { requests.withLock { $0 } }
    func count(_ path: String) -> Int { recorded.count { $0.url?.path == "/v1/" + path } }

    func client(_ connection: CloudConnection? = nil) -> CloudClient {
        var config = connection ?? CloudConnection()
        if connection == nil { config.auth = .direct }
        return CloudClient(config, unsavedKey: "example") { request in
            self.requests.withLock { $0.append(request) }
            let url = try #require(request.url)
            let (status, body) = try await self.reply(url)
            return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
    }

    static func list(_ rows: [String], next: String? = nil) -> Reply {
        (200, #"{"data":[\#(rows.joined(separator: ","))],"next_page":\#(next.map { "\"\($0)\"" } ?? "null")}"#)
    }

    static func session(_ id: String, title: String? = "Demo", status: String = "idle", created: String = "2026-12-20T10:00:00Z",
                        updated: String = "2026-12-23T10:00:00.123Z", agent: String = "agent_1", repo: String? = nil,
                        deployment: String? = nil) -> String {
        let resources = repo.map { #"[{"type":"file","id":"file_1"},{"type":"github_repository","url":"\#($0)"}]"# } ?? "[]"
        return #"""
        {"id":"\#(id)","title":\#(title.map { "\"\($0)\"" } ?? "null"),"status":"\#(status)","created_at":"\#(created)","updated_at":"\#(updated)",\#
        "agent":{"id":"\#(agent)","name":"Triage"},"resources":\#(resources),"deployment_id":\#(deployment.map { "\"\($0)\"" } ?? "null")}
        """#
    }
}

struct ClaudeCloudAgentSourceTests {
    private typealias Fixture = CloudAgentFixtureTransport

    @Test("@spec CLOUD-1.1: When discovering cloud agents, the Mac shall list sessions, deployments and failed deployment runs using read-only requests.")
    func discoversEverythingReadOnly() async throws {
        let transport = Fixture { url in
            switch url.path {
            case "/v1/sessions":
                return url.query?.contains("page=two") == true
                    ? Fixture.list([Fixture.session("sesn_b", repo: "https://github.com/example/app", deployment: "depl_1"),
                                    Fixture.session("bad/id"), Fixture.session("sesn_new", status: "unheard_of")])
                    : Fixture.list([Fixture.session("sesn_a", status: "running")], next: "two")
            case "/v1/deployments":
                return Fixture.list([#"{"id":"depl_1","name":"Nightly","agent":{"id":"agent_1"},"status":"paused","paused_reason":{"type":"error"},"schedule":{"last_run_at":"2026-12-22T02:00:09Z","upcoming_runs_at":["2026-12-24T02:00:00Z"]},"resources":[]}"#])
            case "/v1/deployment_runs":
                #expect(url.query?.contains("has_error=true") == true)
                return Fixture.list([#"{"id":"drun_1","deployment_id":"depl_1","created_at":"2026-12-23T02:00:00Z","session_id":null,"error":{"type":"unknown_error","message":"No environment"}}"#])
            default: return (500, "{}")
            }
        }
        let snapshot = try await ClaudeCloudAgentSource(client: transport.client()).snapshot(full: true, refreshing: [])
        #expect(snapshot.sessions.map(\.id) == ["sesn_a", "sesn_b"])
        #expect(snapshot.sessions.first?.status == .running)
        #expect(snapshot.sessions.last?.repositories == ["https://github.com/example/app"])
        #expect(snapshot.sessions.last?.deploymentID == "depl_1")
        #expect(snapshot.sessions.last?.agentName == "Triage")
        let deployment = try #require(snapshot.deployments?.first)
        #expect(deployment.name == "Nightly" && deployment.isPaused && deployment.pausedByError && deployment.isScheduled)
        #expect(deployment.nextRun == ISO8601DateFormatter().date(from: "2026-12-24T02:00:00Z"))
        #expect(deployment.lastRun == ISO8601DateFormatter().date(from: "2026-12-22T02:00:09Z"))
        #expect(snapshot.failedRuns?.map(\.deploymentID) == ["depl_1"])
        #expect(transport.recorded.allSatisfy { ($0.httpMethod ?? "GET") == "GET" && $0.httpBody == nil })
    }

    @Test("@spec CLOUD-1.2: While refreshing between full scans, the Mac shall read the newest page and individually refresh only known sessions missing from it.")
    func incrementalRefresh() async throws {
        let transport = Fixture { url in
            switch url.path {
            case "/v1/sessions": return Fixture.list([Fixture.session("sesn_a")], next: "two")
            case "/v1/sessions/sesn_old": return (200, Fixture.session("sesn_old"))
            case "/v1/sessions/sesn_gone": return (404, "{}")
            default: return Fixture.list([])
            }
        }
        let snapshot = try await ClaudeCloudAgentSource(client: transport.client())
            .snapshot(full: false, refreshing: ["sesn_a", "sesn_old", "sesn_gone"])
        #expect(Set(snapshot.sessions.map(\.id)) == ["sesn_a", "sesn_old"])
        #expect(transport.count("sessions") == 1)
        #expect(transport.count("sessions/sesn_old") == 1)
        #expect(transport.count("sessions/sesn_a") == 0)
    }

    @Test("@spec CLOUD-1.3: If a workspace has more than 20 pages of sessions, then the Mac shall stop the scan at 20 pages.")
    func boundedScan() async throws {
        let pages = OSAllocatedUnfairLock(initialState: 0)
        let transport = Fixture { url in
            guard url.path == "/v1/sessions" else { return Fixture.list([]) }
            let page = pages.withLock { $0 += 1; return $0 }
            return Fixture.list([Fixture.session("sesn_\(page)")], next: "p\(page)")
        }
        let snapshot = try await ClaudeCloudAgentSource(client: transport.client()).snapshot(full: true, refreshing: [])
        #expect(transport.count("sessions") == 20)
        #expect(snapshot.sessions.count == 20)
    }

    @Test("@spec CLOUD-1.4: If deployments cannot be read, then the Mac shall still report the sessions it read.")
    func partialFailure() async throws {
        let transport = Fixture { url in
            url.path == "/v1/sessions" ? Fixture.list([Fixture.session("sesn_a")]) : (403, "{}")
        }
        let snapshot = try await ClaudeCloudAgentSource(client: transport.client()).snapshot(full: true, refreshing: [])
        #expect(snapshot.sessions.map(\.id) == ["sesn_a"])
        #expect(snapshot.deployments == nil)
        #expect(snapshot.failedRuns == nil)
    }

    private static let ask = #"{"id":"req","type":"agent.tool_use","name":"bash","evaluated_permission":"ask"}"#
    private static func idle(_ reason: String) -> String {
        #"{"id":"idle","type":"session.status_idle","stop_reason":{"type":"\#(reason)","event_ids":["req"]}}"#
    }

    @Test("@spec CLOUD-1.5: When a session's activity changes, the Mac shall derive its phase from its newest events.", arguments: [
        ("idle", [idle("requires_action"), ask], CloudAgentPhase.needsApproval),
        ("idle", [idle("requires_action")], .needsApproval),
        ("idle", [idle("budget_reached")], .budgetReached),
        ("idle", [idle("end_turn")], .finished),
        ("running", [ask, #"{"id":"run","type":"session.status_running"}"#], .needsApproval),
        ("running", [#"{"id":"run","type":"session.status_running"}"#, idle("requires_action")], .working),
        ("rescheduling", [], .working),
        ("terminated", [], .ended),
    ])
    func phases(status: String, newestFirst: [String], expected: CloudAgentPhase) async throws {
        let transport = Fixture { url in
            url.path.hasSuffix("/events") ? Fixture.list(newestFirst, next: "older") : Fixture.list([Fixture.session("sesn_a", status: status)])
        }
        let discovery = ClaudeCloudAgentSource(client: transport.client())
        let session = try #require(try await discovery.snapshot(full: false, refreshing: []).sessions.first)
        #expect(try await discovery.phase(of: session) == expected)
        #expect(transport.count("sessions/sesn_a/events") == (status == "terminated" ? 0 : 1))
    }

    private static func customCall(_ permission: String) -> String {
        #"{"id":"call","type":"agent.custom_tool_use","name":"lookup","evaluated_permission":"\#(permission)"}"#
    }
    private static func waiting(for ids: String) -> String {
        #"{"id":"idle","type":"session.status_idle","stop_reason":{"type":"requires_action","event_ids":[\#(ids)]}}"#
    }

    @Test("@spec CLOUD-1.47: While a cloud agent waits only for custom tools that another program answers, the Mac shall show it as working.", arguments: [
        ([waiting(for: #""call""#), customCall("allow")], CloudAgentPhase.working),
        ([waiting(for: #""call""#), customCall("ask")], .needsApproval),
        ([waiting(for: #""req","call""#), customCall("allow"), ask], .needsApproval),
        // An asking call can be older than this page.
        ([waiting(for: #""older","call""#), customCall("allow")], .needsApproval),
        ([idle("end_turn"), customCall("allow")], .finished),
    ])
    func customTools(newestFirst: [String], expected: CloudAgentPhase) async throws {
        let transport = Fixture { url in
            Fixture.list(url.path.hasSuffix("/events") ? newestFirst : [Fixture.session("sesn_a")])
        }
        let source = ClaudeCloudAgentSource(client: transport.client())
        let session = try #require(try await source.snapshot(full: false, refreshing: []).sessions.first)
        #expect(try await source.phase(of: session) == expected)
    }

    @Test func reportsARateLimit() async throws {
        let transport = Fixture { url in url.path.hasSuffix("/events") ? (429, "{}") : Fixture.list([Fixture.session("sesn_a")]) }
        let source = ClaudeCloudAgentSource(client: transport.client())
        let session = try #require(try await source.snapshot(full: false, refreshing: []).sessions.first)
        let error = await #expect(throws: ProviderError.self) { try await source.phase(of: session) }
        #expect(error?.isRateLimit == true)
    }
}
#endif
