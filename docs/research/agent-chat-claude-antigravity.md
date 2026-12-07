# Agent Chat for Claude Code and Antigravity: deep dive

Status: research, 2026-12-07. Probed Claude Code 2.1.337 and Antigravity (`agy`) 1.5.25 on macOS.
Every experiment ran against a throwaway session launched in a scratch directory. No live user
session, socket, or token was touched, and a grep of Graftty's state directory found no trace
of the sandbox sessions.

## TL;DR

| Provider | Best route found | Restart? | Result |
|---|---|---|---|
| Codex (today) | Second client on the tab's `codex app-server` socket | No | (baseline) |
| **Antigravity** | Second client on `agy`'s local Connect-RPC language server | **No** | Parity: history, live steps, real user turns, and approvals all verified |
| **Claude Code**, option A | **Attach**: transcript JSONL + session status file + a waiting `PermissionRequest` hook + sends typed into the pane | **No** | Near parity: approvals verified, first answer wins. No text deltas, no command list. Sends share the TUI's input box |
| **Claude Code**, option B | **Handoff**: stop the TUI, drive `claude -p --resume <id>` over stream-json, resume the TUI afterwards | **Yes** | Full fidelity while in Chat (verified), but Chat and Terminal become mutually exclusive, and every switch costs state and cache |

The stop/resume idea is not needed for Antigravity. For Claude it is one of two workable
options. It is not the only one, because the attach route can answer approvals, which was the
open question. The Claude choice is a product decision, laid out below.

## What is provider-specific today

Only two places know about Codex:

- `AgentChatHost`: `offers()` and `resolve()` require `.codex`, and it builds a
  `CodexChatSession` over `CodexAppServerProxyTransport`.
- `AgentChatService.resolve`, which reads the `CodexAppServerSessionRecord`.

Everything above them is already provider-neutral:

- the wire types in `GrafttyProtocol/AgentChat.swift` (`AgentChatEvent`, `Item.Kind`,
  `PendingRequest`, `Decision`, `TurnState`) and the transcript reducer;
- the Mac views in `GrafttyCommandUI/AgentChat`;
- `MobileAgentChatView`;
- the paired-viewer channel.

So each new provider is one backend behind a small protocol:

```swift
protocol AgentChatBackend: Actor {
    func start() async throws                 // join + load history
    func subscribe() -> (AgentChatSnapshot, AsyncStream<AgentChatUpdate>)
    func submit(submissionID: String, text: String) async -> AgentChatSubmissionResult
    func answer(requestID: String, decision: AgentChatDecision) async -> Bool
    func stop(reason: String) async
}
```

`CodexChatSession` already contains the subscriber fan-out, `emit()` sequencing, submission
idempotency, and `earlyItems` buffering. Move these into a shared feed core that every backend
feeds events into, so no backend copies them.

## Antigravity: attach live, no restart

Every `agy` process serves `exa.language_server_pb.LanguageServerService` over Connect-RPC on
loopback, authenticated by `x-codeium-csrf-token`. Graftty's `agy` wrapper already chooses that
token. `AntigravityServerBinder` already finds the port and stores
`TeamAgentTransport.antigravity(port:conversationID:tokenPath:)`, and team delivery already uses
`SendAgentMessage`. Chat needs a few more RPCs on the same server.

The shapes below come from the protobuf descriptors embedded in the binary. JSON field names are
the descriptors' `json_name`s.

| Chat need | RPC | Status |
|---|---|---|
| History | `GetCascadeTrajectorySteps {cascadeId, trajectoryVerbosity: PROD_UI}` → `steps[]` (`CORTEX_STEP_TYPE_USER_INPUT`, `…PLANNER_RESPONSE`, `…RUN_COMMAND`, …) | ✅ |
| Live rows and turn state | `StreamAgentStateUpdates {conversationId, subscriberId}` (server-streaming) → `update{status: CASCADE_RUN_STATUS_IDLE/RUNNING/…, mainTrajectoryUpdate.stepsUpdate{indices[], steps[]}}`; steps move `GENERATING → DONE` | ✅ |
| Real user turn | `SendUserCascadeMessage {cascadeId, items:[{text}], clientMessageId}` → a `USER_INPUT` step with source `USER_EXPLICIT`; the TUI renders it as its own `> prompt` | ✅ |
| Idempotent retry | `clientMessageId` | field exists; retry not tested |
| Pending approval | The step goes `WAITING` with `requestedInteraction.permission{resource{action,target}, actionDescription}`. Other kinds: `runCommand`, `filePermission`, `askQuestion`, `elicitation`, `mcp` | ✅ |
| Answer an approval | `HandleCascadeUserInteraction {cascadeId, interaction{trajectoryId, stepIndex, permission{allow, scope: PERMISSION_SCOPE_ONCE/CONVERSATION/…}}}`. The command ran and the TUI's own dialog closed by itself | ✅ |
| Interrupt | `CancelCascadeInvocation {cascadeId}` | descriptor only; not called |
| Command list | No list RPC found | open |
| Ended or conversation changed | The stream closes; the binder already follows conversation changes through hooks | inferred |

