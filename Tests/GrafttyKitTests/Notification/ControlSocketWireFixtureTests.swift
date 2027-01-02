import Testing
import Foundation
import GrafttyProtocol
@testable import GrafttyKit

/// Frozen control-socket JSON. The CLI binary updates with the app bundle
/// while an older app process keeps running, so every `type` tag and key
/// below is a contract with released builds. A failure here means a wire
/// change, not a stale fixture: keep the old spelling decodable instead of
/// editing the expected JSON.
@Suite("@spec ATTN-2.25: When control-socket peers run different releases, the protocol shall preserve every request and response type tag and field key, decode omitted optional fields with historical defaults, and treat unknown team-hook attention and sleep-activity strings as absent.")
struct ControlSocketWireFixtureTests {
    // Nested payloads mostly use synthesized Codable, so a Swift rename alone
    // changes their keys; they are frozen in full rather than spliced in.
    static let operationID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    static func host() throws -> RemoteMacConnectionSummary.ID {
        .init(deviceID: .init(value: "worker"), fingerprint: try .init(rawBytes: Data(repeating: 0, count: 32)))
    }
    static let skillStatus = RemoteSkillTransferStatus(descriptor: .init(operationID: operationID,
        repositoryID: "/repo", runtime: "codex", revision: "rev", byteCount: 12), receivedBytes: 12, phase: .staged)
    static func placement() throws -> HostPlacementRecord {
        .init(operationID: operationID, owner: try host(),
            intent: .init(repositoryID: "/repo", worktreeName: "wt", branchName: "wt",
                demand: .init(architecture: "arm64", cpus: 1, memoryBytes: 1024, diskBytes: 2048)),
            admittedAt: Date(timeIntervalSince1970: 0))
    }
    static let recap = AttentionRecap(
        title: "Fix auth", context: "Login", completed: "Tests pass", next: "Open PR", need: "Review",
        emoji: "e1", emojiAlternatives: ["e2"], purposeChanged: true, checkpoint: "Green", decisions: ["JWT"])
    static let remoteCreate = RemoteWorktreeRequest.create(RemoteWorktreeCreation(
        callerWorktree: "/r", project: "app", worktreeName: "wt", branchName: "br", existing: false,
        base: "main", command: "codex", agentRuntime: .codex, agentPrompt: "go", operationID: "op"))
    static let remoteOriginCreate: RemoteWorktreeRequest = {
        var creation = RemoteWorktreeCreation(
            callerWorktree: "/r", project: nil, worktreeName: "wt", branchName: "wt", existing: false,
            base: nil, command: nil, agentRuntime: nil, agentPrompt: nil, operationID: "op")
        creation.origin = GitRepositoryOrigin.parse("ssh://deploy@git.example.com:2222/srv/app.git")
        return .create(creation)
    }()
    static func setupResult() throws -> LinuxHostSetupResult {
        LinuxHostSetupResult(identity: .init(deviceID: "dev", displayName: "Linux", publicKey: "key", port: 8801),
                             openSSH: try .parse("hostname h\nuser u\nport 22\n"), destination: try .init("alias"),
                             projectPaths: ["/home/u/app"],
                             toolOutcomes: [.init(component: .codex, status: .succeeded, message: "ok")])
    }
    static let trust = LinuxHostTrustRequest(deviceID: "dev", displayName: "Mac", publicKey: "key")
    static let inboxMessage = TeamInboxMessage(
        id: "0001", batchID: "batch", createdAt: Date(timeIntervalSince1970: 0), team: "t", repoPath: "/r",
        from: .init(member: "a", worktree: "/r/a", runtime: "codex", agentID: "codex-1"),
        to: .init(member: "b", worktree: "/r/b", runtime: nil),
        priority: .normal, body: "hi", agentPrompt: "prompt", source: "github")
    static let member = TeamListMember(name: "main", branch: "main", worktreePath: "/r",
                                       isMainWorktree: true, isRunning: false)
    static let memberWithAgent = TeamListMember(
        name: "wt", branch: "wt", worktreePath: "/r/wt", isMainWorktree: false, isRunning: true,
        agents: [TeamListAgent(id: "codex-1", address: "/r/wt#codex-1", runtime: .codex, displayName: "Codex",
                               isReachable: true, paneSessionName: "s")],
        projectPath: "/r", projectName: "app")
    static let createStatus = WorktreeCreateStatus(operationID: "op", state: .failed, worktreePath: "/r/wt",
                                                   messageAddress: "/r/wt", error: "boom")
    static let removeStatus = WorktreeRemoveStatus(operationID: "op", state: .failed, worktreePath: "/r/wt",
                                                   error: "dirty", forceAllowed: true, shortStatus: "M a")
    static let removeDryRun = WorktreeRemoveDryRunResult(
        worktreePath: "/r/wt", wouldRemove: false, blockers: ["contains modified or untracked files"],
        isDirty: true, shortStatus: "M a", isPinned: false, isMerged: true, activeAgentCount: 1, forceAllowed: true)
    static let hookWithRecap = TeamHookRequest(
        callerWorktree: "/r", callerAgentID: "claude-1", runtime: .claude, event: .stop,
        sessionID: "sess", paneSessionName: "s", attentionReason: .planReview, stopHookActive: true,
        providerSleepActivity: .busy, turnID: "turn-1",
        fallbackReport: AttentionFileRecapEvent(
            worktree: "/r", agentID: "claude-1", recap: recap, reportedAt: Date(timeIntervalSinceReferenceDate: 0)))
    static let frozenHookWithRecap = #"{"attention_reason":"plan_review","caller_agent_id":"claude-1","caller_worktree":"/r","event":"stop","fallback_report":{"agentID":"claude-1","recap":{"checkpoint":"Green","completed":"Tests pass","context":"Login","decisions":["JWT"],"emoji":"e1","emojiAlternatives":["e2"],"need":"Review","next":"Open PR","purposeChanged":true,"title":"Fix auth"},"reportedAt":0,"worktree":"/r"},"pane_session_name":"s","provider_sleep_activity":"busy","runtime":"claude","session_id":"sess","stop_hook_active":true,"turn_id":"turn-1","type":"team_hook"}"#

