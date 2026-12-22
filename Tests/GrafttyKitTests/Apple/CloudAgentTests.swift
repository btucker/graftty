#if os(macOS)
import Foundation
import Testing
import GrafttyProtocol
@testable import GrafttyKit

struct CloudAgentTests {
    private let exportArgs = ["configure", "export-credentials", "--format", "process", "--profile", "team",
                              "--no-cli-pager", "--no-cli-auto-prompt"]
    private let awsLoginArgs = ["login", "--profile", "team", "--no-cli-pager", "--no-cli-auto-prompt"]
    private let loginArgs = ["sso", "login", "--profile", "team", "--no-cli-pager", "--no-cli-auto-prompt"]

    @Test("@spec AGENT-6.322: When checking an AWS profile for a cloud connection, the Mac shall reuse credentials available through AWS CLI v2 and verify credentials again after SSO sign-in.")
    func awsProfileSignIn() async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        let credentials = #"{"AccessKeyId":"test","SecretAccessKey":"testing","SessionToken":"temporary","Expiration":"2099-01-01T00:00:00Z"}"#
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: credentials, stderr: "", exitCode: 0))
        try await config.checkAWSProfile(executor: cli)
        #expect(cli.invocations.map(\.args) == [exportArgs])
    }

    @Test("@spec AGENT-6.325: When Check AWS Profile exports a session token without an expiration, the Mac shall verify the selected profile with AWS STS and report an expired session without launching browser sign-in.",
          arguments: ["", "ExpiredToken", "Could not connect", "timeout"])
    func awsSessionCheck(failure: String) async throws {
        var config = CloudConnection()
        config.profile = "team"
        config.region = "us-east-2"
        let cli = FakeCLIExecutor()
        let credentials = #"{"Version":1,"AccessKeyId":"test","SecretAccessKey":"testing","SessionToken":"temporary"}"#
        let identity = ["sts", "get-caller-identity", "--profile", "team", "--region", "us-east-2",
                        "--output", "json", "--no-cli-pager", "--no-cli-auto-prompt"]
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: credentials, stderr: "", exitCode: 0))
        if failure == "timeout" {
            cli.stub(command: "aws", args: identity, error: .timedOut(command: "aws", seconds: 30))
        } else {
            cli.stub(command: "aws", args: identity,
                     output: .init(stdout: "", stderr: "private details (\(failure))", exitCode: failure.isEmpty ? 0 : 254))
        }
        do {
            try await config.checkAWSProfile(executor: cli)
            #expect(failure.isEmpty)
        } catch let error as ProviderError {
            #expect(!failure.isEmpty)
            #expect(error.description.contains("expired") == (failure == "ExpiredToken"))
            #expect(error.description.contains("timed out") == (failure == "timeout"))
            #expect(error.description.contains("STS"))
            #expect(!error.description.contains("private details"))
        }
        #expect(cli.invocations.map(\.args) == [exportArgs, identity])
    }

    private func getArgs(_ key: String) -> [String] {
        ["configure", "get", key, "--profile", "team", "--no-cli-pager", "--no-cli-auto-prompt"]
    }

    @Test(arguments: [1, 2] as [Int32])
    func awsProfileRequiresCredentialsAfterLogin(exitCode: Int32) async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: "", stderr: "private details", exitCode: exitCode))
        cli.stub(command: "aws", args: ["--version"], output: .init(stdout: "aws-cli/2.32.0", stderr: "", exitCode: 0))
        cli.stub(command: "aws", args: getArgs("sso_session"), output: .init(stdout: "session", stderr: "", exitCode: 0))
        cli.stub(command: "aws", args: loginArgs, output: .init(stdout: "", stderr: "", exitCode: 0))
        do {
            try await config.checkAWSProfile(executor: cli)
            Issue.record("SSO succeeded but credentials are still unavailable")
        } catch let error as ProviderError {
            #expect(error.description.contains("SSO"))
            #expect(error.description.contains("role"))
            #expect(!error.description.contains("private details"))
        }
        let calls = cli.invocations.filter { $0.args != ["--version"] }
        #expect(calls.map(\.args) == [exportArgs, getArgs("sso_session"), loginArgs, exportArgs])
        #expect(calls.map(\.timeout) == [.seconds(30), .seconds(10), .seconds(180), .seconds(30)])
    }

    private actor LoginCLI: CLIExecutor {
        let settings: [String]
        let retryError: CLIError?
        var calls: [[String]] = []
        private var signedIn = false

        init(settings: [String], retryError: CLIError? = nil) {
            self.settings = settings
            self.retryError = retryError
        }

        func capture(command: String, args: [String], at directory: String) -> CLIOutput {
            calls.append(args)
            guard args.starts(with: ["configure", "get"]), args.count > 2, settings.contains(args[2]) else {
                return .init(stdout: "", stderr: "", exitCode: 1)
            }
            return .init(stdout: "private session", stderr: "", exitCode: 0)
        }

        func run(command: String, args: [String], at directory: String) throws -> CLIOutput {
            calls.append(args)
            if args.starts(with: ["sso", "login"]) || args.first == "login" {
                signedIn = true
                return .init(stdout: "", stderr: "", exitCode: 0)
            }
            guard signedIn else { throw CLIError.nonZeroExit(command: command, exitCode: 253, stderr: "expired") }
            if let retryError { throw retryError }
            return .init(stdout: #"{"AccessKeyId":"test","SecretAccessKey":"testing"}"#, stderr: "", exitCode: 0)
        }
    }

    @Test("@spec AGENT-6.323: If credential export fails during Check AWS Profile and the Mac has not detected AWS CLI v1, then the Mac shall use the selected profile’s configured AWS login or SSO method and verify credentials again before reporting success.",
          arguments: [["login_session"], ["login_session", "region"], ["sso_session"], ["sso_start_url"],
                      ["sso_session", "login_session"]])
    func awsProfileLoginMethod(settings: [String]) async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = LoginCLI(settings: settings)
        try await config.checkAWSProfile(executor: cli)
        let setting = try #require(settings.first)
        let region = settings.contains("region") ? [] : ["--region", config.region]
        let login = setting == "login_session" ? awsLoginArgs + region : loginArgs
        let calls = await cli.calls
        #expect(calls.contains(getArgs(setting)))
        #expect(calls.filter { !$0.starts(with: ["configure", "get"]) } == [exportArgs, login, exportArgs])
    }

    @Test func awsLoginFailureNamesCommandWithoutLeakingSession() async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        let failure = CLIOutput(stdout: "", stderr: "private error", exitCode: 1)
        cli.stub(command: "aws", args: exportArgs, output: failure)
        cli.stub(command: "aws", args: getArgs("login_session"), output: .init(stdout: "private session", stderr: "", exitCode: 0))
        for key in ["sso_session", "sso_start_url"] {
            cli.stub(command: "aws", args: getArgs(key), output: .init(stdout: "", stderr: "", exitCode: 1))
        }
        cli.stub(command: "aws", args: getArgs("region"), output: .init(stdout: "us-east-1", stderr: "", exitCode: 0))
        cli.stub(command: "aws", args: awsLoginArgs, output: failure)
        do {
            try await config.checkAWSProfile(executor: cli)
            Issue.record("Expected AWS login failure")
        } catch let error as ProviderError {
            #expect(error.description.contains("aws login"))
            #expect(!error.description.contains("private"))
        }
    }

    @Test func awsProfilePreservesTimeoutAfterLogin() async throws {
        let cli = LoginCLI(settings: ["sso_session"], retryError: .timedOut(command: "aws", seconds: 30))
        do {
            try await CloudConnection().checkAWSProfile(executor: cli)
            Issue.record("Expected timeout after login")
        } catch let error as ProviderError {
            #expect(error.description.contains("timed out"))
        }
    }

    @Test("@spec AGENT-6.326: If credential export exits with code 2 and Check AWS Profile detects AWS CLI v1, then the Mac shall recommend AWS CLI v2 and restarting Graftty without attempting sign-in or displaying CLI output.",
          arguments: [false, true])
    func awsProfileRequiresCLIV2(versionOnStderr: Bool) async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: "", stderr: "Invalid choice: private", exitCode: 2))
        let version = "aws-cli/1.46.1 Python/3.14.7 private details\n"
        cli.stub(command: "aws", args: ["--version"], output: .init(
            stdout: versionOnStderr ? "" : version, stderr: versionOnStderr ? version : "", exitCode: 0))

        do {
            try await config.checkAWSProfile(executor: cli)
            Issue.record("Expected an AWS CLI version error")
        } catch let error as ProviderError {
            #expect(error.description.contains("AWS CLI v1"))
            #expect(error.description.contains("AWS CLI v2"))
            #expect(error.description.contains("restart Graftty"))
            #expect(!error.description.contains("private"))
        }
        #expect(cli.invocations.map(\.args) == [exportArgs, ["--version"]])
    }

    @Test("@spec AGENT-6.324: If credential export fails and the Mac detects neither AWS CLI v1 nor a configured browser sign-in method, then the Mac shall identify the failed step and give guidance for externally managed credentials without displaying CLI output.",
          arguments: [(Int32(253), false), (2, false), (2, true)])
    func awsProfileWithoutBrowserLoginDoesNotStartOne(exitCode: Int32, versionTimeout: Bool) async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: "", stderr: "private details", exitCode: exitCode))
        if versionTimeout {
            cli.stub(command: "aws", args: ["--version"], error: .timedOut(command: "aws", seconds: 5))
        } else {
            cli.stub(command: "aws", args: ["--version"], output: .init(stdout: "aws-cli/2.32.0", stderr: "", exitCode: 0))
        }
        for args in [getArgs("login_session"), getArgs("sso_session"), getArgs("sso_start_url")] {
            cli.stub(command: "aws", args: args, output: .init(stdout: "", stderr: "private details", exitCode: 1))
        }
        do {
            try await config.checkAWSProfile(executor: cli)
            Issue.record("Expected a credential export error")
        } catch let error as ProviderError {
            #expect(error.description.contains("export-credentials"))
            #expect(error.description.contains(String(exitCode)))
            #expect(error.description.contains("credentials file"))
            #expect(!error.description.contains("private details"))
        }
        let otherCommands = cli.invocations.map(\.args).filter { $0.first != "configure" }
        #expect(otherCommands == (exitCode == 2 ? [["--version"]] : []))
    }

    @Test func awsProfileRejectsInvalidInputBeforeRunningCLI() async {
        var config = CloudConnection()
        config.profile = "--debug"
        let cli = FakeCLIExecutor()
        await #expect(throws: ProviderError.self) { try await config.checkAWSProfile(executor: cli) }
        #expect(cli.invocations.isEmpty)
    }

    @Test func awsProfileRejectsMalformedOutputWithoutOpeningSSO() async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(stdout: "private details", stderr: "", exitCode: 0))
        do {
            try await config.checkAWSProfile(executor: cli)
            Issue.record("Expected an error for malformed credentials")
        } catch let error as ProviderError {
            #expect(error.description.contains("JSON"))
            #expect(!error.description.contains("private details"))
        }
        #expect(cli.invocations.map(\.args) == [exportArgs])
    }

    @Test func signsRegionalRequestsWithEncodedCursor() throws {
        var config = CloudConnection()
        config.workspace = "wrkspc_team"
        let request = try config.request("agents", key: "", query: ["page": "a+b="])
        let credentials = CloudAWSSigner.Credentials(AccessKeyId: "test", SecretAccessKey: "testing",
                                                     SessionToken: "temporary", Expiration: nil)
        let signed = try CloudAWSSigner.sign(request, credentials: credentials, region: config.region,
                                             date: Date(timeIntervalSince1970: 0))
        let header = try #require(signed.value(forHTTPHeaderField: "Authorization"))
        #expect(header.hasSuffix("Signature=0cd885b44b19723b8fd0b00d24e72b804ff228a40a16004f8560d77587755b2d"))
    }

    @Test("@spec AGENT-6.259: When cloud setup or launch needs Anthropic’s ant CLI, the application shall reuse a compatible installation or install and verify it through Homebrew.")
    func antInstallation() async throws {
        let cli = MockCLI()
        let installer = AnthropicCLI { cli }
        async let first: Void = installer.ensureInstalled()
        async let second: Void = installer.ensureInstalled()
        _ = try await (first, second)
        try await installer.ensureInstalled()
        #expect(await cli.installs == 1)
    }

    @Test("@spec AGENT-6.260: When testing a cloud connection, the application shall use the selected Claude API or regional Claude Platform on AWS workspace without persisting keys in settings.")
    func endpoints() throws {
        var config = CloudConnection()
        config.workspace = "wrkspc_team"
        config.auth = .awsKey
        let request = try config.request("agents", key: "example")
        #expect(request.url?.host == "aws-external-anthropic.us-west-2.api.aws")
        #expect(request.value(forHTTPHeaderField: "anthropic-workspace-id") == config.workspace)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer example")
        #expect(!String(decoding: try JSONEncoder().encode(config), as: UTF8.self).contains("example"))
        config.region = "us-west-2.example/path"
        #expect(throws: ProviderError.self) { try config.request("agents", key: "test") }
        config.auth = .direct
        let direct = try config.request("agents", key: "example")
        #expect(direct.url?.host == "api.anthropic.com")
        #expect(direct.value(forHTTPHeaderField: "anthropic-workspace-id") == nil)
        #expect(direct.value(forHTTPHeaderField: "x-api-key") == "example")
    }

    @Test("@spec AGENT-6.327: When listing Claude workspaces for an AWS profile, the Mac shall use the selected regional organization endpoint without a workspace ID and continue to require a workspace for managed agent requests.")
    func awsWorkspaceEndpoint() throws {
        var config = CloudConnection()
        config.region = "us-east-2"
        let path = "organizations/workspaces"
        let request = try config.request(path, key: "")
        #expect(request.url?.absoluteString == "https://aws-external-anthropic.us-east-2.api.aws/v1/organizations/workspaces")
        #expect(request.value(forHTTPHeaderField: "anthropic-workspace-id") == nil)
        #expect(request.value(forHTTPHeaderField: "anthropic-beta") == nil)
        #expect(throws: ProviderError.self) { try config.request("agents", key: "") }
        config.workspace = "wrkspc_team"
        #expect(try config.request(path, key: "").value(forHTTPHeaderField: "anthropic-workspace-id") == nil)
        #expect(try config.request("agents", key: "").value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_team")
        config.region = "us-east-2.example/path"
        #expect(throws: ProviderError.self) { try config.request(path, key: "") }
    }

    @Test("@spec AGENT-6.328: When Check AWS Profile succeeds, the Mac shall offer active Claude workspaces by name and full ID across all pages and use the selected ID for connection requests and saved settings.")
    @MainActor func awsWorkspaceDiscovery() async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(
            stdout: #"{"AccessKeyId":"test","SecretAccessKey":"testing"}"#, stderr: "", exitCode: 0))
        let client = CloudClient(config, unsavedKey: nil) { request in
            let url = try #require(request.url)
            #expect(url.path == "/v1/organizations/workspaces")
            #expect(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("AWS4-HMAC-SHA256 ") == true)
            #expect(request.value(forHTTPHeaderField: "anthropic-workspace-id") == nil)
            let next = url.query?.contains("after_id=") == true
            #expect(url.query == (next ? "after_id=wrkspc_a&include_default=true" : "include_default=true"))
            let json = next
                ? #"{"data":[{"id":"wrkspc_a"},{"id":"wrkspc_b","name":"Team"}],"has_more":false}"#
                : #"{"data":[{"id":"wrkspc_old","archived_at":"yesterday"},{"id":"invalid"},{"id":"wrkspc_a","name":"Default"}],"has_more":true,"last_id":"wrkspc_a"}"#
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        try await client.checkAWSProfile(executor: cli)
        let options = try await client.awsWorkspaces()
        #expect(options.map(\.id) == ["wrkspc_a", "wrkspc_b"])
        #expect(options.map(\.name) == ["Default", "Team"])
        #expect(cli.invocations.map(\.args) == [exportArgs])
        config.workspace = try #require(options.last?.id)
        #expect(try config.request("agents", key: "").value(forHTTPHeaderField: "anthropic-workspace-id") == "wrkspc_b")
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try CloudLibrary(defaults: defaults).save(config, key: "", replacing: nil)
        #expect(CloudLibrary(defaults: defaults).connections.first?.workspace == "wrkspc_b")
    }

    @Test(arguments: [403, 200])
    func awsWorkspaceListingFailure(status: Int) async throws {
        var config = CloudConnection()
        config.profile = "team"
        let cli = FakeCLIExecutor()
        cli.stub(command: "aws", args: exportArgs, output: .init(
            stdout: #"{"AccessKeyId":"test","SecretAccessKey":"testing"}"#, stderr: "", exitCode: 0))
        let client = CloudClient(config, unsavedKey: nil) { request in
            let url = try #require(request.url)
            let json = #"{"data":[],"has_more":true,"last_id":"private"}"#
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
        }
        try await client.checkAWSProfile(executor: cli)
        do {
            _ = try await client.awsWorkspaces()
            Issue.record("Expected workspace listing to fail")
        } catch let error as ProviderError {
            #expect(error.description.contains(status == 403 ? "ListWorkspaces" : "repeated"))
            #expect(!error.description.contains("private"))
        }
    }

    @Test func missingHomebrewAllowsRetry() async throws {
        let cli = MockCLI()
        await cli.failNextInstall()
        let installer = AnthropicCLI { cli }
        await #expect(throws: ProviderError.self) { try await installer.ensureInstalled() }
        try await installer.ensureInstalled()
        #expect(await cli.installs == 1)
    }

    @Test func paginatedEventsStopAtCursorAndReplayInOrder() async throws {
        var config = CloudConnection()
        config.auth = .direct
        let client = CloudClient(config, unsavedKey: "example") { request in
            let url = try #require(request.url)
            #expect(url.path == "/v1/sessions/sesn_one/events")
            #expect(url.query?.contains("order=desc") == true)
            let page = url.query?.contains("page=") == true
            if page { #expect(url.query?.contains("page=a%2Bb%3D") == true) }
            let json = page
                ? #"{"data":[{"id":"b"},{"id":"a"}],"next_page":"unreachable"}"#
                : #"{"data":[{"id":"d"},{"id":"c"}],"next_page":"a+b="}"#
            return (Data(json.utf8), try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let events = try await client.events("sesn_one", after: "a")
        #expect(events.compactMap { $0["id"] as? String } == ["b","c","d"])
    }

    @Test func approvalRequiresAnOpenRequestAndLiveConnection() async throws {
        let item = CloudSession(connectionID: UUID(), sessionID: "sesn_one", path: "/repo", name: "Demo")
        let chat = CloudChat(session: item, aws: false, read: { _ in
            [["id":"req", "type":"agent.tool_use", "name":"edit", "evaluated_permission":"ask"]]
        }, send: { event in
            #expect(event["type"] as? String == "user.tool_confirmation")
            #expect(event["tool_use_id"] as? String == "req")
            #expect(event["result"] as? String == "allow")
        })
        let connection = chat.connection
        guard case .attached(let snapshot, _) = await connection.open() else {
            Issue.record("Failed to attach to cloud Chat")
            return
        }
        #expect(snapshot.requests.map(\.id) == ["req"])
        let stale = AgentChatSubmission(binding: item.binding, submissionID: "stale", text: "Continue")
        #expect(await connection.submit(stale) == .rejected(.busy))
        #expect(await connection.answer(item.binding, "req", .accept))
        #expect(await !connection.answer(item.binding, "req", .accept))
        await chat.stop()
        let turn = AgentChatSubmission(binding: item.binding, submissionID: "turn", text: "Continue")
        #expect(await connection.submit(turn) == .rejected(.staleBinding))
    }

    @Test func coldOpenFoldsHistoryBeforePresentingApprovals() async {
        let item = CloudSession(connectionID: UUID(), sessionID: "sesn_two", path: "/repo", name: "Demo")
        let chat = CloudChat(session: item, aws: false, read: { _ in
            [["id":"req", "type":"agent.tool_use", "name":"edit", "evaluated_permission":"ask"],
             ["id":"reply", "type":"user.tool_confirmation", "tool_use_id":"req"],
             ["id":"end", "type":"session.status_terminated"]]
        }, send: { _ in Issue.record("Should not send") })
        guard case .attached(let snapshot, let stream) = await chat.connection.open() else {
            Issue.record("Expected a terminal snapshot")
            return
        }
        #expect(snapshot.endedReason != nil)
        #expect(snapshot.requests.isEmpty)
        var iterator = stream.makeAsyncIterator()
        #expect(await iterator.next() == nil)
        await chat.stop()
    }

    @Test func ambiguousLaunchWarnsBeforeRetry() async throws {
        var config = CloudConnection()
        config.auth = .direct
        config.agent = "agent_1"
        config.environment = "env_1"
        let client = CloudClient(config, unsavedKey: "example") { _ in throw URLError(.timedOut) }
        do {
            _ = try await client.launch(CloudLaunch(connectionID: config.id, task: "Test"))
            Issue.record("Launch should fail")
        } catch {
            #expect(error.localizedDescription.contains("Claude Console"))
        }
    }

    @Test @MainActor func staleSettingsCannotUndoRevocation() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = CloudLibrary(defaults: defaults)
        var original = CloudConnection()
        original.allowPaired = true
        try library.save(original, key: "", replacing: nil)
        var revoked = original
        revoked.allowPaired = false
        try library.save(revoked, key: "", replacing: original)
        var stale = original
        stale.name = "Renamed"
        #expect(throws: ProviderError.self) { try library.save(stale, key: "", replacing: original) }
        #expect(library.connections == [revoked])
    }

    @Test("@spec AGENT-6.261: When launching a cloud agent, the application shall send only explicitly selected local excerpts and attach each selected workspace memory store with its chosen access.")
    func launch() throws {
        let config = CloudConnection()
        var input = CloudLaunch(connectionID: config.id, task: "Inspect")
        input.stores = ["mem_a": .read, "mem_b": .write, "mem_c": .off]
        let request = try input.payload(for: config)
        let resources = try #require(request["resources"] as? [[String:Any]])
        #expect(resources.compactMap { $0["access"] as? String } == ["read_only","read_write"])
        #expect(!input.prompt.contains("local"))
        input.excerpts = ["local"]
        #expect(input.prompt.contains("local"))
        #expect(input.sharesWithWritableStore)
        let summary = input.memorySummary(stores: [.init(id: "mem_a", name: "Team"), .init(id: "mem_b", name: "Notes")])
        #expect(summary == ["Local excerpts included", "Team · Read only", "Notes · Read & write"])
    }

    @Test("@spec AGENT-6.262: When the selected cloud connection changes, the application shall reject stale memory selections and keep the GitHub checkout on the requested branch.")
    func scope() throws {
        let config = CloudConnection()
        var input = CloudLaunch(connectionID: config.id, task: "Check")
        input.repository = "git@github.com:demo/sample.git"
        input.branch = "work/topic"
        #expect(throws: ProviderError.self) { try input.payload(for: CloudConnection()) }
        let body = try input.payload(for: config)
        let git = try #require((body["resources"] as? [[String:Any]])?.first)
        #expect(git["url"] as? String == "https://github.com/demo/sample")
        #expect((git["checkout"] as? [String:String])?["name"] == input.branch)
        input.repository = "https://github.com.evil/demo/sample"
        #expect(throws: ProviderError.self) { try input.payload(for: config) }
    }

    @Test("@spec AGENT-6.263: When a cloud session reports events, the application shall present messages and outstanding approvals once and resolve them by event ID.")
    func history() {
        var log = CloudHistory()
        let message: [String:Any] = ["type":"agent.message","id":"e1","content":[["type":"text","text":"Hi"]]]
        #expect(log.apply(message).count == 1)
        #expect(log.apply(message).isEmpty)
        let ask: [String:Any] = ["id":"e2","type":"agent.tool_use","name":"bash","evaluated_permission":"ask"]
        _ = log.apply(ask)
        #expect(log.pending.contains("e2"))
        _ = log.apply(["id":"e3","type":"user.tool_confirmation","tool_use_id":"e2"])
        #expect(log.pending.isEmpty)
    }

    @Test func idleReconcilesOutstandingRequests() {
        var log = CloudHistory()
        for id in ["old", "current"] {
            _ = log.apply(["id":id, "type":"agent.tool_use", "name":"edit", "evaluated_permission":"ask"])
        }
        _ = log.apply(["id":"paused", "type":"session.status_idle",
                       "stop_reason":["type":"requires_action", "event_ids":["current"]]])
        #expect(log.pending == ["current"])
    }

    @Test("@spec AGENT-6.264: While a cloud session is shared, the application shall offer paired Chat only for its originating worktree and withdraw it when sharing is disabled.")
    func pairedAccess() {
        var config = CloudConnection()
        let item = CloudSession(connectionID: config.id, sessionID: "sesn_one", path: "/repo", name: "Test")
        config.allowPaired = true
        #expect(item.isShared(on: config, path: "/repo"))
        #expect(!item.isShared(on: config, path: "/other"))
        #expect(!item.isShared(on: CloudConnection(), path: "/repo"))
        config.allowPaired = false
        #expect(!item.isShared(on: config, path: "/repo"))
    }

    @Test("@spec AGENT-6.265: When an AWS session approaches six hours without a user event, the application shall request a reply without sending one automatically.")
    func deadline() {
        let now = Date()
        #expect(!CloudHistory.needsReply(lastInput: now, now: now.addingTimeInterval(20000)))
        #expect(CloudHistory.needsReply(lastInput: now, now: now.addingTimeInterval(20700)))
    }

    @Test("@spec AGENT-6.266: When the user selects Add Cloud Connection from Remote Hosts, Agents settings or New Agent, the application shall offer the same connection setup.")
    func setupRoute() {
        for path in [nil, "/repo"] as [String?] {
            let route = CloudRoute(connection: nil, path: path)
            #expect(route.step == .connect)
            #expect(route.path == path)
        }
    }

    @Test("@spec AGENT-6.267: When a cloud chat message is retried, the host shall reuse the previous submission result without sending the message twice.")
    func retry() async {
        let count = MockCLI()
        let item = CloudSession(connectionID: UUID(), sessionID: "sesn_one", path: "/repo", name: "Test")
        let chat = CloudChat(session: item, aws: false, read: { _ in [] }, send: { _ in await count.record() })
        let turn = AgentChatSubmission(binding: item.binding, submissionID: "a", text: "Test")
        #expect(await chat.submit(turn) == .accepted)
        #expect(await chat.submit(turn) == .accepted)
        #expect(await count.installs == 1)
    }

    private actor MockCLI: CLIExecutor {
        var installs = 0
        private var fail = false
        func failNextInstall() { fail = true }
        func record() { installs += 1 }
        func run(command: String, args: [String], at directory: String) async throws -> CLIOutput {
            try await capture(command: command, args: args, at: directory)
        }
        func capture(command: String, args: [String], at directory: String) async throws -> CLIOutput {
            if command == "brew", args == ["install","anthropics/tap/ant"] {
                if fail { fail = false; throw CLIError.notFound(command: command) }
                record()
            }
            return CLIOutput(stdout: installs == 0 ? "Apache Ant" : "ant beta:sessions connect <session-id>", stderr: "", exitCode: 0)
        }
    }
}
#endif
