# Worktree sidebar: purpose, requests and agent conversation cards

Date: 2026-11-28
Builds on: `2026-11-23-multi-agent-gallery-design.md` (the stage and gallery, PR #905)

## Why

The stage and gallery gave every agent a tile and a scroll rail. The Context
panel was designed before that, around one merged message timeline. It now
shares a narrow column with the gallery, where the timeline is unreadable, and
the rails already do the timeline's job of finding a message and jumping to it.

The user wants the sidebar to answer three questions and nothing else:

1. What is this worktree trying to accomplish, and how has that changed?
2. Does an agent need me? If so, what does it need, with enough background to
   give a good answer?
3. Which agents are here, what is each one's role, and which is driving which?

## Goals

- One sidebar column answers the three questions without opening anything.
- Nothing is shown twice. An agent appears once, as its card.
- A request is read and answered next to the agent that asked.
- "Who drives whom" is visible at a glance, from structure and colour, without
  reading.
- Pushes are landmarks: from any agent's card or terminal rail the user can
  jump to what was happening at each push.

## Non-goals

- A merged, cross-agent message timeline. It is removed.
- A live picture of off-stage terminals. The miniature is removed.
- Showing every forge status change. Only pushes, PR opened, PR merged and PR
  closed are marked.
- Backfilling pushes that happened before this ships.

## Anti-goals

- A second list of agents anywhere in the column.
- Worktree-level facts (the purpose) drawn on one agent's rail or card.
- Text on a card that changes every few seconds.
- More saturated colours than the rail has today. Forge marks are neutral.

## Constraints

- Applies to Mac, iPad and iPhone, local and remote worktrees. The rail and
  the gallery tile are shared code in `GrafttyCommandUI`.
- The rail belongs to one agent. It holds only what is in that agent's own
  conversation, plus worktree landmarks (pushes) placed by time.
- Mark colours stay as they are in `ScrollbackMapPalette`: orange for the
  user's input, blue for the agent's own replies, purple for messages from
  other agents.
- Requirements follow the repository's `@spec` and EARS conventions; `SPECS.md`
  is regenerated, never edited.

## Approaches considered

**A. Brief under the gallery.** Keep the gallery; replace the timeline with
three sections below it (purpose, requests, agent tree). Smallest change, but
every agent appears twice.

**B. The gallery is the agent list (chosen).** One column. Purpose on top,
agent cards below it nested by who started whom, requests on the asking
agent's card. Nothing is duplicated and a request sits beside its agent.
Largest build.

**C. The worktree's story.** Requests on top, then one chapter per goal naming
the agents involved. Best at history, weakest at who drives whom, and most
dependent on agents writing good summaries.

Within B, three treatments of the card were considered: the terminal miniature
with a thin rail (today), the miniature dimmed as a backdrop behind text, and
the rail's map filling the card as miniature lines of text. The user chose the
last: the miniature is only texture at tile size, while every line of the map
means something.

## Design

### The column

Top to bottom:

1. **Purpose block** (worktree level).
2. **Agent cards**, nested by who started whom.
3. **Finished agents**, collapsed as today (LAYOUT-2.262).
4. **Add agent** tile, as today.

There is no separate Context panel, no Context toggle, and no height split
between gallery and Context. The column's width control stays.

### Purpose block

- The current purpose title, and its one-line "why".
- Below it, the purpose's evolution: one line per recorded purpose change, with
  its date, oldest first, the current one emphasised. When there are more than
  three, the older ones collapse behind a count.
- Agent-written history entries (CONTEXT-23) are not shown here. They were
  timeline content and go with the timeline.
- The block has no marks on any rail and no jump into a terminal.
- Purpose changes and agent-written history entries are stored alike today.
  From this change on, a purpose change is recorded as its own kind. Entries
  recorded earlier cannot be told apart, so an existing worktree shows its
  current purpose and gains evolution lines only from then on.
- Under the title, one line shows the agent-reported "now" summary. The
  decisions list and the status section are not shown in this column; agents
  keep reporting them and the left sidebar keeps using them.

### Agent card

A card replaces the gallery tile. It has no miniature and no separate rail
strip.

- **Text, at the top:** provider icon and state dot, the agent's name, its
  state in a word (working, asking you, idle, finished), and one line for its
  role.
- **Background:** the conversation map (next section), under a scrim that
  keeps the text legible.
- **Nesting:** a card sits indented under the card of the agent that started
  it (`parentManagedAgentID`). Top-level cards carry a small label naming what
  started them when that is known (the user, or an agent in another worktree).
- **Order:** dragging reorders a card among its siblings, and its children move
  with it. A card cannot be dragged out from under its parent. A running agent
  whose parent has finished shows at the top level, labelled with the parent's
  name.
- **Chat / Terminal switch:** a small two-part toggle (terminal, chat) at the
  card's top trailing corner, shown only when the agent offers Chat. It sets
  which view that agent's stage pane shows. This is the switch's only home on
  Mac and iPad: the Mac's floating switch and the iPad's pane header row are
  removed. On iPhone, where the card is not visible while an agent is on
  stage, the toggle sits in the bar that carries the agent's name.
- **On stage:** the staged agent's card keeps today's emphasised border.
- **Finished agent:** a compact card with name, "finished" and its role or
  result line; no map.

### Conversation map

The card's background is the map of that agent's scrollback, the same data the
rail uses today, drawn wide.

- Each located message is a block of miniature text lines at its place in the
  scrollback: a short prompt is a line or two, a long reply a ragged block. Line
  count follows the message's length; lines have a ragged right edge and a
  shorter last line so the block reads as text.
- Colours: orange for the user's input, blue for the agent's replies, purple
  for messages from other agents. Blue is drawn fainter than orange and purple,
  since replies are the bulk of the page.
- An outlined band marks the rows the terminal is showing.
- The map reads rows from the same source as today's tile rail. A card whose
  agent has no located rows (for example one beyond the phone's retained
  terminals) shows its text and no map.
- The map uses the tile rail's existing scale, which spreads recent history
  and packs old history. Old blocks therefore thin to single lines near the top,
  under the card's text.
- The colour mix is the answer to "who drives this agent": mostly orange means
  the user, mostly purple means another agent.

**Pointer (Mac, iPad with pointer):**

- Hovering a block outlines it and shows the message beside the card, as the
  rail's preview does today, naming the sender for a purple block.
- Clicking a block puts the agent on stage and scrolls its terminal to that
  message.
- Clicking anywhere else on the card puts the agent on stage.
- Dragging a card still reorders it. There is no drag-to-scrub on a card; the
  stage's rail keeps it.

**Touch (iPhone, iPad):**

- A tap puts the agent on stage.
- A long press on the card starts the same scrub the rail has today
  (CONTEXT-35): previews follow the finger, and release jumps to the previewed
  message.

### Requests

- A request is already attributed to the pane that raised it
  (`questionPaneID`); that pane's agent is the asking agent. The role field
  uses the same attribution.
- A pending request (an ask) opens at the bottom of the asking agent's card:
  the question, its background, its options with their costs, and the suggested
  option marked. Answering works as the ask card does today.
- The card's state reads "asking you" and it sorts no differently; the user
  finds it by the ask colour.
- A notice (no answer needed) shows as one line on the agent's card with a
  dismiss control.
- The stage's existing question bar and asking chip are unchanged.

### Forge marks

- Graftty records a forge event for a worktree when its PR is opened, when the
  PR's head commit changes (a push), and when the PR is merged or closed. Each
  event keeps its kind, time, short commit, and the latest CI result for that
  commit.
- Every agent's map in that worktree, on its card and on its stage rail, draws
  each event as a thin neutral line across the full width with a small label
  such as `↑ 214ef76 ✓`. A failed CI result tints that line red; no other
  forge colour is used.
- An event is placed by time: between the agent's nearest located messages
  before and after it, in proportion to the time elapsed. Jumping goes to that
  row.
- Hovering (or scrubbing over) a forge line previews the PR title, the commit
  and the CI result. Clicking it jumps as a message does.
- An agent that started after an event does not show it.
- Events are recorded wherever that worktree's PR status is already polled, so
  a remote worktree's events come from its host. The event's time is when the
  change was detected, which can trail the push by up to a polling interval.
  The CI result stored on the latest event for a commit updates as checks
  finish.

### Stage rail

The rail on an open terminal keeps its form (a strip on the terminal's edge,
linear scale, drag to scrub). It gains the forge lines described above. It is
otherwise unchanged.

### Role

- An agent reports its role as one short line through
  `graftty context update` (a new optional `role` field, attributed to the
  reporting agent). The Graftty skill tells agents to send it once their part
  is clear and again if it changes.
- Until an agent reports one, a CLI-launched agent shows the first sentence of
  its launch prompt, and any other agent shows no role line.
- Role changes are retained with their times. Clicking the role line shows the
  earlier roles.

### iPhone and iPad

- iPad uses the same sidebar column as the Mac. The rest of the iPad
  workspace is brought in line with the Mac too; see "iPad matches the Mac".
- On iPhone, the gallery screen is the sidebar: the purpose block at the top,
  then the cards in the existing two-size grid. Cards drop the live terminal
  preview for the conversation map, like the Mac.
- The grid cannot indent, so a nested card follows its parent in order and
  carries a small label naming the parent.
- Paired devices need the new card data: the parent agent, the "started by"
  label and the role are added to the agent record sent to them. Only the
  derived role line is sent, never the launch prompt.
- The mobile Context drawer, its edge swipe and the Context buttons
  (CONTEXT-5, -6, -10, -11) are removed. The gallery is reached from the
  agent's name, as today.

### iPad matches the Mac

The iPad workspace has drifted from the Mac's: it has its own header, its own
control placement and its own spacing. The rule from here on is that an iPad
in a regular-width layout shows the Mac's workspace, and differs only where
touch or the system requires it.

Differences to remove, from the 2026-11-28 build:

- **Header.** The iPad header is taller than the Mac's, sits over a blurred
  copy of the worktree drawing, and leaves an empty band above the terminal.
  It becomes the Mac's header: same height, same plain background, the stage
  starting directly below it.
- **One header edge.** On the iPad the header ends lower over the terminal
  than over the sidebar column, so the two start at different heights. The
  header is one bar across both, and the stage and the sidebar column start
  on the same line below it, as on the Mac.
- **Title line.** The iPad packs host, PR number, ahead/behind counts and the
  purpose into one truncated subtitle. It shows what the Mac's header shows,
  as the Mac lays it out (worktree name, PR status chip). The purpose moves
  to the sidebar's purpose block.
- **Controls.** The iPad's floating button group (add, list, document,
  terminal, more) overlaps the worktree drawing and the top of the sidebar
  column. Controls sit where the Mac's do, inside the header's bounds, and
  the buttons this design makes redundant (Context) go.
