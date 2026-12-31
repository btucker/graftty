# Chat, next level: design

Date: 2026-12-31. Status: proposed.
Applies to Mac, GrafttyMobile and the web client, with Claude Code, Codex and Antigravity.

## Intent

Chat should be the best place to work with a coding agent. Today it isn't: you
lose the answer in a wall of similar text, content is missing, and some
questions can only be answered in the terminal.

The goal is that **you never have to open the terminal to understand or answer
an agent**. The terminal stays live for people who prefer it.

## What we found

An agent used Chat in an isolated copy of Graftty 0.10.5 with real sessions of
Claude Code 2.1.358, Codex 0.180.0 and Antigravity 1.6.6. We also counted
content types in 64 recent Claude transcripts from this project.
iPhone and web Chat were not driven in this trial.

### You have to go to the terminal

| Gap | Evidence |
|---|---|
| Plans can't be read or approved | Claude's plan request shows the word `ExitPlanMode` and "Answer in Terminal". The terminal shows the full plan and three answers |
| New agents can start with no Chat | Claude and Antigravity stop at "Do you trust this folder?". There is no Chat switch, and the agent card says "Nothing reported yet" |
| A blocked Codex agent looks idle | While Codex waited for approval, its worktree sat under Recent, not Needs you. This happened on each approval |
| Claude slash commands are refused | "Slash commands and shell mode aren't supported from Chat." |
| A named Claude session refuses every message | Claude draws the name in the input box border, and Graftty then can't find the box. The error says "The agent could not be reached" |

### Content is missing or damaged

| Gap | Evidence |
|---|---|
| Table cells are cut off with "…" | Happens even when there is empty space beside the column. The terminal wraps them |
| Mermaid diagrams appear as source, images as captions | 518 image results were dropped across the 64 transcripts |
| Long output is cut | 26% of tool results exceed the 8,000-character limit |
| File edits are often invisible | Agents changed files through shell commands. At least 21% of commands appear to write files, against 7 uses of Claude's edit tools. Antigravity edits show only "Changed files" |
| Tool rows say too little | "Skill" with no name, "Asked a question" with neither question nor answer |
| Subagent work is hidden | Only the start and finish appear |

### You get lost in text

| Gap | Evidence |
|---|---|
| Narration and answers look the same | 76% of agent messages are short progress notes, in the same bubble as the answer |
| Summaries alarm without informing | "Read 2 files, used 1 tool, 3 commands failed" described a normal test-fixing turn |
| Commands are shown raw | 96% of commands exceed 100 characters. 68% come with a readable description that Chat ignores |
| The same thing appears twice | A file edited twice gets two cards plus a line in the log. The side card repeats the conversation |
| Graftty's own housekeeping shows up | Launch instructions appear as your message. `graftty context update` appears as a failed command, an empty "Work details" row, and an approval full of JSON |

### It isn't smooth

| Gap | Evidence |
|---|---|
| Claude's answers land all at once | "Working…" for 6 s, then 668 pt of text in one jump. Codex grew line by line |
| Updates freeze long chats | A 720-item session, of which Chat loads the latest 400: 8 stalls over 100 ms (longest 125 ms) in a 14 s turn |
| Older history is missing | Chat loads only the latest 400 items. Our longest session had 1,167 |
| Interrupted text looks finished | A message sent mid-sentence left Codex's abandoned fragment with no mark |

Scrolling and typing were fine in that session, and a sent message appeared in
0.6 s. The work should go into how updates arrive, not into scrolling.

### Harness integration

The connection routes are right. We use a small part of what they offer.

| Harness | Available and unused |
|---|---|
| Codex | Graftty handles 10 of 88 notification types. Unused: whether a message is narration or the final answer, live plan, turn diff, live command output, durations, tool arguments and results, model, settings, token usage |
| Claude | A `MessageDisplay` hook that sends text line by line while the terminal stays live. Hooks for tasks, subagents and compaction. Status line data for model, effort, context and limits. "Always allow" rules in permission answers |
| Antigravity | Results for most tools, thinking, and requests for commands, files and plans |

