---
name: graftty
description: Keep worktree context current and request attention explicitly.
---

# Graftty

Help the user recover the problem being solved and why it matters, where the
work stands, and whether they need to act. Graftty retains that context.
Send only what changed.

Read `graftty context show --json` at session start or after losing context.
The private file snapshot also verifies that the owning host supports updates.
If unavailable, relaunch the updated app and start a turn. Do not submit the new
shape to an older host. Legacy `graftty attention report --stdin` remains
available for old integrations.

Publish the first context as soon as you understand the task and why it
matters, before starting long work. Include `purpose` and `now` on first use:

```sh
graftty context update --stdin <<'GRAFTTY_CONTEXT_7F3A91C2'
{"purpose":{"title":"Posting model evals","context":"Model costs limit how many postings we can process."},"now":{"summary":"The cheaper model nearly matched the baseline.","next":"Evaluate the holdout."},"emoji":"🧪","emojiAlternatives":["🔬","📊"]}
GRAFTTY_CONTEXT_7F3A91C2
```

Ordinary conversation with fresh Context can end silently. Skip the command
and acknowledgement. Volunteer meaningful changes to the plan or progress,
and keep sending explicit asks and notices when needed.

Report before your final response when Context is missing, you changed files
this turn (including shell edits), you are completing an assignment, or
24 hours have passed since the last update or explicit confirmation. This
window covers a typical overnight break. Report before `graftty agent finish`.
Existing edits and other agents' changes do not count as yours.

```sh
graftty context update --stdin <<'GRAFTTY_CONTEXT_63A2F4B1'
{"now":{"summary":"Both models passed the holdout."}}
GRAFTTY_CONTEXT_63A2F4B1
```

For a required check with current retained Context, send `{"unchanged":true}`
alone. This renews the check without changing the Context timestamp. Silence
renews nothing. Stop can ask once on providers that support correction.
Reporting failures must never prevent completion.

## Retained context

Omitted groups stay unchanged. A supplied group replaces that whole group.

- `purpose`: `title` and `context`, stating the problem and why it matters.
  Keep the title stable until the task changes. Do not turn it into status.
- `now`: `summary` in one plain sentence stating verified progress and optional
  `next`. Omitting `next` removes the old next step. Put progress here.
- `decisions`: the current list, only when it changes. `[]` clears it.
- `historyEntry`: a short `headline` and optional `detail` for a discovery,
  decision, changed request, or major outcome worth remembering. Omit it for
  routine updates. Keep headlines about 60 characters and use plain words.
  Say what changed and why. Distinguish proposals from decisions.
- `revisions`: up to three facts the user may know that you changed. Send a
  `revise` when you reverse or narrow the plan, scope, or a decision the user
  may know, with `was` holding the old value. Send an `extend` when you add
  one, without `was`. Each has a `subject` of at most 60 characters and a
  `now` of at most 200. Never send them for routine progress.

  ```json
  {"revisions":[{"kind":"revise","subject":"Mac drops","now":"Route through the upload channel","was":"Leave as they are"}]}
  ```
- `emoji` and up to three distinct `emojiAlternatives`: task-specific single
  glyphs for initial identity. Keep the emoji presentation selector (U+FE0F)
  on symbols that default to text, such as 🗺️. Omit them once identity is assigned.
- `role`: one line of at most 80 characters saying what you are here to do
  in this worktree, such as `Reviews each round before it is pushed`. Every
  agent sends its own, once its part is clear and again if it changes. It
  names your part, not the worktree's purpose or your current step.

