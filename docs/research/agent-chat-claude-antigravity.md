# Agent Chat for Claude Code and Antigravity — deep dive

Status: research, 2026-12-07. Probed Claude Code 2.1.337 and Antigravity (`agy`) 1.5.25 on macOS.
All experiments ran against throwaway sessions launched in a scratch directory. No live user
session, socket, or token was touched.

## TL;DR

| Provider | Route | Restart needed? | Parity with Codex Chat |
|---|---|---|---|
| Codex (today) | Second client on the tab's `codex app-server` socket | No | — |
| **Antigravity** | Second client on `agy`'s local Connect-RPC language server | **No** | Full: history, live steps, real user turns, approvals, cancel (verified) |
| **Claude Code** | Hand the session off: stop the TUI, drive `claude -p --resume <id>` over stream-json, relaunch the TUI with `claude --resume <id>` on the way back | **Yes** | Full while in Chat (verified), but Chat and Terminal become mutually exclusive |

The stop/resume hunch is correct for Claude and wrong for Antigravity. Antigravity
already runs the Codex architecture: its TUI is a client of a local server that any
other client can join.

## What is provider-specific today

Only two types know about Codex:

- `AgentChatHost` (`Sources/GrafttyKit/AgentChat/AgentChatHost.swift`): `offers()` and
  `resolve()` require `.codex`, and it builds a `CodexChatSession` over a
  `CodexAppServerProxyTransport`.
- `AgentChatService.resolve`, which reads the `CodexAppServerSessionRecord`.

Everything above them is already provider-neutral: the `GrafttyProtocol/AgentChat.swift`
wire types (`AgentChatEvent`, `AgentChatItem.Kind`, `AgentChatPendingRequest`,
`AgentChatDecision`, `AgentChatTurnState`), the transcript reducer, the Mac
`GrafttyCommandUI/AgentChat` views, `MobileAgentChatView`, and the paired-viewer channel.
Adding a provider therefore means one new backend behind a small protocol. The UI and
the wire protocol stay as they are.

```swift
protocol AgentChatBackend: Actor {
    var snapshot: AgentChatSnapshot { get }
    func start() async throws                 // join + load history
    func subscribe() -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>)
    func submit(submissionID: String, text: String) async -> AgentChatSubmissionResult
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool
    func stop(reason: String) async
}
// CodexChatSession, AntigravityChatSession, ClaudeChatSession conform.
```

`CodexChatSession` already owns the subscriber fan-out, the `emit()` sequencing,
submission idempotency, and the `earlyItems` buffering. Those should move into a shared
base type (or a `ChatFeed` helper) that each backend feeds events into, so the three
backends do not copy it.

## Antigravity — attach live, no restart

Every `agy` process serves `exa.language_server_pb.LanguageServerService` over
Connect-RPC on loopback, authenticated by the `x-codeium-csrf-token` header. Graftty's
`agy` wrapper already chooses that token, and `AntigravityServerBinder` already finds
the port and stores `TeamAgentTransport.antigravity(port:conversationID:tokenPath:)`.
Team delivery uses `SendAgentMessage`; Chat needs a few more RPCs on the same server.

Request and response shapes come from the protobuf descriptors embedded in the binary,
not guesswork. The JSON field names are those descriptors' `json_name`s.

| Chat need | RPC | Verified |
|---|---|---|
| History | `GetCascadeTrajectorySteps {cascadeId, trajectoryVerbosity: PROD_UI}` → `steps[]` (`CORTEX_STEP_TYPE_USER_INPUT`, `…PLANNER_RESPONSE`, `…RUN_COMMAND`, …) | ✅ |
| Live rows and turn state | `StreamAgentStateUpdates {conversationId, subscriberId}`, server-streaming. Each frame is `update{status: CASCADE_RUN_STATUS_IDLE/RUNNING/…, mainTrajectoryUpdate.stepsUpdate{indices[], steps[]}}`, and a step moves `GENERATING → DONE` | ✅ |
| Submit a real user turn | `SendUserCascadeMessage {cascadeId, items:[{text}], clientMessageId}` creates a `USER_INPUT` step with source `CORTEX_STEP_SOURCE_USER_EXPLICIT`. The TUI renders it as its own `> prompt` | ✅ |
| Idempotent retry | `clientMessageId`, the same role as Codex's `clientUserMessageId` | field exists, not retried |
| Pending approval | The step is `CORTEX_STEP_STATUS_WAITING` with `requestedInteraction.permission{resource{action,target}, actionDescription}`. Other kinds: `runCommand`, `filePermission`, `askQuestion`, `elicitation`, `mcp`, … | ✅ |
| Answer an approval | `HandleCascadeUserInteraction {cascadeId, interaction{trajectoryId, stepIndex, permission{allow, scope: PERMISSION_SCOPE_ONCE/CONVERSATION/…}}}`. The command ran and the TUI's dialog closed by itself | ✅ |
| Interrupt | `CancelCascadeInvocation {cascadeId}` | descriptor only |
| Commands / skills | No obvious list RPC found yet | open |
| Conversation ended or changed | The stream closes; the binder already tracks conversation ID changes through hooks | inferred |

