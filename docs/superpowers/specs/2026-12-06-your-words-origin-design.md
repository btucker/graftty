# Your words: origin, relay and restatement for agent-created worktrees

> **Superseded** by `2026-12-06-switch-in-arrival-design.md` after review. Kept for the record.

Status: draft for approval · 2026-12-06 · design spike:
`docs/design-spikes/train-of-thought/01-directions.html`

## Intent

A Graftty user jumps between many worktrees and has to reload, fast, what
each agent needs from them in order to steer it. Most of those worktrees were
created by another agent, often by a chain of agents (user → lead → agent 2 →
agent 3). There is no train of thought *in* such a worktree to recover: the
user's intent lives upstream, in something the user said to the agent that
started the chain. Every cue in the worktree they land in was written by an
agent, and each hop paraphrased the one before.

Research gathered for the sprint (sources and access levels in the spike):

- Passing the original through every hop keeps nearly everything; retelling
  keeps little (handover study: 99% with a full sheet vs 2.5% spoken, after 5
  cycles; abstract only).
- Intent seldom survives one hop: 34% of subordinate actions matched intent
  once conditions changed, even with a written intent and a back-brief. Those
  who matched had re-read the original (Shattuck, secondary).
- LLM rewrite chains drift fastest in the first hops.
- People misattribute whose idea something was when they and an AI both
  contributed (92% correct alone; 64% and 38% in mixed cases), and an
  "AI-written" label alone does not prevent it. Sources stay distinguishable
  when several features differ together (place, color, type).
- Receivers restating a handoff (I-PASS, the Army back-brief) makes
  misunderstanding visible. It does not by itself prevent drift.

So: show the user's own words, verbatim, in every worktree that came from
them; show the chain they travelled through; and have each new agent say back
what it understood, in a way the user can check against their words.

## Goals

1. **Origin card.** In an agent-created worktree, the user sees the message(s)
   of theirs that started the chain, verbatim, styled so they are
   unmistakably the user's, plus a breadcrumb of the chain.
2. **Carry the words down.** The user's words travel verbatim inside each
   delegation brief, so every agent in the chain has them, and Graftty can
   verify that what an agent presents as the user's words really are.
3. **Restatement.** Each CLI-launched agent reports, before starting work, what
   it understood it will and won't do, point by point against the user's
   words. The user sees mismatches on arrival.
4. **Drift check.** The restatement's points, plus a side-by-side relay of the
   briefs with the user's words highlighted wherever they survived verbatim.
5. Works on Mac, iPad and iPhone, local and paired hosts.

## Non-goals

- Nesting sidebar worktree rows under the worktree that created them (see
  "Question for the user").
- Logging or dashboards for the success measures in the spike. Follow-up.
- Any origin display for agents the user started themselves (from the UI, by
  typing in a terminal, or by resuming a session) with no parent agent. Their
  words are already in their own timeline.
- Model-generated judgments made by the host. Graftty runs no model for any
  part of this feature.

## Anti-goals

- **Text shown as the user's that the user did not write.** Every line in the
  user's style must be a verified verbatim excerpt of a stored human input. A
  wrong message in the user's style is worse than an empty card.
- **Steering the user's answer on a model's judgment.** No hint under an ask
  that points at an option.
- **Making delegation fragile.** A missing or malformed block must never fail
  `graftty agent add`, and a bad restatement must not lose the rest of a
  context update.

## Constraints found in the code

- Human inputs: `WorktreeHistory.UserInput` (`Sources/GrafttyProtocol/WorktreeHistory.swift:55`)
  has a stable `id`, `timestamp`, `text` (≤ 2000 chars, `wasTruncated`), and
  `source` (user / agent / generated); no agent or session ID. At most 128 per
  worktree, oldest evicted.
- Agent records: `ManagedAgent` (`Sources/GrafttyKit/Teams/ManagedAgent.swift`)
  holds `parent` (member, worktree, runtime, agentID), `parentManagedAgentID`
  (set only when the caller is an agent in the same repository),
  `initialPrompt` (verbatim brief), `launchOrigin`, `role`. No explicit launch
  time; `nativeBindingDate` is when the provider session bound.
