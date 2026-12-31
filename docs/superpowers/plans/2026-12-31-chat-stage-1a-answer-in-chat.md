# Chat Stage 1a: Answer in Chat — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Claude plans can be read and answered in Chat, a blocked Codex agent shows in Needs you, tables are readable, a refused message says why, and Graftty's own housekeeping stays out of the conversation.

**Architecture:** Each fix extends a path that exists. Plans use the `PermissionRequest` hook that already carries Claude's questions. Codex attention uses the status read that Graftty already makes for every running Codex agent. New wire fields are optional, and a new rejection value is sent only to viewers that advertise it.

**Tech Stack:** Swift 6 and SwiftUI (Mac, GrafttyMobile), Swift Testing, React and TypeScript (web client), Vitest.

**Spec:** `docs/superpowers/specs/2026-12-31-chat-next-level-design.md`, stage 1. The live terminal panel, and Chat from launch, are stage 1b and have their own plan.

## Global Constraints

- "The terminal stays live for people who prefer it." Every request can still be answered there first.
- "Chat doesn't write permanent permission rules." Every `updatedPermissions` entry has `"destination":"session"`. Never offer `bypassPermissions` or `dontAsk`.
- "New optional fields are safe for older clients. New kinds of event, item, request or answer are not." Gate them.
- Applies to Mac, GrafttyMobile and web. Shared views live in `Sources/GrafttyCommandUI`.
- UI copy has no internal vocabulary. Never use the word "Steer".
- Every behaviour has an `@spec`. IDs below start at AGENT-6.466, the next free one on 2026-12-31. Before each commit run `grep -rn "@spec AGENT-6.4[67]" Tests` and renumber if main has taken one. No quotation marks inside spec titles.
- Build and test only with `scripts/swiftpm`, always with `--filter`. The unfiltered suite can hang locally; CI runs it.
- After `web-client/src` changes run `./scripts/build-web.sh` and commit its output.
- Each commit ends with `Co-Authored-By: Claude Opus 5.6 <noreply@anthropic.com>` and includes `SPECS.md` from `python3 scripts/generate-specs.py`.

## Review Focus

1. The plan is answered in the terminal while Chat shows it: the card goes away, and a late press in Chat says it was already answered. (Task 1)
2. A new hook talks to an older Graftty, which would offer a plain Approve with no plan: nothing is approved. (Task 1)
3. A very long plan: it is shown whole or left to the terminal, never cut without saying so. (Task 1)
4. Codex decides an approval by itself within a moment: no alert appears. (Task 3)
5. A command that does real work and also updates Graftty's context, such as `git commit … && graftty context update`: it stays visible. (Task 5)

## What was checked first

Run on 2026-12-31 against Claude Code 2.1.358, in four throwaway sessions with a test hook:

| Hook answer to `ExitPlanMode` | Result |
|---|---|
| `allow` with `updatedInput` equal to the received input | Plan approved, mode becomes `default` |
| The same with `setMode` `acceptEdits`, destination `session` | Plan approved, mode becomes `acceptEdits` |
| The same with `setMode` `auto`, destination `session` | Plan approved, mode becomes `auto` |
| `deny` with a message | Claude stays in plan mode, follows the message and presents a new plan |

`tool_input` holds the whole plan in `plan` and its path in `planFilePath`. Codex's request list has no plan approval: its plan question belongs to its terminal, so it waits for stage 1b.

## Files

| File | Responsibility |
|---|---|
| `Sources/GrafttyProtocol/AgentChatPlan.swift` (new) | The plan request's data and its three approvals |
| `Sources/GrafttyProtocol/AgentChat.swift` | `plan` on a request, `.plan` decision, new rejections and feature |
| `Sources/GrafttyProtocol/GrafttyHousekeeping.swift` (new) | Whether a command only serves Graftty |
| `Sources/GrafttyKit/AgentChat/Claude/ClaudeChatPermission{Hook,Registry}.swift` | Carry the plan and release its answer |
| `Sources/GrafttyKit/AgentLiveness/CodexAttentionMonitor.swift` (new) | Turns Codex status reads into attention changes |
| `Sources/GrafttyCommandUI/AgentChat/AgentChatPlanView.swift` (new) | The plan card |
| `Sources/GrafttyCommandUI/AgentChat/AgentChatTableLayout.swift` (new) | Column widths and wrapping |
| `web-client/src/chat/{transcript.ts,Requests.tsx}` | The same on web |

