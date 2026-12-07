# Answer with the evidence in view (arrival, build spec)

Status: build spec · 2026-12-06 · supersedes
`2026-12-06-your-words-origin-design.md` and earlier drafts of this file ·
design spike: `docs/design-spikes/train-of-thought/03-arrival-v3.html`
(earlier: `02-arrival.html`, `01-directions.html`) · reviewed in three rounds
by Antigravity and Codex; the last round said "build with changes", and
those changes are folded in here.

## Intent

A Graftty user runs many agents in parallel and jumps between their
worktrees. On each switch they must reload, fast, enough understanding to
steer that agent **correctly**. Often another agent created the worktree,
sometimes a chain of agents, so the user never typed anything there.

On arrival the user needs: what the agent is asking and the evidence to
judge it; what the agent has revised that the user knew, since they've been
gone; and who started this worktree, with the user's own words when Graftty
can verify them. This spec does that inside the existing right column and
the existing iPhone ask banner. Spatial orientation across worktrees is out
of scope (explored separately in the `world-model-spatial` worktree); the
sidebar keeps recent-activity order.

## User decisions

- Label: **"Since you've been gone"**.
- "Change" means a fact the user knew being revised or extended, not code
  activity. Agents report revisions; Graftty infers none.
- Verified automatic quotes are in the first build (not pins only).
- Sidebar ordering is unchanged.

## Evidence, and its limits

The spike's research table links every source. In short:

- Restoring real artifacts helped developers resume (Parnin & DeLine 2010,
  tasks completed; TaskSnap 2026, 39 analysed, bundled mechanisms; Rule et al.
  2017, six participants). Chips here are paths *to* artifacts, a weaker cue.
- Ask-first and option consequences are a product hypothesis informed by
  Endsley (1995).
- A noticed revision helps updating and an unnoticed one interferes
  (Wahlheim & Jacoby 2013; Wahlheim, Smith & Delaney 2019, where reminders
  can also impair). Agent-reported revisions can be omitted, which is that
  interference case; the list is labelled as reported, with its author.
- Mixed human–AI work blurs authorship (Zindulka et al. 2026), so the quote
  claims only that the user wrote it in the turn that launched the agent,
  not that it authorized the launch.
- Designs that reduce overreliance are liked less (Buçinca et al. 2021);
  success is measured by correct decisions, not speed.

## Goals

1. **Verified origin.** When agent A launches agent B during a turn that the
   user's own message started, B records that message's user-typed text, and
   B's card shows it labelled by what is known.
2. **Reported revisions.** Agents can report revisions and extensions in the
   context update; the Purpose block shows those newer than where the user
   left on this device under "Since you've been gone".
3. **Evidence beside the ask.** An ask can name up to four files; the asking
   card lists their names beneath the question. (The PR badge in the
   Purpose block already shows failing checks; no second indicator.)
4. **iPhone.** The existing request banner over the terminal shows the same
   evidence and quote.

## Non-goals (this build)

- Carrying a quote across more than one hop. A verified A→B and a verified
  B→C do not make A's words binding on C; C shows "via B" with no quote.
- Pins ("Pin as intent"). Possible follow-up.
- Worktree-wide changed-file lists and "touched since you left" accents (no
  defensible baseline; reviewers disagreed). Files come only from the ask.
- Opening a file's diff from a chip. Chips are labels in this build.
- Rail "you left here" marker, sidebar changes, peek cards.
- Several replyable asks per worktree; per-check dots; turn counts.
- Changing the "Suggested" option badge (CONTEXT-61 unchanged).

## Anti-goals

- Decoration without a job: no new type face or palette for your words, no
  tags, pills or badges on entries, no internal words ("turn", "revision")
  in copy. (Reviewed against an LLM UI smells checklist.)

- Agent or generated text in the user's style.
- A quote chosen by timing alone, or inferred across hops.
- Showing anything twice: the ask stays in its card.
- A revision displayed without its author.

## Constraints found in the code

- Turn-start capture: the user-prompt hook calls
  `AttentionFileHandoff.progress(worktree:agentID:runtime:sessionID:userPrompt:startsTurn:hookEvent:)`
  (`AttentionFileHandoff.swift:330-372`), writing a progress file whose
  envelope carries the **native** agent ID (`TeamAgentIdentity` raw value)
  and session ID. Transcript-only capture (`input(_:…)`, :375-383) writes
  `agentID: nil`; those inputs are never used for verification.