- `graftty agent add` host handler: `Sources/GrafttyKit/Notification/AgentControl.swift:329`.
  It knows the caller worktree and caller agent ID, not the caller's history.
- Worktree creation: `WorktreeHistory.Origin` records `.worktree` + path/name.
- Context updates: `WorktreeContextUpdate` → `Sources/GrafttyCLI/Context.swift`
  (`allowed` keys, `isValid`) → file handoff → `recordAgentRecap`
  (`AppState+ControlAttention.swift:99`), where per-agent `role` is applied.
  An invalid field rejects the whole update with a generic error.
- `graftty context show --json` has no per-agent data.
- Projection to paired Macs and mobile: `WorktreePanes+Projection.swift:74`
  → `AgentSessionInfo`; parents resolved only within the same worktree;
  `initialPrompt` not projected.
- Right column (Mac, iPad; iPhone drawer equivalent): Purpose block, then agent
  cards nested by parent, ask inside each card
  (`2026-11-28-worktree-sidebar-design.md`, `WorkspaceGallery.swift:124`,
  `WorktreePurposeBlock.swift`, `MobileAgentGallery.swift:229`).
- No UI text uses a serif design today, so a serif is free to mean "your words".
- Delegation guidance lives in one file per skill (Claude copies are
  symlinks): `Sources/GrafttyKit/AgentPlugins/codex/plugins/graftty/skills/graftty-team/SKILL.md`
  (template at :113), `.../graftty/SKILL.md`, plus the session-start hook text
  in `Sources/GrafttyKit/Teams/TeamHookRenderer.swift`.

## Approaches

1. **Infer the trigger by time** (the user's last message in the parent before
   launch). Needs no agent cooperation, but picks the wrong message when the
   trigger was earlier, split across messages, a bare "yes, do that", or
   absent (an agent acting on its own role). Rejected: it puts the wrong text
   in the user's style.
2. **The launching agent cites, the host verifies (chosen).** The brief carries
   a `<your-words>` block of verbatim excerpts. The host checks each excerpt
   against stored human inputs and the launching agent's own verified origin,
   and records only what matches. The same block is what carries the words
   down to the child. One mechanism serves both goals; nothing unverified is
   shown as the user's.
3. **Host generates the drift marks with an on-device model.** Rejected for
   now: adds a model judgment the host cannot verify, and duplicates what the
   child can report in its restatement.

The spike proposed that each *parent* mark how its child's brief carries each
point. This design moves that to the *child's* restatement (a back-brief):
the child sees both the user's words and its brief, is the one whose
understanding matters, and is the agent that will act.

## Design

### The `<your-words>` block

A delegation brief may contain one block:

```text
<your-words>
> Pasting a PDF on the phone gives a path that doesn't exist on the Mac.
> Get someone on it, but don't change how Mac paste works.
</your-words>
```

- Each `>` paragraph is one excerpt: a contiguous verbatim span of one human
  message. Several excerpts may come from several messages.
- The block stays in the brief the child receives. The skill tells agents to
  copy it unchanged into any brief they write further down the chain, and to
  add any newer verbatim words from the user.
- Applies to `graftty agent add --prompt-stdin` briefs and to
  `graftty team send` bodies (for steering after launch, case S below).

### Verification (host, at `agent add` and `team send`)

An excerpt is **verified** if, after normalising whitespace and typographic
quotes, it is a substring of either:

- a stored human input (`isFromUser`) in the caller's worktree, or
- any excerpt in the caller agent's own origin, whether it was cited,
  inherited or added later as an amendment (this is how words travel more than
  one hop). Every one of those traces back to a stored human input, so the
  trust rule holds: text in the user's style always came from the user.