---

### Task 1: Carry a Claude plan to Chat and back

**Files:**
- Create: `Sources/GrafttyProtocol/AgentChatPlan.swift`
- Modify: `Sources/GrafttyProtocol/AgentChat.swift` (`AgentChatPendingRequest`, `AgentChatDecision`), `ClaudeChatPermissionHook.swift`, `ClaudeChatPermissionRegistry.swift`, `ClaudeChatSession.swift` (`request(for:)`), `ClaudeTranscriptDecoder.swift` (`describe`)
- Test: `Tests/GrafttyKitTests/AgentChat/ClaudeChatPermissionRegistryTests.swift`, `ClaudeChatSessionTests.swift`, new `Tests/GrafttyProtocolTests/AgentChatPlanTests.swift`

**Interfaces — produces:**

```swift
public struct AgentChatPlan: Codable, Sendable, Equatable {
    public static let maximumBytes = 200_000
    public let markdown: String
    public init?(markdown: String)   // nil when blank or over maximumBytes in UTF-8
}
public enum AgentChatPlanAnswer: Codable, Sendable, Equatable {
    case approve(Mode)
    case change(String)
    public enum Mode: String, Codable, Sendable, CaseIterable { case ask, acceptEdits, auto }
}
// AgentChatPendingRequest
public let plan: AgentChatPlan?
public init(id: String, plan: AgentChatPlan)      // kind .other, summary "Review the plan", canAnswerInChat true
// AgentChatDecision
case plan(AgentChatPlanAnswer)                    // wire: {"plan": …}; allows(_:) is true only when request.plan != nil
// ChatPermissionRequest
public var plan: AgentChatPlan?
// ChatPermissionState
case planApproved(AgentChatPlanAnswer.Mode)
case planChanges(String)
```

- [ ] **Step 1: Write the failing protocol tests**

```swift
@Test("@spec AGENT-6.466: When an agent asks for a plan review that Chat can carry, the request shall hold the whole plan, accept only a plan answer, and appear to an older viewer as a request for the terminal.")
func planRequestIsSafeForOlderViewers() throws {
    let plan = try #require(AgentChatPlan(markdown: "# Do it"))
    let request = AgentChatPendingRequest(id: "p", plan: plan)
    #expect(request.canAnswerInChat)
    #expect(request.allows(.plan(.approve(.ask))) && request.allows(.plan(.change("Smaller"))))
    #expect(!request.allows(.plan(.change("  "))) && !request.allows(.accept))
    let json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    #expect(json["canAnswerInChat"] as? Bool == false)
    for decision: AgentChatDecision in [.plan(.approve(.auto)), .plan(.change("x")), .accept, .answers(["q": ["a"]])] {
        #expect(try JSONDecoder().decode(AgentChatDecision.self, from: JSONEncoder().encode(decision)) == decision)
    }
}
@Test func aBlankOrOversizePlanIsRefusedWhole() {
    #expect(AgentChatPlan(markdown: " \n") == nil)
    #expect(AgentChatPlan(markdown: String(repeating: "a", count: AgentChatPlan.maximumBytes)) != nil)
    #expect(AgentChatPlan(markdown: String(repeating: "a", count: AgentChatPlan.maximumBytes + 1)) == nil)
}
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter AgentChatPlanTests`. Expected: does not compile, `AgentChatPlan` not found.
- [ ] **Step 3: Implement the protocol types.** `acceptsApproval` stays false for a plan, as it does for questions, so older viewers offer the terminal.
- [ ] **Step 4: Run** the same command. Expected: 2 tests pass.
- [ ] **Step 5: Write the failing hook and registry tests.** Change AGENT-6.236's text to: *When Claude supplies malformed questions, or a plan that is blank or too large for Chat, the Chat permission hook shall leave the prompt to the terminal.* Add:

```swift
@Test("@spec AGENT-6.467: When Chat answers a Claude plan, the hook shall approve it with the original input and a mode change that lasts for the session, or return the requested changes and leave Claude in plan mode.")
func planAnswersReachClaude() throws {
    let input: [String: Any] = ["plan": "# Do it", "planFilePath": "/p.md"]
    // decision(_:) decodes ClaudeChatPermissionHook.output(for:toolInput:) and returns hookSpecificOutput.decision
    let ask = try decision(.planApproved(.ask), input)
    #expect(ask["behavior"] as? String == "allow")
    #expect((ask["updatedInput"] as? [String: String])?["planFilePath"] == "/p.md")
    #expect(ask["updatedPermissions"] == nil)
    let edits = try #require((decision(.planApproved(.acceptEdits), input)["updatedPermissions"] as? [[String: String]])?.first)
    #expect(edits == ["type": "setMode", "mode": "acceptEdits", "destination": "session"])
    let change = try decision(.planChanges("Smaller"), input)
    #expect(change["behavior"] as? String == "deny" && change["message"] as? String == "Smaller")
}
```

Also add, using the suite's existing fake host:
  - `anOlderHostCannotApproveAPlan`: `run` with a plan request and a poll result of `.allow`, `.deny(message:)` or `.answers` prints nothing.
  - `aPlanAcceptsOnlyAPlanAnswerOnce`: `decide` returns false for `.accept` and `.decline`, true for `.plan(.approve(.ask))`, then false for a second answer.
  - In `ClaudeChatSessionTests`, `aPlanAnsweredInTheTerminalLeavesChat`: register a plan, see it in `requests`, withdraw it, tick, and expect `requests` empty and `answer` false.
- [ ] **Step 6: Run** `scripts/swiftpm test --filter 'ClaudeChatPermission|ClaudeChatSessionTests'`. Expected: the new tests fail to compile.
- [ ] **Step 7: Implement.** `ClaudeChatPermissionHook.request` stops excluding `ExitPlanMode`; it builds `AgentChatPlan` from `tool_input["plan"]` and returns nil when that is nil. Leave `plan` out of the 4 KB `toolInput` copy. `run` releases a plan only for the two plan states. `describe` maps `ExitPlanMode` to `(.tool, "Proposed a plan")`, and the row's `detail` holds the plan until its result arrives and after it.
- [ ] **Step 8: Run** the Step 6 command and `--filter AgentChatPlanTests`. Expected: pass.
- [ ] **Step 9: Regenerate specs and commit** `feat: let Chat carry and answer Claude plans`.

### Task 2: Show the plan and its answers

**Files:**
- Create: `Sources/GrafttyCommandUI/AgentChat/AgentChatPlanView.swift`
- Modify: `AgentChatView.swift` (the request card), `AgentRequestControls.swift` (the agent card), `web-client/src/chat/transcript.ts`, `Requests.tsx`
- Test: `Tests/GrafttyCommandUITests/AgentChatApprovalTests.swift`, `web-client/src/chat/ChatPanel.test.tsx`

**Interfaces:** consumes Task 1. Produces `struct AgentChatPlanView: View { init(plan: AgentChatPlan, theme: GhosttyTheme, isSending: Bool, answer: @escaping (AgentChatPlanAnswer) -> Void) }` and `static func AgentChatPlanView.title(for: AgentChatPlanAnswer.Mode) -> String`.

Fixed copy: heading **Review the plan**. Buttons **Approve** (`ask`, primary), a menu **More ways to approve** with **Approve and accept edits** and **Approve and use auto mode**, and **Ask for changes…**, which opens a text field with **Send changes**. Under the buttons: "Approve keeps asking before edits. The other choices last for this session."

