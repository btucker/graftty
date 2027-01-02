# Phone Approvals Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Answer the Mac's remaining approval prompts from a paired iPhone or iPad, up to 15 minutes late.

**Architecture:** An in-memory `HostApprovalRequests` on the Mac owns each request. The Mac prompt and the phone both answer through it. The phone lists and answers over the worktree-management channel, prompted by a revision in the sidebar snapshot and by an encrypted push.

**Tech Stack:** Swift, SwiftUI, LocalAuthentication, existing SSH channels and HPKE push.

**Spec:** docs/superpowers/specs/2027-01-01-phone-approvals-design.md

## Global Constraints

- Mac prompt: 60 seconds. Card: 15 minutes from the first request. At most 10 cards.
- A late approval works once, for the same worktree, request content and target.
- Only a directly paired iPhone or iPad whose current key matches, with worktree management and terminal control allowed, may list or answer.
- Approve always authenticates on the phone. Deny does not.
- Nothing is persisted. Request text never goes in the sidebar snapshot.
- Build only with `scripts/swiftpm`. Regenerate SPECS.md. Comments only where code cannot say it.

## Review Focus

- The Mac is locked and its dialog fails at once: the phone can still answer.
- The command is killed before the phone answers: the approval waits for the retry.
- Pane numbers shift before the retry: the approval does not apply.
- Face ID is cancelled or fails: nothing is sent and the card stays.
- The card expired or was answered elsewhere: the phone says so and removes it.

---

### Task 1: Shared types

**Files:** Create `Sources/GrafttyProtocol/HostApproval.swift`, `Tests/GrafttyProtocolTests/HostApprovalTests.swift`. Modify `WorktreeManagementEnvelope.swift`, `SidebarNavigation.swift`, `RemoteNotificationEvent.swift`, and every exhaustive switch over `WorktreeManagementRequest`.

**Produces:**
- `HostApprovalCard { id: UUID, title: String, reason: String, scope: String?, offersRemember: Bool, rememberByDefault: Bool, source: String?, commandIsWaiting: Bool }`
- `HostApprovalDecision: String { deny, once, remember }`
- `HostApprovalRequest { list, answer(id: UUID, decision: HostApprovalDecision) }`
- `WorktreeManagementRequest.hostApproval(HostApprovalRequest)`, `WorktreeManagementResponse.hostApprovals([HostApprovalCard])` (the cards still open). Error codes: `approval-gone`, `approval-forbidden`.
- `SidebarSnapshot.approvalRevision: UUID?`, nil when no card is open.
- `RemoteNotificationEvent.Kind.hostApproval` (`host_approval`), whose event `id` is the card ID.

- [ ] Test: both envelopes round-trip; a snapshot without `approvalRevision`, or with a malformed one, still decodes.
- [ ] Implement, run, commit.

### Task 2: Approval list on the Mac

**Files:** Create `Sources/Graftty/App/HostApprovalRequests.swift`, `Tests/GrafttyTests/HostApprovalRequestsTests.swift`. Modify `RemoteSocketApprovals.swift` (owns the list; `forgetAll` clears it).

**Produces:** `@MainActor @Observable final class HostApprovalRequests` with
`begin(_:key:)`, `answer(id:decision:) -> Bool`, `finish(id:...)`, `takeLateApproval(key) -> Decision?`, `cards`, `revision`, `forget()`.

- [ ] Tests: late approval is taken once; expiry; deny closes; a rerun reuses the card and keeps its deadline; different key does not match; 11th card refused; unverified request leaves no card; forget clears.
- [ ] Implement, run, commit.

### Task 3: Mac prompt and router

**Files:** Modify `SocketApprovalPrompt.swift` (add `.unanswered`, close on cancellation), `SocketRequestRouter.swift`, `SocketRouterCharacterizationTests.swift`.

- [ ] Tests through `handleRequest`: phone approval dispatches and cancels the Mac prompt; a locked Mac still waits for the phone; late approval dispatches the same message once with a new operation ID; changed text and moved panes ask again; second concurrent request gets a card; the refusal names the 15-minute retry only when a card is open; no paired phone keeps today's behavior.
- [ ] Implement, run, commit.

### Task 4: Mac channel, snapshot and push

**Files:** Modify `GrafttyApp+WebRTCHostChannels.swift`, `GrafttyApp.swift`, `MacPushNotifications.swift`, `HeadlessHostControl.swift` (peer check).

- [ ] Tests: iPhone and iPad may answer; Mac, Linux, a changed key and a peer without capabilities may not.
- [ ] Implement, run, commit.

### Task 5: Phone

**Files:** Create `Sources/GrafttyMobileKit/Session/HostApprovalsModel.swift`, `Sources/GrafttyMobileKit/UI/HostApprovalViews.swift`, `Tests/GrafttyMobileKitTests/Session/HostApprovalsModelTests.swift`. Modify `MultiHostFeed.swift`, `RootView.swift`, `MobileHomeHubView.swift`, `WorktreeListContent.swift`, `BiometricGate.swift`, `MobileAgentNotifications.swift`, and the Xcode project for the new test.

- [ ] Tests: a changed revision fetches; nil clears without a request; approve sends only after authentication; failed authentication sends nothing; deny skips authentication; `approval-gone` removes the card and says so; a push selects the card's host and card; a card from one host never reaches another.
- [ ] Implement, build and test for the simulator.

### Task 6: Finish

- [ ] Docs (`docs/cli.md`, `docs/agents.md`), SPECS.md, `/simplify`, `/code-review xhigh --fix`, draft PR, CI.