- Ingestion: GUI (`GrafttyApp.swift:941-948`) and headless
  (`HostMaintenance.swift:160-170`) call `recordUserInput(input)` and drop
  the envelope's agent ID. Stops arrive through `.stop` events with agent ID.
- The Mac drains handoff files asynchronously (`AttentionHandoffDrain`,
  `Sources/Graftty/App/AttentionHandoffDrain.swift`); a launch could be
  handled before the turn-start file is applied.
- `UserInput` (`WorktreeHistory.swift:55-114`): `parts` kept only when a part
  has a presentation; `source` is the single part's source or nil for mixed;
  combined `text` capped at 2,000 characters / 8,000 bytes.
- Launch: `AgentControl.add` (`AgentControl.swift:329-380`) matches the
  caller by `nativeAgentID == request.callerAgentID` and sets
  `parentManagedAgentID` within one repository. `restartConversation`
  (`ManagedAgent.swift:323`) resets the assignment and overwrites
  `launchOrigin`.
- Worktree creation source already exists (`WorktreeHistory.Origin`:
  "Created by you" / "Created from <worktree>", `WorktreeHistory.swift:365`).
- Context update fields and validation: `WorktreeContextUpdate.swift:6-80`;
  context owner rules in `AppState+ControlAttention.swift:98-120`.
- Ask in the card: `AgentCardRequest.swift`, `WorktreeContextAsk.swift`
  (CONTEXT-61, CONTEXT-62). iPhone request banner: `WorkspaceInputRequest`
  (`SidebarWorktreeReport.swift:220-316`), mounted by
  `SingleSessionView.compactFloatingHeader` (`SingleSessionView.swift:842-888`).
- Purpose block: `WorktreePurposeBlock.swift`; column 180–220 pt.

## Approaches

1. Origin card with agent-quoted words (first draft) — rejected: ritual,
   prose, self-graded marks.
2. Separate arrival block (v2) — rejected: duplicates, infeasible terminal
   marks, timing-inferred quotes.
3. **Evidence in place (chosen).** Existing column and iPhone banner; host
   binding for quotes; agent-reported revisions with attribution.

## Design

### Piece 1 — Turn binding and verified origin (host)

**Record the agent on inputs.** `UserInput` gains optional `agentID:
String?` (native agent identity) and `sessionID: String?`. Both ingestion
sites copy them from the progress envelope. Older data decodes as nil.

**Track the active turn.** `WorktreeEntry` gains
`activeTurnInputs: [String: UUID]` (native agent ID → input ID), persisted.
- On a progress event with `hookEvent == .userPromptSubmit`, a non-nil
  agent ID and a user input whose `isFromUser` is true: set the entry.
- On a progress event with `hookEvent == .userPromptSubmit` and no user
  input, or input not from the user (a peer or generated delivery): remove
  the entry (a new turn started that the user did not start).
- On a stop event for that agent ID: remove the entry.

**Drain before launch.** `ControlPlatform` gains `drainAttentionHandoff()`.
`AgentControl.add` calls it before resolving the caller. Mac: synchronously
consume pending handoff files through the same apply path as the drain.
Headless: same with its consumer.

**Bind at launch.** In `AgentControl.add`, when the caller agent ID and
caller worktree are known and `activeTurnInputs[callerAgentID]` names an
input still in history, build `ManagedAgent.LaunchSource`:
- `launcherName`, `launcherWorktreePath`, `launcherWorktreeName`,
  `launchedAt`;
- `inputID`, `inputAt`;
- `words`: the user-typed text only — the `.user` parts of `parts` joined
  with "\n…\n" between non-adjacent parts, or `text` when `source == .user`;
  nil when the input is mixed and has no parts (fail closed);
- `wordsTruncated`;
- `answeredProposal`: when `words` has fewer than 8 words, the text of the
  latest `AgentResponse` from the launcher's own session before `inputAt` (≤ 300
  characters), else nil;
- `viaChain`: the launcher's own `LaunchSource` hops (names and worktree
  names only, ≤ 8), so the card can show "via".
If no active turn input exists, `LaunchSource` is still recorded with
launcher fields and nil `words` (fact only).

`launchSource` is immutable: set once at creation, copied unchanged by
`restartConversation`, `retryLaunch` and resume.

**Project.** `AgentSessionInfo` gains `launchSource` (bounded: words ≤ 2,000
characters, proposal ≤ 300) so paired Macs and iOS render it.

### Piece 2 — Reported revisions (protocol, host, skills)