- [ ] **Step 1: Write the failing tests.** Spec: *AGENT-6.468: While a plan waits for review, Chat on Mac, mobile and web shall show the whole plan as formatted text with approve, approve and accept edits, approve and use auto mode, and ask for changes, and shall send changes only when they contain text.* Swift asserts the three titles, and that `approvalDecisions(for:)` is empty for a plan so no plain Approve appears. Vitest renders a plan request, clicks Approve and expects `{ plan: { approve: { _0: 'ask' } } }`; Send changes is disabled until text is typed.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter AgentChatApprovalTests` and `cd web-client && pnpm vitest run src/chat`. Expected: the new tests fail.
- [ ] **Step 3: Implement.** Draw the plan with the transcript's Markdown block view. The plan scrolls inside the card, at most 55% of the Chat height, with the buttons always visible below it. The agent card in Needs Attention shows the heading and **Open in Chat**, not the buttons, because the plan needs reading. Unsent change text survives a view switch, as question answers do.
- [ ] **Step 4: Run** the Step 2 commands. Expected: pass.
- [ ] **Step 5: Build web, regenerate specs, commit** `feat: review Claude plans in Chat`.

### Task 3: Put a blocked Codex agent in Needs you

**Files:**
- Create: `Sources/GrafttyKit/AgentLiveness/CodexAttentionMonitor.swift`
- Modify: `CodexAppServerClient.swift:506-530`, `CodexSessionLiveness.swift`, `Sources/Graftty/App/AppServices.swift:189-196`, `Sources/Graftty/App/NativeTeamDelivery.swift:125-131`, `ControlRequestCore.applyAntigravityAttentionEvent`
- Test: new `Tests/GrafttyKitTests/AgentLiveness/CodexAttentionMonitorTests.swift`, `CodexSessionLivenessTests.swift`

**Interfaces — produces:**

```swift
public enum CodexThreadActivity: Sendable, Equatable { case busy, idle, waiting(AgentHookAttentionReason) }
// CodexAppServerClienting; default implementation returns nil
func threadActivity(socketPath: String, expectedCWD: String, target: CodexAppServerTarget) async -> CodexThreadActivity?
// CodexSessionLiveness
public struct Reading: Sendable, Equatable { public let record: CodexAppServerSessionRecord; public let activity: CodexThreadActivity }
public init(onReadings: @escaping @Sendable ([Reading]) async -> Void = { _ in })
public actor CodexAttentionMonitor {
    public init(onEvent: @escaping @Sendable (AgentAttentionEvent) async -> Void)
    public func apply(_ readings: [CodexSessionLiveness.Reading], runningSessions: Set<String>) async
}
```

Rename `AntigravityAttentionEvent` and `AntigravityAttentionTransition` to `AgentAttentionEvent` and `AgentAttentionTransition`, add `runtime: TeamHookRuntime` to the event, and rename the core function to `applyAgentAttentionEvent`. Do not add a case to `ProviderSleepActivity`: it crosses the control socket.

- [ ] **Step 1: Write the failing tests.** Spec: *AGENT-6.469: While a running Codex thread reports that it waits for approval or user input in two consecutive status reads, the application shall show its agent as needing the user whether or not Chat has been opened, and shall clear that when the thread stops waiting or its session ends.*

```swift
@Test func oneWaitingReadIsNotYetAnAlert() async            // waiting, busy → no events
@Test func twoWaitingReadsRaiseOnceAndClearOnce() async     // waiting ×3, busy ×2 → [needsAttention(.permission), cleared(isRunning: true)]
@Test func aFailedReadNeitherRaisesNorClears() async        // waiting ×2, reading absent but session running, waiting → one event
@Test func aSessionThatEndsIsCleared() async                // waiting ×2, session gone → cleared(isRunning: false)
@Test func waitingFlagsNameTheReason() async                // waitingOnApproval → .permission; waitingOnUserInput → .question; both → .permission
```

- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'CodexAttentionMonitorTests|CodexSessionLivenessTests'`. Expected: does not compile.
- [ ] **Step 3: Implement.** `threadActivity` is the `currentTurnOnly` read, which now keeps the flags it discards. `turnLiveness` becomes `threadActivity` with `waiting` mapped to `.idle`. The monitor clears only what it raised, so it never removes a question that a hook recorded.
- [ ] **Step 4: Run** the Step 2 command with `|AntigravityAttentionMonitorTests` added. Expected: pass.
- [ ] **Step 5: Check it live** with Codex 0.180.0 in an isolated Graftty copy. Never open Chat. Cause one approval: the worktree moves to Needs you, and leaves it after an answer in the terminal. Then turn on Codex's automatic approval review and run a command it approves by itself: no alert may appear. If the waiting flag is set for longer than two reads during that review, stop and report it, because the flag then doesn't mean what this task assumes.
- [ ] **Step 6: Regenerate specs and commit** `fix: show a blocked Codex agent in Needs you`.

### Task 4: Say why a message was not sent

**Files:**
- Modify: `AgentChat.swift` (`AgentChatRejection`, `AgentChatFeatures`), `ClaudeChatSession.swift` (`submit`, `send`, `type`), `AgentChatHost.swift:304-307`, `AgentChatModel.swift` (`rejectionMessage`, `message`), `web-client/src/chat/transcript.ts` (`REJECTIONS`, `claudeProblem`) and its advertised features
- Test: `ClaudeChatSessionTests.swift`, `AgentChatModelTests.swift`, `web-client/src/chat/transcript.test.ts`