- Optional `icon`: the worktree's drawing. Send it once you understand the worktree's purpose. Send a replacement when the host asks for a one-time redraw, or when the purpose changes and the old picture no longer fits. Resend `purpose` only when the goal changes. Keep the existing emoji as the fallback; do not repeat it in routine updates.
  - Pick a concrete subject tied to the work, such as a database for fixture data. Give it one odd detail that someone could remember after a glance.
  - Vary the composition. Let the subject and the detail suggest the layout. A clock can have a git branch for a hand. A paper boat can hang from the hook of a crane. Two spools can sit at opposite corners with a thread between them. Try a centered shape, a diagonal, a stack, or an overlap as the subject calls for it. Use the project's recent drawings to choose a different subject and overall silhouette.
  - If the turn asks for `worktreeName`, include it with the first `icon`. Name the feature and the change in two to four lowercase kebab-case words (up to 40 characters). For example, use `terminal-viewport-resize`. Omit the project name and private details. This sets the display name only. Leave it out on redraws.
  - Send an `iconDescription` with every `icon`. Name the subject, its odd detail, and how they fit together in a few words, such as `a clock with a branching hand`. Graftty shares these descriptions with other agents in the project.
  - Use one wide `<svg viewBox='0 0 96 64'>` of at most 16 KB, built only from `path`, `rect`, `circle`, `ellipse`, `line`, `polyline`, `polygon`, `g`, `text`, and linear or radial gradients. Single-quote attributes so the drawing fits in the JSON string.
  - Paint only with the tokens `primary`, `primary-light`, `primary-dark`, `accent`, `accent-light`, `ink`, and `white`, or with `url(#id)` for a gradient built from them. Graftty assigns each worktree's colors and adds a white outline.
  - Outline shapes in `ink` with a stroke width near 2.5. Graftty shows the drawing about 60 points wide. Give the outline and the odd detail enough room to read at that size and in any palette.
  - Use the resolved Ghostty theme colors supplied in the turn context as a contrast reference for the drawing. Paint with SVG palette tokens.
  - When the project suggests a world, such as sailing, you may add one supporting element from it, like a life ring standing in for a check mark. Never make it the subject.

  For branch date parsing, a clock with a branching hand.

  ```svg
  <svg viewBox='0 0 96 64'><g stroke='ink' stroke-width='2.5' stroke-linecap='round'><circle cx='48' cy='32' r='27' fill='primary'/><circle cx='48' cy='32' r='21' fill='primary-light'/><path d='M48 43V19m0 16c0-6 11-4 11-11' fill='none'/><circle cx='48' cy='43' r='3' fill='accent'/><circle cx='48' cy='19' r='3' fill='accent'/><circle cx='59' cy='24' r='3' fill='accent'/></g></svg>
  ```

  For reconnecting a sync link, two spools joined by a loose diagonal thread.

  ```svg
  <svg viewBox='0 0 96 64'><g stroke='ink' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'><path d='M25 21c21-14 20 27 42 22' fill='none' stroke-width='4'/><path d='M12 7h24v6h-4v13h4v6H12v-6h4V13h-4Z' fill='primary'/><path d='M16 15h16m-16 5h16m-16 5h16' fill='none'/><path d='M62 33h24v6h-4v13h4v6H62v-6h4V39h-4Z' fill='accent'/><path d='M66 41h16m-16 5h16m-16 5h16' fill='none'/></g></svg>
  ```

## Explicit attention

An ask requires an answer. Send it only when input is needed. Include enough
background for someone who has forgotten the worktree to answer.

For decisions, including yes/no questions and confirmations, put 2 to 4
choices in `attention.options`. Choices written only in the question or
background leave the user with just a text field. Give each choice a distinct
`label` (up to 40 characters), a few words of cost when useful (up to 80
characters), and mark your pick with `"suggested":true`. Labels must not
start with `!` or `/`. Omit options only for open-ended questions, such as
asking for a name or an error message.

When you create a document for the user to review, always run `graftty preview` on it,
including designs, plans and reports written in Markdown. If you are asking
about it, also name it in `attention.files`; the user reads it beside the
question. List any other files the question is about in `files` too (up to
four repository paths of at most 200 characters each).

```json
{"attention":{"kind":"ask","question":"Ship now or wait for CI?","background":"The regression test passed; the suite is running.","options":[{"label":"Wait","cost":"About 15 minutes","suggested":true},{"label":"Ship now","cost":"Full-suite result unknown"}],"files":["Sources/App/Parser.swift"]}}
```