The host records, per verified excerpt: the text, the source input ID (or the
inherited excerpt it matched), the input's timestamp, its worktree name and
path, whether the source input was truncated, and the text of the agent
response immediately preceding that input in the same worktree's history, if
any (for replies like "yes, do that"). It also records how the excerpt reached this agent: cited in
its brief, inherited, or amended. Text is copied, so the card survives
eviction, deleted worktrees and other hosts.

Unverified excerpts are not shown in the user's style. The host counts them
and the card says "N excerpts quoted by <agent> could not be matched to your
messages", with the excerpts available in agent style on expansion.
`agent add` never fails because of the block.

### Origin resolution

Only agents with a parent agent (`parent` set at launch) get an origin. An
agent the user started directly, whatever its `launchOrigin`, shows no Origin
block. For agents with a parent, in order:

- **C · Cited.** Verified excerpts from its brief's block.
- **I · Inherited.** No verified excerpts, but its parent agent has an origin:
  the child inherits the parent's origin, labelled "carried from <parent
  worktree>, not quoted by <parent agent>".
- **N · None.** No verified excerpts and nothing to inherit: "No message of yours started this. Started by
  <agent> in <worktree>", with the launching agent's role, and a link that
  opens the parent worktree's history at the launch time.
- **S · Steered later.** When a `graftty team send` from the parent carries a
  `<your-words>` block that verifies, its excerpts are appended to the
  recipient's origin as a dated amendment ("added 3:05 PM"). Amendments show
  under the original excerpts, newest last.

### Lifetime

Origin and chain describe where an agent came from, not one assignment. They
are stored apart from the assignment fields and survive `restartConversation`,
`recoverOngoingConversation` and new assignments, which today overwrite
`launchOrigin` and clear `initialPrompt`. The chain snapshot keeps its own copy
of the brief for that reason. A restatement is kept across a restart too, and
always shows its report time, so an older one reads as older.

### The chain

At launch the host stores, per agent, a chain snapshot: its parent's chain
plus one hop for itself: agent ID, worktree name and path, provider, the
worktree's drawing (or emoji) at launch, and its brief (`initialPrompt`). The
snapshot is copied, not looked up, so it renders for parents in other
repositories, on other hosts, or deleted. A hop whose worktree no longer
resolves is drawn without a link.

### Restatement (new per-agent context group)

```json
{"restatement": {
  "summary": "I'll add an upload channel for staged files. I won't change the paste UI.",
  "points": [
    {"quote": "don't change how Mac paste works", "status": "conflict",
     "note": "My brief says to unify staging for Mac and mobile."}
  ]}}
```

- `summary`: one to three sentences, ≤ 300 characters.
- `points`: up to 8. `quote` must be a verbatim span of one of the agent's
  origin excerpts; `status` is `kept`, `changed`, `dropped` or `conflict`;
  `note` ≤ 160 characters, required unless `kept`.
- Like `role`, it is per agent, accepted from any agent about itself, and
  accepted when the worktree has no context yet (CONTEXT-97 pattern).
- The CLI validates shape and lengths. The host verifies each `quote` against
  that agent's origin; unverified points are dropped and counted.
- Retained with its report time; a later restatement replaces it and the
  previous one is kept in a short history (like `previousRoles`).
- Shown with its time relative to the agent's start ("2 min after start").
  The UI does not claim "before any edits".
- **Failure isolation:** the skill tells agents to send the restatement in its
  own update. The CLI error names the group that failed (today it is generic).

### Re-reading after compaction or resume

`graftty context show --json` gains an `agent` object for the calling agent:
`role`, `origin` (excerpts, amendments, chain labels) and `restatement`. The
child's saved brief (`sessionContext`) already contains the block.

### UI

**Placement (Mac and iPad right column; iPhone context drawer):**

1. **Origin block**, new, above the Purpose block, for the worktree's primary
   agent: the user's excerpts, the breadcrumb, and the restatement line.
2. Purpose block, as today.
3. Agent cards, as today. An agent card whose origin differs from the primary
   agent's shows a one-line "from your words in <worktree> ›" that expands to
   that agent's origin block inside the card.