    static func json<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func requests() throws -> [(NotificationMessage, String)] {
        [
            (.agent(.init(action: .list, callerWorktree: "/r")), #"{"request":{"action":"list","callerWorktree":"/r"},"type":"agent"}"#),
            (.gitRelay(parent: "mac", request: .open(id: operationID, service: .push, origin: "github.com/team/app")),
             #"{"host":"mac","request":{"open":{"id":"00000000-0000-0000-0000-000000000001","origin":"github.com/team/app","service":"git-receive-pack"}},"type":"git_relay"}"#),
            (.gitRelay(parent: "mac", request: .write(id: operationID, offset: 4, data: Data("hi".utf8), end: true)),
             #"{"host":"mac","request":{"write":{"data":"aGk=","end":true,"id":"00000000-0000-0000-0000-000000000001","offset":4}},"type":"git_relay"}"#),
            (.mcpBridge(.init(parent: try host(), request: .close(sessionID: operationID))),
             #"{"request":{"parent":{"deviceID":{"value":"worker"},"fingerprint":{"rawBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}},"request":{"close":{"sessionID":"00000000-0000-0000-0000-000000000001"}}},"type":"mcp_bridge"}"#),
            (.compute(.status(operationID)),
             #"{"request":{"status":{"_0":"00000000-0000-0000-0000-000000000001"}},"type":"compute"}"#),
            (.listRemoteHosts,
             #"{"type":"list_remote_hosts"}"#),
            (.hostFile(host: try host(), request: .openSource(path: "/tmp/report")),
             #"{"host":{"deviceID":{"value":"worker"},"fingerprint":{"rawBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}},"request":{"openSource":{"path":"/tmp/report"}},"type":"host_file"}"#),
            (.remoteSkills(host: try host(), request: .finish(operationID: operationID)),
             #"{"host":{"deviceID":{"value":"worker"},"fingerprint":{"rawBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}},"request":{"finish":{"operationID":"00000000-0000-0000-0000-000000000001"}},"type":"remote_skills"}"#),
            (.remotePlacement(host: try host(), request: .status(operationID: operationID)),
             #"{"host":{"deviceID":{"value":"worker"},"fingerprint":{"rawBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}},"request":{"status":{"operationID":"00000000-0000-0000-0000-000000000001"}},"type":"remote_placement"}"#),
            (.mcpConnection(.list), #"{"request":{"list":{}},"type":"mcp_connection"}"#),
            (.addProject(path: "/repo"), #"{"path":"/repo","type":"add_project"}"#),
            (.projectAddCapability, #"{"type":"project_add_capability"}"#),
            (.linuxSetupIdentity, #"{"type":"linux_setup_identity"}"#),
            (.completeLinuxSetup(try setupResult()),
             #"{"result":{"destination":"alias","identity":{"deviceID":"dev","displayName":"Linux","port":8801,"publicKey":"key"},"openSSH":{"hostname":"h","port":22,"user":"u"},"projectPaths":["/home/u/app"],"toolOutcomes":[{"component":"codex","message":"ok","status":"succeeded"}]},"type":"complete_linux_setup"}"#),
            (.addInvitedRunner(identity: LinuxHostIdentity(deviceID: "dev", displayName: "Linux", publicKey: "key", port: 8801),
                               endpoint: TailcatEndpoint(address: "a", port: 8801)),
             #"{"endpoint":{"address":"a","port":8801},"identity":{"deviceID":"dev","displayName":"Linux","port":8801,"publicKey":"key"},"type":"add_invited_runner"}"#),
            (.previewFiles(path: "/r", targets: ["a.md"], paneSessionName: "s"),
             #"{"pane_session_name":"s","path":"/r","targets":["a.md"],"type":"preview_files"}"#),
            (.previewImage(path: "/r", target: "a.png", paneSessionName: "s"),
             #"{"pane_session_name":"s","path":"/r","target":"a.png","type":"preview_image"}"#),
            (.offerResource(path: "/r", target: "a.pdf", paneSessionName: "s"),
             #"{"pane_session_name":"s","path":"/r","target":"a.pdf","type":"open_resource"}"#),
            (.notify(path: "/r", text: "hi", clearAfter: 5, paneSessionName: "s"),
             #"{"clearAfter":5,"pane_session_name":"s","path":"/r","text":"hi","type":"notify"}"#),
            (.clear(path: "/r", paneSessionName: "s"), #"{"pane_session_name":"s","path":"/r","type":"clear"}"#),
            (.listPanes(path: "/r"), #"{"path":"/r","type":"list_panes"}"#),
            (.renameRemoteMac(target: "Studio", name: "Build Mac"),
             #"{"name":"Build Mac","target":"Studio","type":"rename_remote_mac"}"#),
            (.renameWorktree(target: "/r/wt", name: "Auth review", remote: nil),
             #"{"name":"Auth review","target":"/r/wt","type":"rename_worktree"}"#),
            (.renameWorktree(target: "auth", name: "Auth review", remote: "Studio"),
             #"{"name":"Auth review","remote":"Studio","target":"auth","type":"rename_worktree"}"#),
            (.reconnectRemoteMac(target: "Studio"), #"{"target":"Studio","type":"reconnect_remote_mac"}"#),
            (.reconnectRemoteClient(target: "iPad"), #"{"target":"iPad","type":"reconnect_remote_client"}"#),
            (.remoteWorktree(target: "Studio", request: remoteCreate),
             #"{"request":{"create":{"_0":{"agentPrompt":"go","agentRuntime":"codex","base":"main","branchName":"br","callerWorktree":"/r","command":"codex","existing":false,"operationID":"op","project":"app","worktreeName":"wt"}}},"target":"Studio","type":"remote_worktree"}"#),
            (.remoteWorktree(target: "Studio", request: .status(operationID: "op")),
             #"{"request":{"status":{"operationID":"op"}},"target":"Studio","type":"remote_worktree"}"#),
            (.remoteWorktree(target: "Studio", request: remoteOriginCreate),
             #"{"request":{"create":{"_0":{"branchName":"wt","callerWorktree":"/r","existing":false,"operationID":"op","origin":{"host":"git.example.com","path":"/srv/app.git","port":2222,"sshUser":"deploy","transport":"ssh"},"worktreeName":"wt"}}},"target":"Studio","type":"remote_worktree"}"#),
            (.remoteWorktree(target: "Studio", request: .createDefaultAgent(.init(
                callerWorktree: "/r", project: "app", worktreeName: "wt", branchName: "br", existing: false,
                base: nil, command: nil, agentRuntime: nil, agentPrompt: "task", operationID: "op"))),
             #"{"request":{"createDefaultAgent":{"_0":{"agentPrompt":"task","branchName":"br","callerWorktree":"/r","existing":false,"operationID":"op","project":"app","worktreeName":"wt"}}},"target":"Studio","type":"remote_worktree"}"#),
            (.addPane(path: "/r", direction: .down, command: "ls", agentRuntime: .codex, agentPrompt: "go"),
             #"{"agent_prompt":"go","agent_runtime":"codex","command":"ls","direction":"down","path":"/r","type":"add_pane"}"#),
            (.paneAgentCapability, #"{"type":"pane_agent_capability"}"#),
            (.closePane(path: "/r", index: 2), #"{"index":2,"path":"/r","type":"close_pane"}"#),
            (.showPane(path: "/r", index: 2, lines: 50), #"{"index":2,"lines":50,"path":"/r","type":"show_pane"}"#),
            (.sendPane(path: "/r", index: 2, text: "ls", pressEnter: true),
             #"{"index":2,"path":"/r","press_enter":true,"text":"ls","type":"send_pane"}"#),
            (.teamSend(callerWorktree: "/r", callerAgentID: "codex-1", recipient: "b", text: "hi", priority: .urgent),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","priority":"urgent","recipient":"b","text":"hi","type":"team_send"}"#),
            (.teamReply(callerWorktree: "/r", callerAgentID: "codex-1", messageID: "0001", text: "ok",
                        priority: .normal, fallback: true),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","fallback":true,"message_id":"0001","priority":"normal","text":"ok","type":"team_reply"}"#),
            (.teamBroadcast(callerWorktree: "/r", callerAgentID: "codex-1", text: "hi", priority: .normal),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","priority":"normal","text":"hi","type":"team_broadcast"}"#),
            (.teamHook(callerWorktree: "/r", callerAgentID: "claude-1", runtime: .claude, event: .permissionRequest,
                       sessionID: "sess", paneSessionName: "s", attentionReason: .planReview, stopHookActive: true,
                       providerSleepActivity: .busy),
             #"{"attention_reason":"plan_review","caller_agent_id":"claude-1","caller_worktree":"/r","event":"permission-request","pane_session_name":"s","provider_sleep_activity":"busy","runtime":"claude","session_id":"sess","stop_hook_active":true,"type":"team_hook"}"#),
            (.teamHook(hookWithRecap), frozenHookWithRecap),
            (.providerActivity(callerWorktree: "/r", runtime: .codex, sessionID: "sess", paneSessionName: "s", activity: .idle),
             #"{"caller_worktree":"/r","pane_session_name":"s","provider_sleep_activity":"idle","runtime":"codex","session_id":"sess","type":"provider_activity"}"#),
            (.attentionReport(callerWorktree: "/r", callerAgentID: "codex-1", recap: recap),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","recap":{"checkpoint":"Green","completed":"Tests pass","context":"Login","decisions":["JWT"],"emoji":"e1","emojiAlternatives":["e2"],"need":"Review","next":"Open PR","purposeChanged":true,"title":"Fix auth"},"type":"attention_report"}"#),
            (.teamInbox(TeamInboxPageRequest(
                callerWorktree: "/r", callerAgentID: "codex-1", consuming: true, worktree: "w", repo: "/r", member: "m",
                unread: true, all: false, beforeID: "b", afterID: "a", snapshotThroughID: "s", forwardPagination: true,
                limit: 20)),
             #"{"after_id":"a","all":false,"before_id":"b","caller_agent_id":"codex-1","caller_worktree":"/r","consuming":true,"forward_pagination":true,"limit":20,"member":"m","repo":"/r","snapshot_through_id":"s","type":"team_inbox","unread":true,"worktree":"w"}"#),
            (.teamInboxAdvance(callerWorktree: "/r", callerAgentID: "codex-1", throughID: "0009"),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","through_id":"0009","type":"team_inbox_advance"}"#),
            (.teamMembers(callerWorktree: "/r", worktree: "w", repo: "/r"),
             #"{"caller_worktree":"/r","repo":"/r","type":"team_members","worktree":"w"}"#),
            (.teamList(callerWorktree: "/r"), #"{"caller_worktree":"/r","type":"team_list"}"#),
            (.createWorktree(callerWorktree: "/r", worktreeName: "wt", branchName: "br", existing: false, base: "main",
                             command: "codex", agentRuntime: .codex, agentPrompt: "go", operationID: "op"),
             #"{"agent_prompt":"go","agent_runtime":"codex","base":"main","branch_name":"br","caller_worktree":"/r","command":"codex","existing":false,"operation_id":"op","type":"create_worktree","worktree_name":"wt"}"#),
            (.capabilities, #"{"type":"capabilities"}"#),
            (.agentPromptStagingCapability, #"{"type":"agent_prompt_staging_capability"}"#),
            (.worktreeBaseCapability, #"{"type":"worktree_base_capability"}"#),
            (.worktreeCreateIdempotencyCapability, #"{"type":"worktree_create_idempotency_capability"}"#),
            (.remoteWorktreeCapability, #"{"type":"remote_worktree_capability"}"#),
            (.worktreeCreateStatus(operationID: "op"), #"{"operation_id":"op","type":"worktree_create_status"}"#),
            (.removeWorktree(worktreePath: "/r/wt", force: true, pinned: false),
             #"{"force":true,"pinned":false,"type":"remove_worktree","worktree_path":"/r/wt"}"#),
            (.removeWorktreeGuarded(worktreePath: "/r/wt", force: false, pinned: true, dryRun: true, ifMerged: true),
             #"{"dry_run":true,"force":false,"if_merged":true,"pinned":true,"type":"remove_worktree_guarded","worktree_path":"/r/wt"}"#),
            (.worktreeRemoveCapability, #"{"type":"worktree_remove_capability"}"#),
            (.worktreePinnedRemovalCapability, #"{"type":"worktree_pinned_removal_capability"}"#),
            (.worktreePinCapability, #"{"type":"worktree_pin_capability"}"#),
            (.worktreeQueue(path: "/r/wt", action: nil, agentID: nil),
             #"{"type":"worktree_queue","worktree_path":"/r/wt"}"#),
            (.worktreeQueue(path: "/r/wt", action: .block(reason: "Review", interval: 60, checked: nil), agentID: "codex-1"),
             #"{"queueAction":{"block":{"interval":60,"reason":"Review"}},"queueAgent":"codex-1","type":"worktree_queue","worktree_path":"/r/wt"}"#),
            (.setWorktreePinned(worktreePath: "/r/wt", isPinned: true),
             #"{"is_pinned":true,"type":"set_worktree_pinned","worktree_path":"/r/wt"}"#),
            (.worktreeRemoveStatus(operationID: "op"), #"{"operation_id":"op","type":"worktree_remove_status"}"#),
            (.chatPermissionRegister(ChatPermissionRequest(
                requestID: "r", secret: "s", sessionID: "c", paneSessionName: "p", toolName: "Bash",
                toolInput: ["command": "ls"], hookPID: 7)),
             #"{"request":{"hookPID":7,"paneSessionName":"p","requestID":"r","secret":"s","sessionID":"c","toolInput":{"command":"ls"},"toolName":"Bash"},"type":"chat_permission_register"}"#),
            (.chatPermissionPoll(requestID: "r", secret: "s"), #"{"request_id":"r","secret":"s","type":"chat_permission_poll"}"#),
            (.chatPermissionWithdraw(requestID: "r", secret: "s"),
             #"{"request_id":"r","secret":"s","type":"chat_permission_withdraw"}"#),
            (.listWorktrees(project: "app", remote: "Studio", localOnly: false, includeGit: true),
             #"{"include_git":true,"project":"app","remote":"Studio","type":"list_worktrees"}"#),
            (.listWorktrees(project: nil, remote: nil, localOnly: true, includeGit: false),
             #"{"local_only":true,"type":"list_worktrees"}"#),
            (.showWorktreeContext(target: "fix-auth", remote: "Studio"),
             #"{"remote":"Studio","target":"fix-auth","type":"show_worktree_context"}"#),
            (.listAttention(worktree: "/r/wt", project: "app", remote: nil, localOnly: true),
             #"{"local_only":true,"project":"app","type":"list_attention","worktree":"/r/wt"}"#),
            (.answerAttention(target: "/r/wt", remote: "Studio", paneID: "p1", occurrence: "0123456789abcdef",
                              text: "Ship", option: "Ship", callerWorktree: "/r", callerAgentID: "codex-1"),
             #"{"caller_agent_id":"codex-1","caller_worktree":"/r","occurrence":"0123456789abcdef","option":"Ship","pane_id":"p1","remote":"Studio","target":"/r/wt","text":"Ship","type":"answer_attention"}"#),
            (.dismissAttention(target: "/r/wt", remote: "Studio", paneID: nil, occurrence: nil, allNotices: true),
             #"{"all_notices":true,"remote":"Studio","target":"/r/wt","type":"dismiss_attention"}"#),
            (.dismissAttention(target: "/r/wt", remote: nil, paneID: "p1", occurrence: "0123456789abcdef", allNotices: false),
             #"{"occurrence":"0123456789abcdef","pane_id":"p1","target":"/r/wt","type":"dismiss_attention"}"#),
        ]
    }

    static func responses() throws -> [(ResponseMessage, String)] {
        [
            (.agents([]), #"{"agents":[],"type":"agents"}"#),
            (.worktreeQueue(nil), #"{"type":"worktree_queue"}"#),
            (.worktreeQueue(.archived), #"{"state":{"archived":{}},"type":"worktree_queue"}"#),
            (.mcpConnections([]), #"{"mcpConnections":[],"type":"mcp_connections"}"#),
            (.compute(.running), #"{"compute":{"running":{}},"type":"compute"}"#),
            (.remoteHosts([]),
             #"{"hosts":[],"type":"remote_hosts"}"#),
            (.hostFile(.bytes(Data([1, 2, 3]))), #"{"hostFile":{"bytes":{"_0":"AQID"}},"type":"host_file"}"#),
            (.agentSkills(skillStatus),
             #"{"agentSkills":{"descriptor":{"byteCount":12,"operationID":"00000000-0000-0000-0000-000000000001","repositoryID":"/repo","revision":"rev","runtime":"codex"},"phase":"staged","receivedBytes":12},"type":"agent_skills"}"#),
            (.placement(try placement()),
             #"{"placement":{"admittedAt":-978307200,"intent":{"branchName":"wt","demand":{"architecture":"arm64","cpus":1,"diskBytes":2048,"memoryBytes":1024},"repositoryID":"/repo","worktreeName":"wt"},"operationID":"00000000-0000-0000-0000-000000000001","owner":{"deviceID":{"value":"worker"},"fingerprint":{"rawBytes":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}},"state":"preparing"},"type":"placement"}"#),
            (.linuxSetupIdentity(trust),
             #"{"identity":{"deviceID":"dev","displayName":"Mac","publicKey":"key"},"type":"linux_setup_identity"}"#),
            (.ok, #"{"type":"ok"}"#),
            (.error("boom"), #"{"message":"boom","type":"error"}"#),
            (.serverBusy,
             #"{"code":"graftty.control-socket.busy.v1","message":"Control socket is busy; retry the command.","type":"error"}"#),
            (.paneList([PaneInfo(id: 1, title: "zsh", focused: true)]),
             #"{"panes":[{"focused":true,"id":1,"title":"zsh"}],"type":"pane_list"}"#),
            (.paneShow("out"), #"{"text":"out","type":"pane_show"}"#),
            (.teamList(teamName: "t", members: [member]),
             #"{"members":[{"agents":[],"branch":"main","is_main_worktree":true,"is_running":false,"name":"main","worktree_path":"/r"}],"team_name":"t","type":"team_list"}"#),
            (.teamList(teamName: "t", members: [memberWithAgent]),
             #"{"members":[{"agents":[{"address":"/r/wt#codex-1","display_name":"Codex","id":"codex-1","is_reachable":true,"pane_session_name":"s","runtime":"codex"}],"branch":"wt","is_main_worktree":false,"is_running":true,"name":"wt","project_name":"app","project_path":"/r","worktree_path":"/r/wt"}],"team_name":"t","type":"team_list"}"#),
            (.gitRelay(.data(Data("hi".utf8), end: false)), #"{"gitRelay":{"data":{"_0":"aGk=","end":false}},"type":"git_relay"}"#),
            (.mcpProxy(.accepted), #"{"mcpProxy":{"accepted":{}},"type":"mcp_proxy"}"#),
            (.teamHookOutput("{}"), #"{"output":"{}","type":"team_hook_output"}"#),
            (.teamInbox(messages: [inboxMessage], nextBeforeID: "b", nextAfterID: "a", snapshotThroughID: "s"),
             #"{"messages":[{"agent_prompt":"prompt","batch_id":"batch","body":"hi","created_at":-978307200,"from":{"agentID":"codex-1","member":"a","runtime":"codex","worktree":"/r/a"},"id":"0001","kind":"team_message","priority":"normal","repo_path":"/r","source":"github","team":"t","to":{"member":"b","worktree":"/r/b"}}],"next_after_id":"a","next_before_id":"b","snapshot_through_id":"s","type":"team_inbox"}"#),
            (.worktreeCreate(createStatus),
             #"{"operation":{"error":"boom","message_address":"/r/wt","operation_id":"op","state":"failed","worktree_path":"/r/wt"},"type":"worktree_create"}"#),
            (.capabilities(["worktree_base", "pane_agent"]),
             #"{"capabilities":["worktree_base","pane_agent"],"type":"capabilities"}"#),
            (.worktreeCreateRetry(operationID: "op"), #"{"operation_id":"op","type":"worktree_create_retry"}"#),
            (.worktreeSetupPending(operationID: "op"), #"{"operation_id":"op","state":"pending","type":"worktree_create_retry"}"#),
            (.worktreeStatusUnavailable(operationID: "op", message: "Check again"),
             #"{"code":"worktree_status_unavailable","message":"Check again","operation_id":"op","type":"error"}"#),
            (.worktreeRemove(removeStatus),
             #"{"operation":{"error":"dirty","force_allowed":true,"operation_id":"op","short_status":"M a","state":"failed","worktree_path":"/r/wt"},"type":"worktree_remove"}"#),
            (.worktreeRemoveDryRun(removeDryRun),
             #"{"result":{"active_agent_count":1,"blockers":["contains modified or untracked files"],"force_allowed":true,"is_dirty":true,"is_merged":true,"is_pinned":false,"short_status":"M a","worktree_path":"/r/wt","would_remove":false},"type":"worktree_remove_dry_run"}"#),
            (.chatPermission(.pending), #"{"state":{"pending":{}},"type":"chat_permission"}"#),
            (.chatPermission(.deny(message: "no")), #"{"state":{"deny":{"message":"no"}},"type":"chat_permission"}"#),
            (.worktreeList(WorktreeListResult(
                hosts: [WorktreeListHostStatus(id: "local", label: "Mac", isLocal: true, status: .connected)],
                worktrees: []
            )),
             #"{"type":"worktree_list","worktree_list":{"hosts":[{"id":"local","isLocal":true,"label":"Mac","status":"connected"}],"worktrees":[]}}"#),
            (.worktreeContext(WorktreeContextShowResult(
                worktreePath: "/r", worktreeName: "main", projectName: "app",
                hostID: "local", hostLabel: "Mac", isLocal: true, branch: "main",
                brief: nil, revisions: [], attention: WorktreeAttentionSummary()
            )),
             #"{"type":"worktree_context","worktree_context":{"attention":{"unreadNotices":[]},"branch":"main","hostID":"local","hostLabel":"Mac","isLocal":true,"projectName":"app","revisions":[],"worktreeName":"main","worktreePath":"/r"}}"#),
            (.attentionList([AttentionListItem(
                kind: .ask, worktreePath: "/r/wt", worktreeName: "wt", projectName: "app",
                hostID: "local", hostLabel: "Mac", isLocal: true,
                occurrenceID: "0123456789abcdef",
                occurrence: SidebarAttentionOccurrence(timestamp: Date(timeIntervalSinceReferenceDate: 0), text: "Codex stopped", source: .agentStop),
                paneID: "p1", agentName: "Codex", agentID: "codex-1", text: "Ship?",
                background: nil, options: nil, files: nil, createdAt: Date(timeIntervalSinceReferenceDate: 0)
            )]),
             #"{"attention_items":[{"agentID":"codex-1","agentName":"Codex","createdAt":0,"hostID":"local","hostLabel":"Mac","isLocal":true,"kind":"ask","occurrence":{"source":"agentStop","text":"Codex stopped","timestamp":0,"timestampExact":0},"occurrenceID":"0123456789abcdef","paneID":"p1","projectName":"app","text":"Ship?","worktreeName":"wt","worktreePath":"/r/wt"}],"type":"attention_list"}"#),
        ]
    }

    /// Exhaustive on purpose: a new case fails to compile here, which sends
    /// its author to add a fixture above. The switch cannot see the lists, so
    /// keep at least one encoding fixture per case.
    static func fixtureCoverage(_ request: NotificationMessage, _ response: ResponseMessage) {
        switch request {
        case .addProject, .projectAddCapability, .linuxSetupIdentity, .completeLinuxSetup, .addInvitedRunner, .previewFiles, .previewImage, .offerResource, .notify, .clear,
             .listPanes, .renameRemoteMac, .reconnectRemoteMac, .reconnectRemoteClient,
             .renameWorktree, .remoteWorktree, .addPane, .paneAgentCapability,
             .closePane, .showPane, .sendPane, .teamSend, .teamReply, .teamBroadcast, .teamHook,
             .providerActivity, .attentionReport, .teamInbox, .teamInboxAdvance, .teamMembers, .teamList,
             .createWorktree, .agentPromptStagingCapability, .worktreeBaseCapability,
             .worktreeCreateIdempotencyCapability, .remoteWorktreeCapability, .worktreeCreateStatus, .removeWorktree,
             .removeWorktreeGuarded,
             .worktreeRemoveCapability, .worktreePinnedRemovalCapability, .worktreePinCapability, .setWorktreePinned, .worktreeQueue,
             .worktreeRemoveStatus, .agent, .capabilities, .mcpConnection, .mcpBridge, .gitRelay, .hostFile, .remoteSkills, .remotePlacement, .compute, .listRemoteHosts,
             .chatPermissionRegister, .chatPermissionPoll, .chatPermissionWithdraw,
             .listWorktrees, .showWorktreeContext, .listAttention, .answerAttention, .dismissAttention: break
        }
        switch response {
        case .linuxSetupIdentity, .ok, .error, .serverBusy, .paneList, .paneShow, .teamList, .teamHookOutput, .worktreeQueue,
             .agents, .teamInbox, .worktreeCreate, .worktreeCreateRetry, .worktreeRemove, .worktreeRemoveDryRun, .capabilities, .mcpConnections, .mcpProxy, .gitRelay, .hostFile, .agentSkills, .compute, .placement, .remoteHosts, .chatPermission,
             .worktreeSetupPending, .worktreeStatusUnavailable, .worktreeList, .worktreeContext, .attentionList: break
        }
    }

    @Test func requestsEncodeToFrozenJSON() throws {
        for (message, frozen) in try Self.requests() {
            #expect(try Self.json(message) == frozen)
        }
    }

    @Test func frozenRequestJSONDecodes() throws {
        for (message, frozen) in try Self.requests() {
            #expect(try JSONDecoder().decode(NotificationMessage.self, from: Data(frozen.utf8)) == message)
        }
    }

    @Test(arguments: ["attention_reason", "provider_sleep_activity", "both"])
    func unknownHookEnumStringsPreserveRequest(field: String) throws {
        var fields = try #require(JSONSerialization.jsonObject(with: Data(Self.frozenHookWithRecap.utf8))
            as? [String: Any])
        var expected = Self.hookWithRecap
        if field == "attention_reason" || field == "both" {
            fields["attention_reason"] = "future_prompt"
            expected.attentionReason = nil
        }
        if field == "provider_sleep_activity" || field == "both" {
            fields["provider_sleep_activity"] = "waiting"
            expected.providerSleepActivity = nil
        }
        let data = try JSONSerialization.data(withJSONObject: fields)
        #expect(try JSONDecoder().decode(TeamHookRequest.self, from: data) == expected)
        let message = try JSONDecoder().decode(NotificationMessage.self, from: data)
        #expect(message == .teamHook(expected))
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: JSONEncoder().encode(message)) == message)
    }

    @Test func runningSubagentsRoundTripAndAreOmittedWhenAbsent() throws {
        var request = Self.hookWithRecap
        request.subagentsRunning = true
        let encoded = try JSONEncoder().encode(NotificationMessage.teamHook(request))
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(fields["subagents_running"] as? Bool == true)
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: encoded) == .teamHook(request))
        #expect(try JSONDecoder().decode(TeamHookRequest.self, from: Data(Self.frozenHookWithRecap.utf8))
            .subagentsRunning == false)

        request.subagentsRunning = false
        let cleared = try JSONEncoder().encode(NotificationMessage.teamHook(request))
        #expect((try JSONSerialization.jsonObject(with: cleared) as? [String: Any])?["subagents_running"] == nil)
        #expect(try JSONDecoder().decode(NotificationMessage.self, from: cleared) == .teamHook(request))
    }

    @Test func knownAndNullHookEnumsPreserveRequest() throws {
        let reasons: [AgentHookAttentionReason?] = [nil, .permission, .question, .planReview]
        let activities: [ProviderSleepActivity?] = [nil, .unknown, .busy, .idle]
        for reason in reasons {
            for activity in activities {
                var fields = try #require(JSONSerialization.jsonObject(with: Data(Self.frozenHookWithRecap.utf8))
                    as? [String: Any])
                fields["attention_reason"] = reason.map { $0.rawValue as Any } ?? NSNull()
                fields["provider_sleep_activity"] = activity.map { $0.rawValue as Any } ?? NSNull()
                var expected = Self.hookWithRecap
                expected.attentionReason = reason
                expected.providerSleepActivity = activity
                let data = try JSONSerialization.data(withJSONObject: fields)
                #expect(try JSONDecoder().decode(NotificationMessage.self, from: data) == .teamHook(expected))
            }
        }
    }

    @Test(arguments: ["attention_reason", "provider_sleep_activity", "caller_worktree", "runtime", "event",
                      "caller_agent_id", "session_id", "pane_session_name", "stop_hook_active", "turn_id",
                      "fallback_report"])
    func malformedHookFieldsStillThrow(field: String) throws {
        let malformedValues: [Any] = field == "stop_hook_active" ? [42, "true", [], [:]] : [42, true, [], [:]]
        for malformed in malformedValues {
            var fields = try #require(JSONSerialization.jsonObject(with: Data(Self.frozenHookWithRecap.utf8))
                as? [String: Any])
            fields[field] = malformed
            let data = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(NotificationMessage.self, from: data) }
        }
    }

    @Test(arguments: ["caller_worktree", "runtime", "event"])
    func requiredHookFieldsStillThrow(field: String) throws {
        let invalidValues: [Any?] = [nil, NSNull(), "future_value"]
        for invalid in invalidValues {
            // Any string is a valid caller path; only enum strings can be unknown.
            if field == "caller_worktree", invalid is String { continue }
            var fields = try #require(JSONSerialization.jsonObject(with: Data(Self.frozenHookWithRecap.utf8))
                as? [String: Any])
            fields[field] = invalid
            let data = try JSONSerialization.data(withJSONObject: fields)
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(NotificationMessage.self, from: data) }
        }
    }

    @Test func invitedHostKindSurvivesTheControlSocket() throws {
        let wire = #"{"endpoint":{"address":"a","port":8801},"host_kind":"mac","identity":{"deviceID":"dev","displayName":"Studio","port":8801,"publicKey":"key"},"type":"add_invited_runner"}"#
        let decoded = try JSONDecoder().decode(NotificationMessage.self, from: Data(wire.utf8))
        #expect(try Self.json(decoded) == wire)
    }

    @Test func responsesEncodeToFrozenJSON() throws {
        for (response, frozen) in try Self.responses() {
            #expect(try Self.json(response) == frozen)
        }
    }

    @Test func frozenResponseJSONDecodes() throws {
        for (response, frozen) in try Self.responses() {
            #expect(try JSONDecoder().decode(ResponseMessage.self, from: Data(frozen.utf8)) == response)
        }
    }

    /// Fields added after a request first shipped are absent from older
    /// peers' JSON and must keep their historical defaults.
    @Test func olderRequestsWithoutLaterFieldsDecode() throws {
        let cases: [(String, NotificationMessage)] = [
            (#"{"type":"preview_files","path":"/r","targets":["a.md"]}"#,
             .previewFiles(path: "/r", targets: ["a.md"])),
            (#"{"type":"preview_image","path":"/r","target":"a.png"}"#, .previewImage(path: "/r", target: "a.png")),
            (#"{"type":"open_resource","path":"/r","target":"a.pdf"}"#, .offerResource(path: "/r", target: "a.pdf")),
            (#"{"type":"notify","path":"/r","text":"hi"}"#, .notify(path: "/r", text: "hi")),
            (#"{"type":"clear","path":"/r"}"#, .clear(path: "/r")),
            (#"{"type":"team_message","caller_worktree":"/r","recipient":"b","text":"hi"}"#,
             .teamSend(callerWorktree: "/r", recipient: "b", text: "hi", priority: .normal)),
            (#"{"type":"team_broadcast","caller_worktree":"/r","text":"hi","priority":"normal"}"#,
             .teamBroadcast(callerWorktree: "/r", text: "hi", priority: .normal)),
            (#"{"type":"team_inbox_advance","caller_worktree":"/r","through_id":"0009"}"#,
             .teamInboxAdvance(callerWorktree: "/r", throughID: "0009")),
            (#"{"type":"team_send","caller_worktree":"/r","recipient":"b","text":"hi","priority":"normal"}"#,
             .teamSend(callerWorktree: "/r", recipient: "b", text: "hi", priority: .normal)),
            (#"{"type":"team_reply","caller_worktree":"/r","message_id":"1","text":"ok","priority":"normal"}"#,
             .teamReply(callerWorktree: "/r", messageID: "1", text: "ok", priority: .normal, fallback: false)),
            (#"{"type":"team_hook","caller_worktree":"/r","runtime":"codex","event":"stop"}"#,
             .teamHook(callerWorktree: "/r", callerAgentID: nil, runtime: .codex, event: .stop, sessionID: nil,
                       paneSessionName: nil, attentionReason: nil, stopHookActive: false, providerSleepActivity: nil)),
            (#"{"type":"provider_activity","caller_worktree":"/r","runtime":"codex"}"#,
             .providerActivity(callerWorktree: "/r", runtime: .codex, sessionID: nil, paneSessionName: nil,
                               activity: .unknown)),
            // A newer peer's unrecognized activity must also stay awake.
            (#"{"type":"provider_activity","caller_worktree":"/r","runtime":"codex","provider_sleep_activity":"napping"}"#,
             .providerActivity(callerWorktree: "/r", runtime: .codex, sessionID: nil, paneSessionName: nil,
                               activity: .unknown)),
            (#"{"type":"team_inbox","unread":true,"all":false}"#,
             .teamInbox(TeamInboxPageRequest(callerWorktree: nil, callerAgentID: nil, consuming: false, worktree: nil, repo: nil, member: nil, unread: true,
                                             all: false, beforeID: nil, afterID: nil, snapshotThroughID: nil,
                                             forwardPagination: nil, limit: nil))),
            (#"{"type":"attention_report","caller_worktree":"/r","caller_agent_id":"codex-1","recap":{"title":"t","completed":"c","next":"n"}}"#,
             .attentionReport(callerWorktree: "/r", callerAgentID: "codex-1",
                              recap: AttentionRecap(title: "t", context: nil, completed: "c", next: "n", need: nil,
                                                    emoji: nil, emojiAlternatives: nil, purposeChanged: nil,
                                                    checkpoint: nil, decisions: nil))),
            (#"{"type":"team_members"}"#, .teamMembers(callerWorktree: nil, worktree: nil, repo: nil)),
            (#"{"type":"add_pane","path":"/r","direction":"right"}"#,
             .addPane(path: "/r", direction: .right, command: nil)),
            (#"{"type":"create_worktree","caller_worktree":"/r","worktree_name":"wt","branch_name":"wt","existing":true}"#,
             .createWorktree(callerWorktree: "/r", worktreeName: "wt", branchName: "wt", existing: true, base: nil,
                             command: nil, agentRuntime: nil, agentPrompt: nil, operationID: nil)),
            (#"{"type":"remove_worktree","worktree_path":"/r/wt","force":false}"#,
             .removeWorktree(worktreePath: "/r/wt", force: false, pinned: false)),
            (#"{"type":"remove_worktree","worktree_path":"/r/wt","force":false,"pinned":true}"#,
             .removeWorktree(worktreePath: "/r/wt", force: false, pinned: true)),
            (#"{"type":"remove_worktree_guarded","worktree_path":"/r/wt","force":false,"dry_run":true}"#,
             .removeWorktreeGuarded(worktreePath: "/r/wt", force: false, pinned: false, dryRun: true, ifMerged: false)),
            (#"{"type":"list_worktrees"}"#,
             .listWorktrees(project: nil, remote: nil, localOnly: false, includeGit: false)),
            (#"{"type":"list_attention"}"#,
             .listAttention(worktree: nil, project: nil, remote: nil, localOnly: false)),
            (#"{"type":"dismiss_attention","target":"/r/wt","occurrence":"abc"}"#,
             .dismissAttention(target: "/r/wt", remote: nil, paneID: nil, occurrence: "abc", allNotices: false)),
        ]
        for (json, expected) in cases {
            #expect(try JSONDecoder().decode(NotificationMessage.self, from: Data(json.utf8)) == expected)
        }
    }

    @Test func olderResponsesDecode() throws {
        let legacyMember = #"{"name":"main","branch":"main","worktree_path":"/r","role":"lead","is_running":false}"#
        let legacyCoworker = #"{"name":"wt","branch":"wt","worktree_path":"/r/wt","role":"coworker","is_running":true}"#
        let minimalMessage = #"{"id":"0001","created_at":0,"team":"t","repo_path":"/r","from":{"member":"a","worktree":"/r/a"},"to":{"member":"b","worktree":"/r/b"},"priority":"normal","kind":"team_message","body":"hi"}"#
        let cases: [(String, ResponseMessage)] = [
            (#"{"type":"team_list","team_name":"t","members":[\#(legacyCoworker)]}"#,
             .teamList(teamName: "t", members: [TeamListMember(
                name: "wt", branch: "wt", worktreePath: "/r/wt", isMainWorktree: false, isRunning: true,
                agents: [], projectPath: nil, projectName: nil)])),
            (#"{"type":"team_inbox","messages":[\#(minimalMessage)]}"#,
             .teamInbox(messages: [TeamInboxMessage(
                id: "0001", batchID: nil, createdAt: Date(timeIntervalSinceReferenceDate: 0), team: "t", repoPath: "/r",
                from: .init(member: "a", worktree: "/r/a", runtime: nil), to: .init(member: "b", worktree: "/r/b", runtime: nil),
                priority: .normal, body: "hi", agentPrompt: nil, source: nil)],
                nextBeforeID: nil, nextAfterID: nil, snapshotThroughID: nil)),
            (#"{"type":"pane_list","panes":[{"id":2,"focused":false}]}"#,
             .paneList([PaneInfo(id: 2, title: nil, focused: false)])),
            (#"{"type":"worktree_create","operation":{"operation_id":"op","state":"ready","worktree_path":"/r/wt","message_address":"/r/wt"}}"#,
             .worktreeCreate(WorktreeCreateStatus(operationID: "op", state: .ready, worktreePath: "/r/wt",
                                                  messageAddress: "/r/wt", error: nil))),
            (#"{"type":"worktree_remove","operation":{"operation_id":"op","state":"removed","worktree_path":"/r/wt","force_allowed":false}}"#,
             .worktreeRemove(WorktreeRemoveStatus(operationID: "op", state: .removed, worktreePath: "/r/wt",
                                                  error: nil, forceAllowed: false, shortStatus: nil))),
            // Servers before the structured busy code put it in `message`.
            (#"{"type":"error","message":"graftty.control-socket.busy.v1"}"#, .serverBusy),
            (#"{"type":"team_list","team_name":"t","members":[\#(legacyMember)]}"#,
             .teamList(teamName: "t", members: [Self.member])),
            (#"{"type":"team_inbox","messages":[]}"#,
             .teamInbox(messages: [], nextBeforeID: nil, nextAfterID: nil, snapshotThroughID: nil)),
        ]
        for (json, expected) in cases {
            #expect(try JSONDecoder().decode(ResponseMessage.self, from: Data(json.utf8)) == expected)
        }
    }

    /// Enum values are wire spellings too: an older peer rejects a renamed
    /// raw value the same way it rejects a renamed key.
    @Test func enumWireValuesStayFrozen() {
        #expect(TeamHookRuntime.allCases.map(\.rawValue) == ["codex", "claude", "antigravity"])
        #expect(ControlCapability.allCases.map(\.rawValue) == [
            "agent_model", "managed_agents", "agent_prompt_staging", "pane_agent", "worktree_base", "worktree_create_idempotency", "remote_worktree",
            "worktree_remove", "worktree_pinned_removal", "worktree_pin", "project_add",
            "worktree_list", "attention_control", "worktree_remove_preflight",
        ])
        #expect(TeamHookEvent.allCases.map(\.rawValue) == [
            "session-start", "user-prompt-submit", "pre-tool-use", "post-tool-use", "post-tool-use-failure",
            "permission-request", "stop",
        ])
        #expect(LinuxHostComponent.allCases.map(\.rawValue) == ["graftty", "codex", "claude", "antigravity"])
        #expect([PaneSplit.right, .left, .up, .down].map(\.rawValue) == ["right", "left", "up", "down"])
        #expect([TeamInboxPriority.normal, .urgent].map(\.rawValue) == ["normal", "urgent"])
        #expect([AgentHookAttentionReason.permission, .question, .planReview].map(\.rawValue)
                == ["permission", "question", "plan_review"])
        #expect([ProviderSleepActivity.unknown, .busy, .idle].map(\.rawValue) == ["unknown", "busy", "idle"])
        #expect([WorktreeCreateState.pending, .ready, .failed].map(\.rawValue) == ["pending", "ready", "failed"])
        #expect([WorktreeRemoveState.pending, .removed, .failed].map(\.rawValue) == ["pending", "removed", "failed"])
        #expect([LinuxHostComponentOutcome.Status.succeeded, .failed, .unknown, .skipped].map(\.rawValue)
                == ["succeeded", "failed", "unknown", "skipped"])
    }
}