Mapping to Chat: `USER_INPUT` → `.user`; `PLANNER_RESPONSE.response` → `.agent` (a
`GENERATING` status is a streaming row); `RUN_COMMAND` → `.command`;
`CODE_ACTION` → `.fileChange`; `MCP_TOOL`, `SEARCH_WEB`, `GREP_SEARCH`, … → `.tool`;
`WAITING` + `requestedInteraction` → `.requestOpened`. `AgentChatDecision` maps onto
`allow` + `scope` (`acceptForSession` ↔ `PERMISSION_SCOPE_CONVERSATION`).

Implementation notes:

- Server streaming over Connect needs envelope framing: `Content-Type:
  application/connect+json`, then a 1-byte flag and a 4-byte big-endian length per
  message. The unary calls in `AntigravityAgentClient` don't need it. `URLSession.bytes`
  handles this. The probe client was 20 lines.
- Updates are deltas keyed by step index. Keep a `[index: Step]` map and re-emit
  `.item` for each changed index, which fits the reducer's upsert-by-ID. Use
  `"\(trajectoryId):\(index)"` as the item ID.
- The stream is chatty: an event per hook and a status heartbeat. Emit only on a step
  or status change.
- Risk: these are undocumented internals. `SendAgentMessage` was verified on 1.5.13, and
  all of the above on 1.5.25. Gate on a version probe and fall back to "Use Terminal".
  Add a contract test that replays recorded frames, as `CodexChatDecoder` is pinned to
  codex-cli 0.171.0.
- Note: the sandbox `agy` loaded the user-level Graftty hooks
  (`jsonhook__graftty-session_*` appeared in the stream). With the `GRAFTTY_*`
  environment stripped they should have done nothing, but this is worth knowing for
  future probes.

## Claude Code — why it needs a handoff

### Attaching to the live TUI does not reach parity (verified)

A running interactive session exposes:

- `~/.claude/sessions/<pid>.json` with `sessionId`, `status: busy|idle`,
  `messagingSocketPath` (`/tmp/cc-socks/<pid>.sock`), and `peerProtocol: 1`.
- The transcript `~/.claude/projects/<slug>/<sessionId>.jsonl`, appended live.

What breaks:

1. **No real user turns.** Even a frame with no `<cross-session-message>` wrapper,
   written to the messaging socket, is rewrapped by Claude as *"Another Claude session
   sent a message … not typed by your user … act on it within this session's own
   permission settings"* (`isMeta: true`). The model treats Chat input as a teammate's
   request. That is the wrong trust level and the wrong UI.
2. **No approvals.** Permission prompts exist only inside the TUI. The only outside path
   is a blocking `PermissionRequest` hook. That would take approvals away from the
   terminal while Chat is open and would race the TUI dialog. Not tested.
3. **No streaming.** The JSONL gets whole assistant blocks only, with no deltas.

So attaching gives read-only Chat plus a "message as teammate" box. It works as a
fallback, but it is not the Chat users now have for Codex.

### Headless resume (verified)

```
claude -p --resume <sessionId> \
  --input-format stream-json --output-format stream-json --verbose \
  --include-partial-messages --replay-user-messages \
  --permission-prompt-tool stdio
```

Results:

- **Same session ID**, appended to the same JSONL, and the prompt cache survived
  (63k cache-read tokens on the first turn).
- `{"type":"control_request","request":{"subtype":"initialize"}}` returns `commands[]`
  (name, description, argumentHint), which feeds `.commands` directly.
- A user turn is `{"type":"user","message":{"role":"user","content":"…"}}`, and it is a
  real user turn.
- Live `stream_event`s (`content_block_delta`) map to `.textDelta`. Whole `assistant` /
  `user(tool_result)` messages map to rows. `system/status` and `result` map to turn
  state.
- **Approvals:** `control_request{subtype:"can_use_tool", tool_name, input,
  permission_suggestions}` is answered with
  `control_response{behavior:"allow"|"deny", updatedInput}`. The command ran.
  `permission_suggestions` gives "allow for session".
- Interrupt: the control protocol's `interrupt` subtype (not exercised).
- Afterwards, `claude --resume <id>` in a TUI showed the Chat turns, including the tool
  call.

### The hazard: Claude does not stop two writers (verified)

Running `claude -p --resume <id>` while the TUI still had the session open **ran without
complaint**. The TUI's next turn then parented past the headless turn, so the
conversation **forked**: the headless turn became an orphaned branch the TUI never saw.
`--bg` mentions starting "a copy" when a session is already running, but plain
`--resume` has no guard. **Graftty must enforce exclusivity itself.**

### Handoff design

A per-agent ownership state, owned by the host so Mac and every paired viewer see one
answer:

```
enum ClaudeChatOwnership { case terminal, handingToChat, chat(pid), handingToTerminal }
```

- **Terminal → Chat** (a viewer presses Chat): allowed only while
  `sessions/<pid>.json` says `idle` and no permission prompt is pending. Otherwise show
  "Claude is busy; Chat opens when this turn finishes". Exit the TUI gracefully (send
  `/exit` through the pane, or SIGINT then SIGTERM with a deadline), confirm the PID is
  gone, then spawn the headless process with the captured launch flags. The pane shows a
  placeholder: "This agent is in Chat · Return to Terminal".
- **Chat → Terminal**: allowed while the headless process is idle. Close stdin, wait for
  exit, then relaunch through the existing resume path
  (`ManagedAgent.resumingSessionID` → `WorktreeAgentLaunchCommand` emits
  `claude --resume <id>`).
- **Who may switch:** a mobile viewer opening Chat would kill the Mac user's live TUI.
  Either require the pane's controller (Graftty already has
  `AgentChatRejection.notController` and PTY ownership), or make the switch an explicit
  "Move to Chat" action rather than a side effect of opening the tab.

What a handoff costs (each one should be visible in the UI):

- An in-flight turn cannot be handed off, so switching is idle-only.
- In-process state is lost: background Bash shells, `Monitor` watchers, running
  subagents, `/loop` and cron jobs, MCP server processes (they restart), and in-memory
  "allow for session" grants unless they were persisted.
- Launch flags (`--model`, `--permission-mode`, `--add-dir`, plugins, the Graftty
  `--settings`) must be captured at launch and replayed on both sides.
- The PID changes. Presence, `ClaudeHookSessionBinder`, and `ClaudePeerSessionRegistry`
  bindings key on it, and the peer socket path changes with it. Team delivery while in
  Chat should go through the headless process's stdin as a user message, or queue until
  the handoff back.
- Hooks still fire in `-p` mode, so attention reports keep working. This needs a check
  with the real Graftty plugin; the probe used `--safe-mode`.

### No-regret piece

Claude history comes from the JSONL whichever way the live half works. A
`ClaudeTranscriptDecoder` (JSONL rows → `AgentChatItem`) is needed for:

- the snapshot when headless Chat opens,
- a **read-only Chat while the TUI owns the session**, refreshed by tailing the file,
  with turn state from `sessions/<pid>.json`. This is a useful first milestone with no
  restarts.

## Capability matrix

✅ verified in this probe · ◐ inferred or documented but not exercised · ✕ not available · ⚠ undocumented internal

| | Codex app-server | Antigravity RPC | Claude attach (peer socket + JSONL) | Claude headless (`-p` stream-json) |
|---|---|---|---|---|
| History | ✅ | ✅ ⚠ | ✅ JSONL ⚠ | ✅ (JSONL) |
| Live rows | ✅ | ✅ ⚠ | ◐ JSONL tail, per block | ✅ |
| Text deltas | ✅ | ◐ step text grows while `GENERATING` | ✕ | ✅ |
| Real user turn | ✅ | ✅ ⚠ | ✕ arrives as teammate message | ✅ |
| Busy / idle | ✅ | ✅ ⚠ | ✅ `sessions/<pid>.json` ⚠ | ✅ |
| Answer approvals | ✅ | ✅ ⚠ | ✕ (blocking hook only) | ✅ |
| Commands list | ✅ skills | open | ✕ | ✅ `initialize` |
| Terminal stays live | ✅ | ✅ | ✅ | ✕ exclusive |
| Concurrency guard | provider | provider | — | ✕ **Graftty must enforce** |

## Suggested sequencing

1. **Refactor:** extract an `AgentChatBackend` protocol and a shared feed core from
   `CodexChatSession`. Make `AgentChatHost.offers/resolve` provider-aware. No behavior
   change.
2. **Antigravity Chat:** an `AntigravityChatSession` over the existing binder transport
   (history + stream + submit + approvals), plus a replay contract test and a version
   gate. This is the biggest win for the least risk.
3. **Claude read-only Chat:** `ClaudeTranscriptDecoder`, a JSONL tail, and idle/busy
   from the session file. No restarts. The composer is disabled with "Move to Chat to
   send".
4. **Claude handoff:** ownership state, idle-gated switch, captured launch flags, a pane
   placeholder, presence rebinding, and controller-only switching. This is where the
   remaining product questions sit.

## Open questions

- In step 4, should opening Chat on a Claude tab hand off automatically when idle, or
  only after an explicit "Move to Chat"? An explicit action is safer because of the
  mobile-kills-Mac-TUI problem.
- Is an auto-return to the terminal wanted when the user focuses the pane, or should the
  pane stay a placeholder until they choose to return?
- Antigravity: is there a commands/skills list RPC (`GetAgentScripts`,
  `GetAvailableCascadePlugins`?) worth wiring, or should the commands menu stay empty?