**Interfaces — produces:** `AgentChatFeatures.sendReasons` (`1 << 6`, name `sendReasons`, in `fullChat`) and these rejections:

| Case | When | Copy |
|---|---|---|
| `dialogOpen` | Claude's status is `waiting` and the message was not queued | "Claude is waiting for an answer. Answer it first, then send this." |
| `commandUnsupported` | The text starts with `/` or `!` | "Slash commands and shell mode aren't supported from Chat." |
| `inputUnreadable` | The input box can't be read | "Chat can't find Claude's input box in the terminal. Your message was not sent." |
| `draftStuck` | The terminal's draft could not be cleared | "Clear the terminal's draft to send from Chat." |

- [ ] **Step 1: Write the failing tests.** Spec: *AGENT-6.470: When Chat cannot deliver a message to Claude, the application shall say whether a dialog is open, the command is unsupported, the input box cannot be read, or the terminal draft could not be cleared, and shall report a viewer that does not know these reasons the agent as busy or unavailable.* One session test per row, one host test that a viewer without `.sendReasons` gets `.busy` for `dialogOpen` and `.unavailable` for the rest, and one model test per copy. Keep `terminalBackedRejectionsExplainWhatToDo`: it covers older hosts.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'ClaudeChatSessionTests|AgentChatModelTests|AgentChatHostTests'`. Expected: does not compile.
- [ ] **Step 3: Implement**, downgrading in `AgentChatHost.submit` beside the `draftChanged` rule. Internal queue logic compares against `.busy`; keep `dialogOpen` out of the queue's retry path.
- [ ] **Step 4: Run** the Step 2 command and `cd web-client && pnpm vitest run src/chat`. Expected: pass.
- [ ] **Step 5: Build web, regenerate specs, commit** `fix: say why Chat could not send a message`.

### Task 5: Keep Graftty's housekeeping out of the conversation

**Files:**
- Create: `Sources/GrafttyProtocol/GrafttyHousekeeping.swift`
- Modify: `AgentChat.swift` (`AgentChatItem.isHousekeeping: Bool?`, `AgentChatPendingRequest.isHousekeeping: Bool?`), `AgentChatBroadcaster.swift` (where items and requests enter), `AgentChatPresentation.swift` (`rows`), `ManagedAgentPrompt.swift`, `AgentChatView.swift`, web `activity.ts`, `prompt.ts`, `Requests.tsx`
- Test: new `Tests/GrafttyProtocolTests/GrafttyHousekeepingTests.swift` and `ManagedAgentPromptTests.swift` beside it, `AgentChatPresentationTests.swift`, `AgentChatBroadcasterTests.swift`, web `activity.test.ts`

**Interfaces — produces:**

```swift
public enum GrafttyHousekeeping { public static func isOnlyHousekeeping(command: String) -> Bool }
public extension ManagedAgentPrompt { static func split(_ text: String) -> (user: String, launch: String?) }
```

A command is housekeeping when, with a shell wrapper and heredoc bodies removed and split at `&&`, `||`, `;`, `|` and new lines, at least one part runs `graftty context update`, `graftty context show` or `graftty attention report` (by name or by any path ending in `/graftty`), and every other part is `cd`, `echo`, `printf`, `true` or a comment. Anything it can't parse is not housekeeping.

- [ ] **Step 1: Write the failing tests.** Spec: *AGENT-6.471: While a command only updates or reads Graftty's own context, Chat shall leave it out of the conversation and its step counts, and shall keep any command that does other work.*

```swift
@Test(arguments: [
    ("graftty context update --stdin <<'E'\n{\"now\":{\"summary\":\"rm -rf\"}}\nE", true),
    ("/bin/zsh -lc 'graftty context show --json'", true),
    ("cd /tmp && graftty context update --stdin < a.json; echo \"ctx $?\"", true),
    ("git commit -m x && graftty context update --stdin < a.json", false),
    ("graftty context show --json > notes.txt", false),
    ("echo \"$(git push)\" && graftty context show --json", false),
    ("graftty team send main hi", false), ("echo graftty context update", false), ("graftty context update 'unclosed", false),
])
func onlyPureHousekeepingIsHidden(command: String, expected: Bool) {
    #expect(GrafttyHousekeeping.isOnlyHousekeeping(command: command) == expected)
}
```

Presentation tests: a group with only housekeeping makes no row; a group of three with one housekeeping counts two; a housekeeping item whose outcome is `failed` also makes no row. `split` tests: today's three footers and the historical one return the same `user` text as `userText`; a message with a valid identity sentence and unknown wording after it returns that remainder as `launch`, so nothing is lost.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter 'GrafttyHousekeepingTests|AgentChatPresentationTests|AgentChatBroadcasterTests|ManagedAgentPromptTests'`. Expected: does not compile.
- [ ] **Step 3: Implement.** The host stamps the flag once; viewers only read it. Redirection to a file and command substitution are never housekeeping. A message with `launch` text shows a small "Started by Graftty" line that opens it. A housekeeping approval keeps its buttons, with the heading "Update this agent's status in Graftty?" and the command folded.
- [ ] **Step 4: Run** the Step 2 command and `cd web-client && pnpm vitest run src/chat`. Expected: pass.
- [ ] **Step 5: Build web, regenerate specs, commit** `feat: keep Graftty housekeeping out of Chat`.