The Claude hook is documented and present in the installed version. We have not
run it yet.

## Goals

1. Everything an agent shows or asks is visible and answerable in Chat.
2. You can find the request, the result and the changed files of any turn at a glance.
3. Text arrives steadily and the page never jumps.
4. A harness update can't silently remove content.

## Non-goals

- Replacing the terminal, or running agents without it.
- A code editor inside Chat.
- Cloud agents, beyond sharing the new layout.
- Restyling the sidebar.

## Anti-goals

- Hiding a real answer to make the page shorter.
- Dropping something because we don't recognise it.
- Claiming a message was delivered when we don't know.

## Approaches

| Approach | Trade-off |
|---|---|
| A. Fix the gaps one at a time in today's layout | Quickest relief. Narration and answers still look alike, and each harness update can break something new |
| **B. Give Chat a richer shared model, then a layout built on turns (recommended)** | Fixes the causes on all three clients. Changes the wire format, so older clients need a fallback |
| C. Run agents without a terminal and make Chat the only interface | Most complete data. Chat and terminal can't both be live, and switching loses background work. Already rejected for Claude in the 2026-12-07 design |

B keeps the current connections. It starts with the fixes from A that matter most.

## Design

### 1. A turn has four parts

```
                              ┌──────────────────────┐
                              │ Add nextLow          │   request
                              └──────────────────────┘
▸ Worked for 38s · 5 steps · tests pass                  log
nextLow is in and follows the approved plan. All 7       answer
tests pass on Node 22...
─────────────────────────────────────────────────
src/tides.js                                 +9 −9       changed files
test/tides.test.js                           +5 −1
```

- **Request.** Your words only, in a bubble. Launch instructions become a small
  "Started by Graftty" line you can open.
- **Log.** One line for the whole turn. Open it to see narration and steps in order.
- **Answer.** Full width with no bubble, so it is the most prominent thing in the turn.
- **Changed files.** Each file once, with total lines changed. Opens the diff.

While the agent works, the log line shows the current step and elapsed time, with
the latest narration below it. When the turn ends, the line settles in place.

**What counts as the answer.** For Codex, use its own label. For the others:

- Text after the last step is the answer.
- Earlier text also stays in the main flow if it is over 400 characters or
  contains a heading, list, table or code block.
- Other earlier text goes in the log.
- Text just before a question or plan stays beside it.
- Graftty housekeeping doesn't count as a step.

We tested this on 698 real Claude turns. Hiding everything before the last step
would bury a long answer in 15% of them. This rule keeps those and still moves
60% of messages into the log.

**Steps.** Use the agent's description of a command when there is one, and the
command itself otherwise. Remove shell wrappers such as `/bin/zsh -lc`. Show
duration and result on the right. A failed step is marked in the log. The turn
line mentions failure only if the turn ended with it unresolved: the last run of
that command failed, or the turn itself failed. Pass or fail comes only from a
recorded exit status. A step with no recorded ending says so.

### 2. Every request can be answered in Chat

| Request | What Chat shows |
|---|---|
| Plan | The full plan, with the choices that harness offers and "Ask for changes…" |
| Command | The reason first, then the command, then Approve, Always allow (naming the exact rule) and Decline |
| File change | The diff |
| Question | Options and previews, as today. Afterwards, the question and your answer stay in the turn |
| Anything else | The live terminal panel below |

"Always allow" lasts for the current session, as it already does for Codex and
Antigravity. Chat doesn't write permanent permission rules, so a phone or browser
can't loosen the Mac's settings for good. *(Our call.)*

You can keep drafting while a request is open.

A request received through any Chat connection also puts the worktree in Needs
you. For Codex, use the app-server's approval request. The earlier hook can fire
before Codex has decided whether to ask, which is why Graftty ignores it today.
This must work when nobody has opened Chat, so Graftty listens for requests from
every running Codex agent, not just the ones on screen. *(Our call.)*

### 3. The live terminal panel

When an agent shows something Chat can't draw, Chat shows that part of the
terminal inside the conversation and sends it your keys. This covers trust
questions, sign-in, interactive slash commands and dialogs added by future
versions.