- **Sidebar column header.** The extra panel-toggle button beside "Agents"
  goes; the column is shown and hidden from the header, as on the Mac.
- **Request banner.** A pending request is no longer a banner across the top
  of the terminal on a split-free stage; it lives on the asking agent's card,
  with the Mac's stage treatment for the staged agent.
- **Lone pane.** The iPad stage keeps a 44-point pane header row for the
  Chat / Terminal switch even when the pane is alone, and even when its agent
  offers no Chat view. That row is the empty band above the terminal and the
  reason the stage starts lower than the sidebar column. A lone stage pane
  has no header row on either platform, and the switch moves to the agent's
  card (see "Agent card"). A split stage keeps its slim per-pane name header.

Differences that stay because touch needs them: the Take Control button, the
keyboard and its control bar, larger touch targets, and the system status bar.

The plan starts this part with a side-by-side audit of each iPad workspace
state against the Mac (lone pane, split stage, asking agent, empty worktree,
remote worktree), since the list above comes from one screenshot.

### What is removed

- The Context panel and its timeline on Mac and mobile, with their
  requirements (the timeline's display, folding, merging, follow-scroll and
  click-to-jump specs).
- The gallery miniature and its requirements (LAYOUT-2.259, -2.263, -2.267,
  -2.268), and the tile's separate rail strip.