How steps become Chat rows:

| Step | Chat row |
|---|---|
| `USER_INPUT` | `.user` |
| `PLANNER_RESPONSE.response` | `.agent`, still streaming while `GENERATING` |
| `RUN_COMMAND` | `.command` |
| `CODE_ACTION` | `.fileChange` |
| `MCP_TOOL`, `SEARCH_WEB`, … | `.tool` |
| `WAITING` + `requestedInteraction` | `.requestOpened` |

The item ID is `"\(trajectoryId):\(index)"`. The decision `acceptForSession` maps to
`PERMISSION_SCOPE_CONVERSATION`.

Implementation notes:

- **Framing.** Connect server-streaming needs envelope framing: `application/connect+json`, then
  a 1-byte flag and a 4-byte big-endian length before each message. `URLSession.bytes` can read
  it, and the probe client was about 20 lines.
- **Updates.** Updates are deltas keyed by step index. Keep a `[index: Step]` map and upsert.
  The stream also sends an event per hook and status heartbeats, so emit only when a step or the
  status changes.
- **Risk.** These are undocumented internals. `SendAgentMessage` was verified on 1.5.13 and the
  rest on 1.5.25. Gate Chat on a version probe, fall back to "Use Terminal", and pin a
  frame-replay contract test, as `CodexChatDecoder` is pinned to codex-cli 0.171.0.

## Claude Code

### Probe results

**Surfaces a running TUI exposes.** All were verified on the sandbox.

- `~/.claude/sessions/<pid>.json`: `sessionId`, `status`, `messagingSocketPath`, and
  `peerProtocol: 1`. `status` is `busy`, `idle`, or **`waiting` while a permission dialog is
  open**.
- `~/.claude/projects/<slug>/<sessionId>.jsonl`, appended live, one row per content block. The
  pending `tool_use` (id + input) is written before the dialog appears.

**Approvals on the attach route.** A `PermissionRequest` hook, supplied through `--settings` and
receiving `tool_name`, `tool_input`, and `permission_suggestions`, was tested three ways.

| Case | What happened |
|---|---|
| Hook waits 5 s and returns nothing | The TUI dialog was already visible and answerable while the hook ran. After the hook exited, the dialog stayed, and a keystroke in the PTY answered it |
| Hook waits, then returns `{"decision":{"behavior":"allow"}}` | The dialog closed and the tool ran |
| Terminal answers **No** while the hook is still waiting | The tool did not run, and the hook process was cancelled mid-sleep |

> **Correction (2026-12-07, during implementation):** answering **Yes** in the terminal does not cancel the waiting hook. Claude 2.1.337 closed the hook's stdin and kept it running, so Graftty's hook watches the session status instead (AGENT-6.235).

So **the first answer wins in both directions, and the terminal is never blocked.** That gives
Codex-style shared approvals: a Graftty plugin hook waits on the host for a Chat decision.

**Sends on the attach route.** There are two ways, each with a cost:

- **Typed into the pane** (Graftty owns the PTY). This lands as an ordinary user turn: verified,
  with a plain `user` row and no wrapper. But Chat then shares the TUI's input box. Half-typed
  text, an open dialog, vim mode, or someone typing at the Mac would collide with it. This is
  also the direction #971 moved away from by decoupling sends from PTY ownership. To be safe,
  send only while `status == idle` and no local keystrokes arrived in the last few seconds, as
  one bracketed paste followed by Enter.
- **Peer messaging socket.** Even an unwrapped frame is rewrapped by Claude as *"Another Claude
  session sent a message … not typed by your user"* (`isMeta: true`). The model treats Chat as a
  teammate, not the user, so the trust level is wrong.

**Headless `-p --resume` (the handoff route).** Run as:

```
claude -p --resume <id> --input-format stream-json --output-format stream-json --verbose \
  --include-partial-messages --replay-user-messages --permission-prompt-tool stdio
```

What it gives:

- The **same session ID and JSONL**.
- `initialize` returns `commands[]`.
- Real user turns.
- `content_block_delta` text deltas.
- `can_use_tool` approvals, answered with `control_response{behavior}`. The command ran.
- An `interrupt` control request (not exercised).

Afterwards, `claude --resume <id>` in a TUI showed the Chat turns.

**Claude has no guard against two writers.** `-p --resume` ran while the TUI had the session
open. The TUI's next turn then parented past the headless turn, which forked the conversation,
and the headless turn became an orphan branch. Graftty would have to enforce exclusivity itself.

**Prompt cache across a handoff** (from the sandbox JSONL usage):

- **TUI → headless:** read 29,197 cached tokens, which is the TUI's full prior prefix of
  24,977 + 4,220. The cache was kept.