- Chat is available as soon as an agent starts, before its session connects.
- The panel opens when the connection reports an unknown request, or when the
  agent is waiting and no request has arrived.
- It uses the same terminal session. It never starts a second one.
- It doesn't take control of the terminal or resize it. Chat already sends keys
  to Claude without taking control, and the panel uses that route. It shows the
  screen at its current size and scrolls sideways on a phone. If two people type,
  keys arrive in order, as they do today. *(Our call.)*
- "Open full terminal" is always there.
- On iPhone the panel has arrow, Return and Escape keys.

### 4. Content is drawn, not described

- Table cells wrap. A table scrolls sideways only when its columns can't fit at a
  readable width.
- Mermaid diagrams are drawn, with the source one click away. If drawing fails,
  show the source.
- Images from tools, replies and your own messages appear inline and open larger.
- File paths and `file:line` references open Graftty's preview.
- Output shows its last lines, with the full text loaded on request.
- Changed files come from Git, so shell edits count. Graftty compares the
  worktree at the start and end of the turn, using a temporary index so your
  staged changes are untouched. If other agents or people are editing the same
  worktree, the heading reads "Changed during this turn". Totals and diffs are
  kept with the session and removed with it. A turn with no starting snapshot,
  such as one from before this feature, lists the files its edit tools reported.
  *(Our call.)*
- Scrolling to the top loads older turns.
- Subagents appear as one step with their own nested log.

Remote images are not loaded automatically, and diagrams can't run scripts or
reach the network.

### 5. Smooth arrival

- **Claude streams.** Use `MessageDisplay` for live text. The transcript stays
  the source of truth and replaces the live text when it arrives. The hook must
  hand off and return at once, because Claude waits for it before drawing.
- **Only the active turn is laid out again.** Finished turns keep their measured size.
- **The page follows only when you are at the latest message.** Otherwise your
  place holds and a "New messages" button appears.
- **Your message appears immediately**, then shows sending, queued, delivered or
  not confirmed.
- **Interrupted text is marked** "Interrupted".

| Measure | Now | Target |
|---|---|---|
| First Claude text after it appears in the terminal | Whole message at the end | Under 300 ms |
| Longest stall during a turn, 400 items loaded | 125 ms | Under 50 ms |
| Your message on screen | 0.6 s | Under 100 ms |
| Movement of the line you're reading when not following | Not measured | 0 pt |

Measure on the same Mac with accessibility inspection off. It inflated our first
readings about fourfold.

### Motion is part of the design

The approved feel of the prototype comes from its motion, so the build is not
finished without it. One rule explains all of it: **something that is still
there moves to its new place, and only what is new appears.** Nothing is swapped
out and redrawn, because then people have to find their place again.

| When | What moves | How |
|---|---|---|
| You pick an answer or a key moment | Boxes that stay slide to their new positions | 200 ms, ease-out |
| | New lines draw themselves from start to end | 170 ms, after 70 ms |
| | Other new parts fade in | 140 ms, after 80 ms |
| | Parts that leave fade out | 80 ms |
| You jump to a moment or a source | The conversation glides there, then the passage is marked, and the mark fades | 200 ms, mark fades over 200 ms |
| An agent has something to show | The picture slides in beside the conversation, and the row of moments drops in | 200 ms, from 48 pt and 16 pt away |
| The question folds or opens | It moves and fades between one line and the full question | 200 ms |
| An agent changes group in the list | Its row slides to the new group | 200 ms |
| A steps line or switch changes | Its arrow or highlight turns or shades | 150 ms |

- **Input always wins.** A new choice starts from where things are on screen, never
  after the last movement ends. Scrolling by hand stops a glide at once.
- **The conversation stays still while someone reads it.** Motion there happens
  only when the person asks to go somewhere.
- **Streaming text grows without a jump.** It is not animated word by word.
- **Motion never delays an action.** Controls respond on the first frame.
- **Reduce Motion** removes movement and drawing. Marks and states stay.
- **Mac, iPhone and web share these timings.** On iPhone, swiping between moments
  follows the finger and can be reversed midway.