### Task 6: Tables that wrap

**Files:**
- Create: `Sources/GrafttyCommandUI/AgentChat/AgentChatTableLayout.swift`
- Modify: `AgentChatTranscriptView.swift:1073-1103`, `web-client/src/styles.css:779`
- Test: new `Tests/GrafttyCommandUITests/AgentChatTableLayoutTests.swift`

**Interfaces — produces:** `static func AgentChatTableLayout.columnWidths(ideal: [CGFloat], available: CGFloat, minimum: CGFloat = 96) -> [CGFloat]`, and a SwiftUI `Layout` that uses it.

Rule: a column never gets more than its ideal width. When all fit, all get their ideal. Otherwise share the space: any column whose ideal is at most an equal share gets its ideal, and the rest split what remains, repeating until nothing changes. No column goes below `min(ideal, minimum)`; if that overflows, the table scrolls sideways.

- [ ] **Step 1: Write the failing tests.** Spec: *AGENT-6.472: When a table has more text than fits, Chat shall wrap its cells and give unused width to the columns that need it, and shall scroll sideways only when the columns cannot fit at a readable width.*

```swift
#expect(columnWidths(ideal: [80, 200], available: 600) == [80, 200])
#expect(columnWidths(ideal: [80, 900], available: 600) == [80, 520])
#expect(columnWidths(ideal: [80, 900, 700], available: 600) == [80, 260, 260])
#expect(columnWidths(ideal: [400, 400, 400, 400, 400], available: 300) == [96, 96, 96, 96, 96])
#expect(columnWidths(ideal: [], available: 300) == [])
```

And one hosted-view test: a two-column table with a 400-character cell in a 600 pt view is taller than the same table with a 10-character cell, and no wider than 600 pt.
- [ ] **Step 2: Run** `scripts/swiftpm test --filter AgentChatTableLayoutTests`. Expected: does not compile.
- [ ] **Step 3: Implement**, measuring ideal widths once per block and caching them in the layout's cache. On web, wrap the table in the scroller and use `overflow-wrap: anywhere` with a 96 px minimum cell width.
- [ ] **Step 4: Run** the Step 2 command. Expected: pass.
- [ ] **Step 5: Build web, regenerate specs, commit** `fix: wrap table cells in Chat`.

### Task 7: Prove it with real agents

- [ ] **Step 1:** Run every filter above in one command, `scripts/check-linux-test-allowlist.py`, and `python3 scripts/generate-specs.py --check`. Compile the iOS app and its tests for the simulator, because `scripts/swiftpm test` skips UIKit-only code. Expected: all pass.
- [ ] **Step 2:** In an isolated Graftty copy with Claude Code 2.1.358, on Mac and the simulator: approve a plan each of the three ways, ask for changes twice in a row, and answer one plan in the terminal while Chat shows it. Record the mode Claude reports each time.
- [ ] **Step 3:** Repeat the audit's table, housekeeping and send-error cases, and time a 400-item session as the audit did. Its longest stall may not exceed the 125 ms measured then.
- [ ] **Step 4:** Run `/code-review xhigh --fix`, repeat Step 1, push, and confirm CI.