- **Headless → TUI:** used a different `api-request-shape` hash and re-wrote 10,915 tokens.
- **Long conversations:** the size of that re-write on a long conversation is **unmeasured**.
  Worst case it is the whole conversation, on every switch back.

### Capability matrix

✅ verified · ◐ partial, inferred, or untested · ✕ not available · ⚠ undocumented internal

| | Codex app-server | Antigravity RPC | Claude attach | Claude handoff (`-p`) |
|---|---|---|---|---|
| History | ✅ | ✅ ⚠ | ✅ JSONL ⚠ | ✅ JSONL |
| Live rows | ✅ | ✅ ⚠ | ◐ JSONL tail, one row per block | ✅ |
| Text deltas | ✅ | ◐ step text grows while generating | ✕ | ✅ |
| Real user turn | ✅ | ✅ ⚠ | ✅ via PTY (shared input box) · ✕ via peer socket | ✅ |
| Busy / idle / waiting | ✅ | ✅ ⚠ | ✅ `sessions/<pid>.json` ⚠ | ✅ |
| Answer approvals | ✅ | ✅ ⚠ | ✅ `PermissionRequest` hook, first answer wins | ✅ |
| Interrupt | ✅ | ◐ RPC exists | ◐ Esc through the PTY | ◐ control request |
| Command list | ✅ skills | open | ✕ (would need to scan skills and commands dirs) | ✅ `initialize` |
| Terminal stays live | ✅ | ✅ | ✅ | ✕ exclusive |

### Option B, the handoff, in more detail

If the handoff is chosen, either alone or as an upgrade on top of attach, Graftty-side work is
needed beyond the backend:

- **Not the existing resume path.** `ManagedAgent.restartConversation()` requires `.closed` and
  calls `resetConversationAssignment()`. That mints a new assignment, which changes
  `AgentChatBinding` and archives the old one. A handoff needs a new state on the agent, for
  example `chatOwned(pid)`, that keeps the assignment.
- **The exit must not look like the agent ending.** The TUI's exit publishes an
  `AgentLifecycleEvent` from the pane shell. Unless it is suppressed for a handoff, the agent
  goes `.closed`/`.interrupted`, and `AgentChatHost.offers()` (which requires running or waiting)
  drops Chat mid-switch.
- **Process ownership.** The headless process belongs to the host app, not zmx, so an app quit or
  update kills it mid-turn. On launch it needs a recovery rule, such as "chat-owned and no live
  pid: resume the TUI in the pane". It also needs a pane placeholder while Chat owns the session.
- **Who may switch.** Switching only when idle is mandatory. Without a rule, a mobile viewer
  opening Chat ends the Mac user's TUI. Require the pane controller (`notController` already
  exists) or an explicit "Move to Chat" action.
- **What is lost on every switch:** background shells, `Monitor` watchers, running subagents,
  `/loop` and cron jobs, MCP server processes, in-memory "allow for session" grants, and possibly
  the prompt cache (above). Launch flags must be captured and replayed. The pid changes, so
  presence, `ClaudeHookSessionBinder`, and peer-socket bindings must re-bind.

### Not investigated

These were noted but not probed, to avoid touching the user's shared supervisor:

- **`claude --bg` / `claude attach` / `claude agents`.** These run a session under the user's
  shared daemon. `claude logs` "prints recent terminal output", which suggests a PTY-level
  attach, not a structured protocol. `--bg --resume` is the one documented path that detects an
  already-running session.
- **`--remote-control`.** Lets claude.ai drive a local TUI through Anthropic's cloud. Not a local
  API.

## Recommendation and sequencing

1. **Refactor (no behavior change).** Extract an `AgentChatBackend` protocol and a shared feed
   core from `CodexChatSession`, and make `offers()`/`resolve()` provider-aware.
2. **Antigravity Chat.** Build `AntigravityChatSession` on the existing binder transport,
   gated on a version probe and pinned by a frame-replay test. This is the biggest win for the
   least risk.
3. **Claude attach.** In order:
   - a `ClaudeTranscriptDecoder` that turns JSONL rows into `AgentChatItem`s, tailed live, with
     turn state from `sessions/<pid>.json`;
   - a Graftty-plugin `PermissionRequest` hook that waits on the host, so Chat can answer
     approvals;
   - sending by guarded paste into the pane.

   The decoder is needed under either option, so it is safe to start first. Ship it read-only
   if the send path is still being decided.
4. **Claude handoff, only if needed.** Use it if deltas, the command list, or interference-free
   sends turn out to matter more than a live terminal. Build it as an explicit "Move to Chat"
   action with the lifecycle work above.

## Open questions for the user

- **Claude send path.** Is a paste into the pane acceptable (real turns, but it shares the input
  box with someone typing at the Mac)? Or are sends worth the stop/resume handoff?
- **Antigravity command menu.** Leave it empty, or dig for a list RPC (`GetAgentScripts`,
  `GetAvailableCascadePlugins`)?