`WorktreeContextUpdate` gains `revisions: [Revision]?`:
- `kind`: `revise` or `extend`;
- `subject`: 1–60 characters;
- `now`: 1–200 characters;
- `was`: required for `revise` (1–200), absent for `extend`.

Validation: at most 3 per update; an update with only `revisions` is valid
and has changes. Invalid entries make the update invalid (CLI exit 64, as
other fields).

The host stores accepted entries on the worktree brief as
`RevisionEntry` (id, receipt ID, timestamp, author managed-agent ID, author
name, author is context owner, kind, subject, now, was). Retain the newest
32. Deduplicate by receipt ID + subject + now. Any agent in the worktree may
report; entries keep their author. Purpose changes are **not** auto-added.

Skills (`Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty/SKILL.md`;
Claude copies are symlinks): add a short section — send a `revise` when you
reverse or narrow the plan, scope or a decision the user may know; send an
`extend` when you add one; never for routine progress.

### Piece 3 — Where you left and "Since you've been gone" (clients)

**Where you left (per device, local).** A small store keyed by owning host
+ worktree path holds `leftAt`. A visit counts when the worktree was
selected and visible for ≥ 10 s, or the user answered or typed to an agent
there. On leaving after a counted visit, a pending departure is set; it
commits `leftAt` after 2 minutes unless the user returns, in which case the
earlier value stands. iPhone: a visit counts only when the Context drawer
was opened or the request banner was acted on. No record means first visit:
the section is absent.

**Purpose block.** When there are revision entries newer than `leftAt`:
"Since you've been gone · 42 min", then up to two entries, `revise` first,
each as plain text: `subject: now`, for `revise` the previous value dimmed
and struck through beneath it, and the author name in secondary text. No
tags or pills: the struck-through line is what marks a revision. "N more ›"
expands the rest in place. Absent otherwise.

**Lineage line.** Under the Purpose title area, when the primary agent has a
`launchSource`: "Started by <launcherName> from <launcherWorktreeName>"
plus "via …" when `viaChain` is non-empty. Otherwise the existing creation
source text is unchanged.

### Piece 4 — Ask card and iPhone banner (clients)

Ask attention gains optional `files: [String]` (≤ 4 paths, each ≤ 200
characters), stored with the question and projected with it.

In the asking card (`AgentCardRequest`) under the question:
- file names on one secondary line separated by " · " (full path as
  help/accessibility label);
- when the asking agent has `launchSource.words`: the attribution "You, to
  <launcher> · <time>", then, if `answeredProposal`, the proposal in
  secondary text, then the words in the body font with an orange leading
  rule — the color Graftty already uses for user input in the history list
  and scrollback map. No new face or palette. If `words` is nil and a
  launcher exists: "Started by <launcher>".

`WorkspaceInputRequest` on iPhone shows the same chips and the quote's first
two lines; no second banner.

## Order of work

1. Piece 1 host binding (tests first), 2. Piece 2 revisions protocol/host/
skills, 3. Piece 4 ask files + card + iPhone banner, 4. Piece 3 where-you-left
and Purpose block. One PR, one commit per piece, so each can be reviewed
alone.

## Specs to add (EARS; IDs assigned by the builder under CONTEXT / IOS)

- When a user-prompt hook records input from the user for an agent, the
  host shall record that input's agent and session and mark it as that
  agent's active turn input until the agent stops or starts a turn not from
  the user.
- When an agent launches another agent, the host shall apply pending
  handoff events first and record the launch source, including the
  launching turn's user-typed words only when that turn's active input is
  from the user.
- The application shall keep an agent's launch source unchanged across
  restart, retry and resume.
- The application shall render in the user style only text from user-typed
  parts.
- When a context update carries revisions, the host shall validate them,
  retain at most 32 per worktree with their author, and deduplicate repeats.
- While a worktree has reported revisions newer than where the user left on
  this device, the Purpose block shall show them under "Since you've been
  gone", revisions before extensions, each with its author.
- When the user leaves a worktree after a counted visit and does not return
  within two minutes, the application shall record where the user left on
  that device.
- While an agent asks with files, its card and the iPhone request banner
  shall list the file names beneath the question.

## Measures (follow-up)

Correct decisions (not reversed, within stated scope, right agent); time to
first correct steering action; deliberate deferrals; freeze probe. Compare
today's cards and this build.

## Left to the builder

- Exact names, persistence keys, layout at 180–220 pt, tint values.
- Whether the Mac drain call is synchronous on the main actor or awaits the
  drain's queue.