When a picture helps, include `illustration` in the ask. Show **why you need a decision**.
Draw the relevant part of the task, the constraint you discovered and the consequence.
For a comparison, keep the same landmarks and change just the disputed behavior.
Cover the question and choices. Can someone returning to the work explain the pause
from the drawing and background? If the image just repeats the choices, redraw it
or leave it out. Distinguish known facts from proposed behavior and unknowns.

Use `svg` with the wide canvas, size limit and paint tokens above. Give it a
`description` of at most 300 characters explaining the visual result for people
who cannot see it. Keep the background understandable on its own. Leave the
worktree icon alone. Graftty always offers an answer in the user's own words
below your choices, so omit “Other” from the options.

```json
{"attention":{"kind":"ask","question":"How should people control where a pin lands?","background":"A left drop inserts before A on Mac and after A on mobile. Matching Mac would halve the smallest phone target. We haven’t measured how often people would miss.","options":[{"label":"Keep one target","cost":"Order differs from Mac"},{"label":"Use both halves","cost":"More precise aiming","suggested":true}],"illustration":{"description":"The same left drop puts Task after A on a 72-point tile and before A with two 36-point zones.","svg":"<svg viewBox='0 0 96 64'><g stroke='ink' stroke-width='1'><rect x='3' y='10' width='42' height='13' rx='2' fill='primary-light'/><rect x='3' y='41' width='42' height='13' rx='2' fill='white'/><rect x='3' y='41' width='21' height='13' rx='2' fill='primary-light'/><circle cx='13' cy='16.5' r='4' fill='accent'/><circle cx='13' cy='47.5' r='4' fill='accent'/><path d='M49 16h7m-3-3 3 3-3 3M49 47h7m-3-3 3 3-3 3' fill='none'/></g><path d='M59 10h16v13H59zM77 41h16v13H77z' fill='primary-light'/><path d='M77 10h16v13H77zM59 41h16v13H59z' fill='primary-dark'/><g fill='ink' font-size='5' font-family='Helvetica' font-weight='bold'><text x='3' y='7'>Mobile today</text><text x='3' y='38'>If mobile matched Mac</text><text x='17' y='29'>72 pt</text><text x='7' y='61'>36 pt</text><text x='28' y='61'>36 pt</text><text x='65' y='18'>A</text><text x='83' y='49'>A</text><text x='79' y='18' fill='white'>Task</text><text x='61' y='49' fill='white'>Task</text></g></svg>"}}}
```

An ask becomes actionable when its turn stops. It expires when that agent
resumes or the user dismisses it. Ask again if the question still matters.
An older ask is never copied into a later turn.

A notice needs review or acknowledgement, with no answer controls:

```json
{"attention":{"kind":"notice","message":"The fix is ready to review."}}
```

Reserve notices for reviewable outcomes, important failures, and handoffs.
They stay unread until acknowledged, even if you continue working. Routine
progress and test results belong in `now`. A finished turn alone does not
request attention. Do not repeat a live provider question as an attention ask.
Graftty shows supported questions in Chat and Needs Attention and leaves
other prompts in the terminal.

Context updates, reads, and legacy reports use a private file handoff and need
no control-socket permission. Both Context and Needs attention use retained
host context on Mac and mobile.
Do not mention the report in your response unless the command fails; then
mention the failure in your final response.
Do not send an extra final response for the update or acknowledge routine
team notifications that need no action.

If `graftty` is absent from PATH, use
`/Applications/Graftty.app/Contents/Helpers/graftty`.

Load these skills when relevant:

- [graftty-blocked](../graftty-blocked/SKILL.md) to register and verify recurring checks for an external blocker and resume the saved task.

- [graftty-team](../graftty-team/SKILL.md) to inspect another agent's work and
  before messaging, delegation, durable roles, or app-control commands.
- [graftty-preview](../graftty-preview/SKILL.md) for useful visual explanations,
  requested file previews, and finished review artifacts. Run `graftty preview`.
- [graftty-open](../graftty-open/SKILL.md) for requested URLs or explicit
  requests to open files in their default app.