- The history data stays: the map reads it. Only its timeline presentation
  goes.

## Prerequisite fixes

These are existing bugs the new design depends on:

1. **Marks missing after a restart.** After the app restarts, a terminal's map
   locates only its most recent messages, so marks bunch at the bottom. The
   host's scrollback holds the older messages. Root cause is unconfirmed; the
   suspicion is that the Mac terminal holds only the history it has reloaded.
   The map must show the whole conversation without the user scrolling back.
2. **Generated startup prompt counted as user input.** The launch prompt
   Graftty generates appears as a message from "You". It must not draw as an
   orange block (CONTEXT-16).

3. **Chat / Terminal switch on iPad.** The user reports the switch does not
   appear to work on iPad. Unverified. It is checked, and fixed if broken,
   when the switch moves to the agent's card.

## Left to the builder

- The exact line pitch, scrim and opacity of the map, tuned so card text stays
  legible in light and dark themes.
- How a block's line count is derived from the message (its row span when
  known, otherwise its length).
- How many forge events are retained per worktree and where they persist, so
  long as they survive restarts and reach paired devices.
- Order of work, and whether prerequisite fix 1 ships first on its own.

## Decisions made without the user (to confirm)

- Forge lines are placed by time on every agent, including the one that
  pushed. The push's own text is not searched for.
- Agent-written history entries disappear from the UI along with the timeline.
- Finished agents keep today's collapsed section instead of nesting under
  their parent.
- On touch, a long press starts scrubbing; a plain tap only stages.
- The role fallback is the first sentence of the launch prompt.
- Forge events include "PR closed" as well as opened, pushed and merged.
- Reordering works among siblings only, and children move with their parent.
- Existing worktrees get purpose-evolution lines only from this change on.
- On iPhone, nesting is shown by order and a parent label, not by indent.
- The iPad rule is "the Mac's workspace unless touch requires otherwise", and
  the differences listed under "iPad matches the Mac" are my reading of one
  screenshot.
- A top-level agent started from another worktree is labelled with the
  worktree's recorded origin.