**The user's words** use three cues together, and agent text never uses any of
them: the top position in the column, the system serif design, and a warm
tint (the Ghostty palette's yellow blended into the inspector background,
contrast-checked for light and dark themes like CONTEXT-53) with a leading
rule. A label above: "You · in <worktree> · <time>". Truncated sources end
with "…" and a "Full message" link to that worktree's history. The agent line
before a reply-style excerpt shows above it in ordinary agent style.

**Breadcrumb:** `you › <drawing> main › <drawing> investigate › here`, one
chip per hop using each worktree's drawing. A chip opens that worktree at the
hop's launch time in its history; hovering shows that hop's brief.

**Restatement line:** "<agent> understood: <summary>" with a count of points
that are not `kept` ("1 conflict"). Activating it lists the points: your quote
in your style, the status mark, the agent's note in agent style. The marks
are labelled as the agent's own report.

**Relay:** "Show the briefs" opens the chain's briefs side by side (columns on
Mac and iPad, a vertical list on iPhone), your excerpts first. Wherever one of
your excerpts appears verbatim inside a brief, it is highlighted in your
tint. Nothing else is highlighted, so a constraint that disappeared is simply
absent from the later columns.

**State with no origin (case N):** a quiet single line in agent style, no
tint, plus the breadcrumb.

### Delegation guidance

- `graftty-team` skill: the delegate template gains the `<your-words>` block,
  with rules: quote, don't paraphrase; copy any block you received unchanged;
  add the user's newer words verbatim; include it in `team send` when you pass
  on new user steering.
- `graftty` skill: send a `restatement` in its own update before starting
  work, quoting the user's words from your brief; mark conflicts honestly.
- Session-start hook (`TeamHookRenderer`) for CLI-launched agents: one line
  pointing at the restatement step.

### Projection

`AgentSessionInfo` gains `origin` and `restatement`, built from the stored
snapshots (not from parent lookups), so paired Macs, iPad and iPhone render
the same block.

## Specs to add (EARS, under CONTEXT; final numbering by the builder)

- When `graftty agent add` or `graftty team send` receives a body with a
  your-words block, the application shall record only excerpts that match a
  stored human input in the caller's worktree or the caller's verified origin.
- When an agent has no verified excerpts and its parent agent has an origin,
  the application shall inherit the parent's origin and label it as carried.
- The application shall copy origin excerpts and the chain snapshot at launch so
  they render after eviction, deletion, or on another host.
- While Context shows an agent's origin, the application shall render verified
  excerpts with the serif design, the warm tint and the top position, and shall
  never render agent text with that treatment.
- If no message of the user's started an agent, then Context shall say so and
  shall not show any other text in the user's style.
- When an agent reports a restatement, the application shall validate its
  shape, retain it per agent, verify each quoted point against that agent's
  origin, and drop unverified points.
- When the context command rejects an update, it shall name the group that
  failed.
- When the user opens the relay, the application shall highlight the user's
  excerpts wherever they appear verbatim in a brief and nothing else.
- Skill-text tests for the block and restatement guidance (TEAM / AGENT).

## Left to the builder

- Normalisation details for matching (whitespace, quotes, case).
- Exact tint values and contrast thresholds.
- Storage layout on `ManagedAgent` and migration of existing records (they
  simply have no origin).
- Whether `team send` amendments need a size cap beyond the excerpt limits.
- How the iPhone relay paginates long briefs.

## Decisions made without the user (to confirm)

- Drift marks come from the child's restatement, not from the parent (changed
  from the spike).
- No origin for agents the user started directly; their timeline has their
  words.
- Inherited and amended excerpts count as verified for the next hop.
- Origin, chain and restatement survive restarts and new assignments.
- No answer hint under asks; "before any edits" is not claimed.

## Question for the user

The spike's mockup indented a worktree's sidebar row under the worktree that
created it. Nothing nests that way today, and with `main` acting as lead,
most rows would sit under `main`. This design leaves the sidebar alone and
puts lineage in the breadcrumb. Should sidebar nesting be part of this build?