These are the prototype's values. Changing one is a design change, tried side by
side with the prototype. Pictures therefore need a stable identity for each part,
so the app can tell what stayed. A picture delivered as a flat image can only fade.

| Measure | Target |
|---|---|
| Frames missed during any movement above, 400 items loaded, an agent streaming | None longer than two frames |
| Time from input to the first moved frame | Under 50 ms |
| Movement interrupted by a new choice | Continues from its current position, with no jump |

### 6. Know and change the session

A slim line above the composer shows permission mode, model, effort and context
used. Usage limits appear when they are close. Values the harness doesn't report
are left out.

Codex settings change from this line. For Claude and Antigravity, selecting a
value opens their own picker in the live terminal panel.

Slash commands work for all three. Claude's list combines built-in commands,
project and user commands, and skills. A command that opens a dialog shows it in
the panel. Shell mode (`!`) stays unavailable at first, because it runs commands
without approval.

### 7. A contract with each harness

Each connection translates its events into one shared set: turn, message, step,
request, changed files, plan and session settings. For every event type it knows,
it declares *shown*, *deliberately hidden* (with a reason) or *not supported*.

- An unknown event becomes a visible "Something Chat can't show yet" step that
  opens the terminal at that point. It is counted in local diagnostics by type
  only, never with content.
- Recorded sessions for each supported version are replayed in tests. The Codex
  list is checked against the schema its CLI generates.
- A new CLI version triggers the replay before Graftty lists it as supported.
- When sending fails, say why: "Claude has a dialog open", not "could not be reached".

New optional fields are safe for older clients. New kinds of event, item, request
or answer are not: today's native client closes the connection when it can't read
one. The host sends those only to clients that say they support them, through the
existing `AgentChatFeatures`. Other clients get today's layout.

The host works out turns, answers and logs once and sends the result, because the
web client can't share Swift code.

### 8. Fit with the phone design sprint

The phone sprint already has a turn model, a worktree recap, message delivery
states and an agreed composer. This design adopts the recap, delivery states and
composer. The recap stays the phone's opening view and is optional on Mac.

The turn layouts differ:

| | Phone sprint | This design |
|---|---|---|
| Position of the log | End of the turn | Above the answer |
| Short progress notes | Stay in the conversation | Move into the log |
| Step names | Kind of step only | The agent's own description |

**Open decision for the user.** We recommend this design's layout on every device,
so a turn reads the same everywhere. The phone gains most, because it has the
least room for narration. The cost is reworking the sprint's unfinished turn view.

## Delivery

Each stage ships on its own.

1. **Nothing sends you to the terminal.** Plans, Codex in Needs you, the live
   terminal panel, wrapped tables, clear send errors, housekeeping hidden.
2. **Turns.** Shared model, answer and log, readable steps, changed files.
3. **Smooth.** Claude streaming, layout of the active turn only, delivery states.
4. **Complete content.** Diagrams, images, file links, full output, older history,
   subagents.
5. **Session controls.** Settings line, Claude slash commands, always allow.

The harness contract starts in stage 1 and grows with each stage.

### Check first

Two short experiments before stage 1 and stage 3:

- Can Claude's permission hook approve a plan, choose the next mode and return
  feedback? The documentation doesn't say. If not, show the plan in Chat and
  answer through the live terminal panel.
- Does `MessageDisplay` stay fast enough not to slow Claude's terminal? If not,
  show the current paragraph from the terminal screen as a preview.

## How we'll know it worked

- Repeat this trial's script with all three harnesses. No step needs the full terminal.
- Everything in the terminal's version of a turn is in Chat or its log.
- The targets in section 5 hold with 400 items loaded, and again after loading older history.
- Shown a finished turn, a person can say within five seconds what was asked,
  what happened and which files changed.
- Repeat on a physical iPhone and in the web client.

## Left to the builder

Names and wire format of the new types, the diagram renderer,
spec numbers, and how measured turn sizes are stored.
