# A new Chat: design

Date: 2026-12-31. Status: approved by the user on 2026-12-31. The plan is
`docs/superpowers/plans/2026-12-31-new-chat.md`.

## Intent

Chat should be the best place in the world to work with a coding agent. Today you lose
the answer in similar-looking text, content is missing, pages stall, and some things can
only be done in the terminal.

The new Chat rests on one promise: **you always know where things stand, and you can act
without hunting or typing.**

It is built from scratch where today's design is the cause: the conversation model, the
screen and Claude's connection. Parts that work are kept.

## What we learned

From an audit of today's Chat, 417 of the user's own messages over 14 days, 344 main
agent sessions, the source of T3 Code, and a survey of competing products.

| Finding | Consequence |
|---|---|
| About a quarter of Claude's turns began with a message marked as the user's. The rest came from finished tasks, other agents and hooks | Organise by the user's request, not by the agent's turn |
| In a sample of 40 finished turns, about half ended in a progress report with work still running | "Replied" and "done" are different states |
| In 126 of 675 finished Codex turns a stop hook replaced or blanked the last message. T3 Code's users report answers hidden by folding | Never decide what to hide from position alone |
| 45% of first messages after 10 minutes away approve, answer or ask to ship. The median is 7 words | Those need no typing, with free text beside them |
| A median of 5 agents are active at once, and 43% of consecutive messages go to a different agent | Moving between agents is a main action |
| 28% of messages are sent while the agent works, and most extend the previous one | Follow-ups join the request |
| The user was lost when a term, the problem or a link was missing. Answer length did not matter | Questions carry their background. Links and previews have a fixed home |
| Agents attached a picture to none of 103 questions | The screen must be good without one |
| The most repeated complaints about competitors: dead remote links, stolen scroll position, lost messages and questions | These are release tests, not polish |

Two experiments ran on 2026-12-31 with Claude Code 2.1.358.
- A helper inside a private zmx pane drove Claude directly. Approval, question, plan,
  mid-task message, stop, reconnect after the client died, and a round trip to Claude's
  terminal all worked. The terminal was ready in 1.2 s.
- With Graftty's plugin on, direct Claude still registered its session, opened its peer
  socket, reported busy and waiting, and ran the plugin's hooks. Effort, model, context
  use and file rewind worked. A permission request went to both the plugin and the host.

## Goals

1. Everything an agent shows or asks is visible and answerable in Chat.
2. Coming back, you see in seconds what happened, what it needs and what is still running.
3. No message, question or answer is lost or misreported.
4. The page never moves while you read, and it stays smooth at the sizes below.
5. It looks and moves like the approved mockup.

## Non-goals for the first version

- Undo of a whole request. It follows directly, with its own design.
- The helper on Linux hosts and in dev containers. Those agents keep today's behaviour
  until a later project, so today's connections stay in the code for them.
- A code editor in Chat, and restyling the sidebar.

## Anti-goals

- Hiding something important to look tidy, or dropping something we don't recognise.
- Claiming delivered, done or unchanged without knowing it.
- An agent being able to answer its own permission request.
- Losing work in a switch without having said so first.

## Approaches

| Approach | Trade-off |
|---|---|
| A. Improve today's Chat | Soonest relief, but keeps the flat list that makes it hard to follow |
| B. New core beside today's Chat, same connections | Fixes the reading problem. Claude would still be typed into and read through its terminal |
| **C. New Chat, with Claude run directly (chosen by the user)** | Live text, steps, requests and controls straight from Claude. Claude's terminal becomes a switch that takes about a second and stops its background work |

For Codex and Antigravity, Chat and terminal share one live session today, so those
connections stay and only their thin readers are rewritten. `agy acp` was considered for
Antigravity. We found no evidence that it can share a session with a live terminal.

## The mockup is the standard

The approved clickable mockups, one for Mac and one for iPhone, decide how the new Chat
looks and behaves. They live outside Git because they contain real session text. Each
screen is compared with them side by side before it merges, and a difference is either
fixed or shown to the user.

The files are `mac-next` and `phone-next` in this worktree's `.design-sprint/chat-canvas`.
Their Try menu opens every state. Where this document and a mockup disagree, the mockup wins on looks, motion and
handling, and this document wins on what is shown, what folds and what is safe.

The mockup drew one decision with hand-made content. This design adds what it left open:
ordinary work, many requests, long sessions and missing content.

## The screen

**Mac**

```
┌──────────┬────────────────────────────────────────────────────┐
│ sidebar  │ flaky-test  Claude                Chat | Terminal  │
│ as today ├────────────────────────────────────────────────────┤
│          │ ‹ 10:14 You asked │ 10:20 PR opened │ Now        › │ key moments
│          ├──────────────────────────┬─────────────────────────┤
│          │ You  Fix the flaky test  │ The side panel          │
│          │ ▸ 31 steps · 2 files     │ picture, plan, diff,    │
│          │ Fixed. The tests now…    │ file, preview or page   │
│          │ [2 files +18 −6] [PR ✓]  │                         │
│          │ ── New since you left ── │                         │
│          │ Full test suite passed.  │                         │
│          │ ┌ Merge PR #1260? ─────┐ │                         │
│          │ │ ○ Merge  ○ Not yet   │ │                         │
│          │ └──────────────────────┘ │                         │
│          │ Message…                 │                         │
│          │ Opus · High · Ask · 62%  │                         │
└──────────┴──────────────────────────┴─────────────────────────┘
```

**iPhone** has the same conversation. The question sits in a sheet over it, and dragging
the sheet up unfolds the panel's content above the choices. Other panel content opens as
a sheet. Key moments are listed under Context.

The iPhone sheet stops at four heights: only its title, low (at most two thirds of the
space under the header), full, and typing. Reading back more than 60 pt drops it to its
title. While typing, the picked choice moves into the message box as a chip.

**Width decides the arrangement, not the device.** With room for a 380 pt conversation
and a 480 pt panel they sit side by side. Otherwise the iPhone arrangement is used, also
in split panes, small Mac windows and narrow iPads. On the Mac, at least a third of the
column's height stays conversation while a question is open. With nothing to show, the conversation has the whole width.

**Colour** comes from the Ghostty theme, adjusted for contrast. Each colour has one job:

| Role | Meaning | Theme source | In the mockup |
|---|---|---|---|
| Yellow | Needs you. Nothing else is outlined in it | palette 3 | `#f0c674` |
| Blue | Your words, your pick, the main action, and "planned" | palette 4 | `#81a2be` |
| Red | Failed or blocked | palette 1 | `#e06c75` |
| Quiet, dim | Steps, times, sources | foreground over background | `#babbbe`, `#787c83` |
| Sunk, raised, selected | Surfaces | background, darker or lighter | `#1d2129`, `#3c4047`, `#575a61` |

Diffs are the exception: added lines use the theme's green and removed lines its red, with
+ and − beside them, and wrapped lines are indented.

In a picture, solid white works today and dashed blue is not built. Words say so too.

**Type and space**, in points, shared by everyone who builds a part:

| | Mac | iPhone |
|---|---|---|
| Body | 14/20 | 17/22 |
| Small | 13/18 | 15/20 and 13/18 |
| Question title | 16/22 | 20/25 |
| Panel title | 24/30 | 17/22 |
| Code | 13/18 | 15/20 inline, 13/18 in steps |
| Side padding | 24 left, 20 right | 18 |
| Between messages | 18 | 18 |
| Your bubble | at most 86% wide, radius 14 | at most 86%, radius 17, one corner 5 |
| Question | radius 12, 1 pt outline | sheet radius 16, yellow top edge |
| Choice | radius 8 | radius 12 |
| Main button | 36 high, radius 8 | 34 circle in a 44 target |
| Header | 52 | 54 and the safe area |

Two weights, regular and semibold. With the panel open the conversation takes 30% of the
window, from 380 to 540. Without it, text is at most 720 wide and the message box 764, both
at the left edge as in the mockup, so nothing moves sideways when the panel opens. The
window here includes the sidebar. In a split pane or beside a wide sidebar the conversation
takes less, so that the panel keeps its 480.
iPhone sizes follow Dynamic Type. Pressed things dim on iPhone, and rows and choices
shade on hover on the Mac.

**Keys.** Mac: Return sends, Shift-Return adds a line, left and right step through key
moments, up and down move between choices or agents, and Escape goes back one level.
iPhone: Return adds a line and Command-Return sends.

### A request

Everything done for one thing you asked stays together, however often the agent stops
and starts.

- **Your words** in a bubble. A message sent during the agent's turn joins the request. One
  sent after the turn ended starts a new request, also when a background task still runs.
- **Automatic turns** from finished tasks, hooks and other agents join the request that a
  task, tool or message ID links them to. Without such a link they get their own quiet
  line, and never change the state of a request. They don't show at all when they carry
  nothing for a reader.
- **An assignment from another agent** is a request too, labelled with who sent it.
- **Launch text and Graftty's own commands** never appear as your words or as steps.
  A small "Started by Graftty" line opens the launch text.
- **State** is one of: waiting to start, working, needs you, replied with something still
  running, done, stopped, failed. Done requires that nothing it started is still running.
  What is running is named, such as "Replied · dev server running", and can be stopped on
  its own.
- **Results** sit under the answer: changed files with line counts, pull requests,
  previews and links. A panel list collects them all, newest first, so nothing has to be
  found by scrolling.

### What folds

- **Steps always fold** to one line between messages: "31 steps · changed 2 files · 1
  failed". Opening it shows the actual commands, and opening a command shows it in full
  with its output. While working, the line shows the current step and the elapsed time.
- **Short notes fold with the steps** when the request's turn ends. A note is text the
  agent followed with another step, of at most 200 characters, in one paragraph, with no
  question mark, link, code block, table or list. Text that Codex marks as the final
  answer is never a note.
- **Everything else stays**, in order and in the agent's words, even if work continued
  after it. When in doubt, text stays visible.
- **Nothing folds under your eyes.** Folding waits until the text is off screen or the
  request is next opened.
- Long pastes and long messages of your own fold to their first lines.
- **While the answer is being written, nothing else says so.** The line about current work
  goes away when the answer starts, because the text arriving shows it.

A steps line says "nothing changed" only when Graftty has compared the worktree and
nobody else was working in it. Pass or fail comes only from a recorded exit status.
Commands show the agent's description when there is one, without shell wrappers.

### Coming back

- The conversation opens at the first thing you haven't seen, under a line "New since you
  left". If nothing is new, it opens at the latest request.
- The reading position belongs to you, not the device: reading on the iPhone moves it on
  the Mac. Text counts as read once it has been on screen while someone used that device
  in the last minute. The position only moves forward.
- If the agent needs you, the question is in its place whatever the scroll position.
- One key, and one button on iPhone, goes to the next agent that needs you. Nothing opens
  by itself.

### Key moments

The row from the mockup, filled by Graftty: you asked, it asked, you answered, a plan was
approved, a pull request opened or merged, something failed. Decisions an agent reports
through `historyEntry` join them. Choosing one takes the conversation there and back with
"Now". With only one moment the row is hidden.

### Questions, plans and approvals

One view draws them all, in the place of the message box as in the mockup, with its own
field for a note. Needs you, the banner, the agent card and the iPhone Home screen lead to
it. Answers from the Watch and from notifications keep working, for the same request.

- **It waits.** No question times out in Chat, and it stays when you switch agents.
- **Pick, see, send.** Choices are rows. Picking one shows in the panel what it changes,
  and the button then names it: "Send “Merge”". Picking it again clears it. A plain
  approval of a command has its buttons directly.
- **Something else to say?** A note alone can be sent as the answer. "Write a message
  instead" folds the question to its bar and gives the message box back, without
  answering. The bar also shows while you look at an earlier moment.
- **After sending,** a strip offers the next agent that needs you.
- **It starts with why.** An ask shows the problem before the question. Text the agent
  wrote just before a question stays visible above it.
- **Choices name what happens.** Graftty sends the answer to the agent. It doesn't merge
  or delete anything itself.
- **Nothing is preselected** unless the agent declared that the choice deletes, publishes
  and sends nothing. A choice that deletes says what goes, what stays and what was not
  checked. Limits and catches are separate lists that link to the words behind them.
- **Plans** show in full in the side panel, with the modes that agent offers and "Ask for
  changes". `bypassPermissions` is never offered.
- **Approvals** show the reason, the command or diff and its folder, then Approve,
  Decline, and "Allow for this session" when the exact rule can be named. Chat never
  writes permanent rules. A step approved automatically by the agent's own reviewer says so.
- **A subagent's request** appears in its parent's conversation.
- **Each request is asked once.** In Chat mode the plugin's permission hook stands aside.
- If sending fails, the choice and note stay, and it says whether sending again is safe.
  After a second failure a question offers to restart the agent and send the answer as a
  message. A plan or an approval offers the terminal instead.

An agent that can't take an answer through Chat says so, and offers its terminal. That is
the case for Codex's "implement this plan?" today.

### Messages

- Each message shows sending, queued, seen or failed. "Seen" appears only where the
  agent's connection reports it. Otherwise it says sent.
- A message sent while the agent works is added to the current work. "Send after this"
  holds it for the next turn.
- A message the agent hasn't seen can be edited or taken back, where the connection allows.
- **Stop** ends the turn and keeps unseen messages and background tasks. If nothing
  happens within 5 seconds, "Force stop" appears.
- Each message keeps its ID and its outcome for the life of the conversation, so sending
  it again can never deliver it twice. If the helper stops before the agent confirms a
  message, its outcome is unknown and the message says so.
- Drafts, attachments and unsent messages survive switching agents, modes and devices
  going offline. Nothing is resent automatically when its fate is unknown.

### The message box and its controls

The message box is one quiet surface, not a box inside a box, and nothing in it has a
text button.

- **Inside it:** "+" for files, images, commands and skills, then the text, then one round
  button. That button is Send. While the agent works it is Stop, and Send appears beside
  Stop once there is something to send. Stop is never hidden by a draft. "Force stop" is
  spelled out above the box when it is needed.
- **Beneath it, without a frame:** permission mode on the left, because it decides what the
  agent may do alone. Model and effort share one control on the right, next to a small
  ring for context used. The ring shows its number on hover, and always from 80%.
- Typing "/" opens commands and skills. The box grows with the text, and its buttons stay
  at the bottom.
- iPhone has the same parts. The row beneath hides while typing.
- **The agent's suggested next message is the placeholder.** When Claude ends a turn it may
  predict your next message. It shows as quiet text in the empty box. On the Mac, Tab, the
  right arrow or the small "Tab" key takes it, and on iPhone "Use" does. Taking it only
  fills the box, so it can be edited, and Return on an empty box never sends it. It goes
  away when a new turn starts, and never covers a draft or a question. Without one, the
  box says "Message Claude, or type / for commands".

Model, effort, permission mode, context used, and the agent's commands and skills. Names
are the agent's own, because Codex, Claude and Antigravity modes mean different things.
Codex changes say that they also apply in its terminal. What an agent doesn't report is
left out, and Antigravity's values are read-only until changing them has been tested.
Commands that Claude lists as terminal-only are offered as "Open in terminal".

### The side panel

- It opens for what is being discussed: a plan, diff, file, image, preview, page or the
  agent's picture. Clicking something in the conversation opens it there. An agent can
  offer something, but doesn't replace what you opened yourself.
- **The picture** works as in the mockup: today and the proposal in one drawing, parts
  that slide between states, and the limits beneath. Agents send named parts in three
  kinds: boxes with lines, tiles, and sets of images. A plain SVG still works and fades.
  Graftty's instructions ask for one only when a drawing explains the choice better.
- Any image, diagram or picture opens full screen with pinch, double-tap and trackpad
  zoom, and closes with a drag, Close or Escape. Limits and catches are never left out
  for lack of space. They scroll or move below.
- In Terminal mode the panel opens beside the terminal. "Open in window" moves the
  content to the preview window, which uses the same viewer.

### Content

Wrapped tables, diffs, highlighted code, images and thumbnails, file links that open the
panel, and Mermaid diagrams. Colour codes in output are drawn and progress bars that
redraw a line show their last state. Output shows its last lines, with the rest loaded on
opening. Remote images load only on request, and diagrams can't run scripts or reach the
network. Anything unknown shows as "Something Chat can't show yet" with a way to the
terminal, and is counted by type only.

### When something is wrong

Each has its own words and its own next step: Mac asleep or offline, connection lost,
agent stopped, agent not responding, usage limit with its reset time, signed out,
retrying, conversation too new for this version. Saved content stays readable while
reconnecting. A connection is shown as live only while updates are confirmed to arrive.

## How it works

```
Claude   ── helper in the pane ──┐
Codex    ── app server ──────────┼─► conversation model ─► Mac
Antigravity ── local server ─────┘    (on the owning Mac)  ├► iPhone, paired Mac
                                                           └► today's Chat, web
```

### The helper

A hidden `graftty` subcommand, with its logic in GrafttyKit, replaces `claude` in the
pane's launch command. It keeps running when Graftty quits or updates.

- **In Chat** it runs the user's installed `claude` with stream-json in and out and
  answers permission prompts over that stream. The pane shows a short page, "Claude is
  running in Chat", with the way to Claude's terminal. Typing there goes nowhere else.
- **In Claude's terminal** it runs `claude --resume` in the pane. Its work is then only to
  move back and to report the exit.
- **Managed identity, assignment, hooks and peer messages** keep working as today.
- **Every feature that types into Claude's pane asks the helper first.** In Chat the text
  becomes a message, and the caller is told it is queued, with an ID to follow. Raw keys
  are refused with a clear error.
- **It owns the queue.** Waiting messages and the outcome of sent ones are on disk, and
  survive moves, restarts of Graftty and reboots.
- **Suggestions:** it starts Claude with `--prompt-suggestions true` and passes on the
  `prompt_suggestion` that follows a result, tied to that turn. Claude holds them back on
  the first turn, in plan mode, near a plan limit and when the user turned them off, and
  Graftty doesn't override that. From Claude's terminal, the faint text in its input box
  is the suggestion. Codex's protocol has none, and none was found for Antigravity.
- **Only one Claude runs per session.** The helper records its process and start time and
  checks them before it resumes. If the helper itself died, the leftover is ended first.
- **Ending:** closing the pane, stopping the worktree or an exit ends Claude's whole
  process group. After a reboot the saved place is restored, and a turn or question that
  was cut off says so.
- **The log** holds recent events on disk, owner-only and bounded. A client asks for
  everything after the last event it has. Older history comes from Claude's transcript.
- **Versions:** a small core never changes: read the state, answer, stop, move. So a newer
  app can always answer an older helper. A helper is replaced only when Claude is idle
  with nothing in the background, or after a yes.

### Chat, Terminal and where Claude runs

Decided by the user on 2026-12-31. These are two things:

- **The Chat and Terminal switch changes only this device's view**, for every agent, as
  designed in `ui-toggle-mode-change`. Flipping it never restarts anything.
- **Where Claude runs** belongs to that one Claude, and is the same on every device. In
  Terminal view, a Claude running in Chat shows its page, with "Open in Claude's
  terminal". That moves this Claude only. In Chat view, a Claude in its terminal shows the
  same conversation through the live terminal connection, with "Run in Chat".

Moving takes about a second and happens between turns. If Claude is working, the choices
are to move when it finishes or to stop it. Background commands, subagents and unsent
text in the terminal are named first, and moving waits for a yes.

### Claude through its live terminal

Today's connection stays a permanent, second way in. It serves a Claude that runs in its
terminal, one that the user started in a shell, and agents already running at an update.
It feeds the same screen, says what it can't do there, and offers to move the agent into
Chat. If Anthropic's answer is no, or hasn't come by the release, it is the default and
running directly is off.

**Only Graftty may answer.** An agent's commands run as the same user, so checking the
user is not enough. The helper accepts only the Graftty app, recognised by the system's own
record of the calling process and the app's code signature, and not the bundled command
line tool. Nothing that proves it is stored where an agent can read it. The log is a
private file of the user, like Claude's own transcript, so it proves nothing and only
shows. The queue on disk isn't trusted either: after the helper restarts, waiting messages
are held until the user sends them again. `graftty pane send` is refused while a prompt has the pane's input. This stops an agent from approving its own request through the helper. It is not a
sandbox: an agent with unrestricted shell access can still do what the user can.

**Login stays with Claude.** Graftty never offers, reads or stores a Claude login, never
changes the binary and never pays for usage. Anthropic's help page says that direct use
counts against the plan's normal limits. Its terms don't clearly cover an app like
Graftty, so the user asks Anthropic before release.

### The conversation model

One set of typed records for all agents: request, message, step, question, plan,
approval, result, background task, notice, divider, session settings, unknown. Each has a
stable ID, and steps and messages record which agent or subagent produced them.

- The owning Mac derives requests, folding and states once, in shared code. Screens draw
  them and decide nothing.
- A message keeps its label and the evidence for it: the agent said so, or its position.
- **Every list of kinds has an unknown case** that decodes and shows. Today one unknown
  kind closes the iPhone's connection.
- Clients ask for the new model through `AgentChatFeatures`. Today's clients and the web
  keep receiving today's items, derived from the same records, in a sequence of their own.
  For them, work that only runs in the background counts as idle, so they can still send.
- A new app connected to an older Mac shows today's screen for it.
- Connections say what they can do, and the screen shows what is missing instead of
  failing.
- History loads in pages. Output, diffs and images are sent when opened.
- Updates are gathered for up to 50 ms and carry only what changed.

### Connections

| | Claude | Codex | Antigravity |
|---|---|---|---|
| Route | Helper, stream-json | App server, shared with its terminal | Local server, shared with its terminal |
| Final answer | Position, until a turn and its background work end | Reported, with a fallback | Position, when idle |
| New work | Everything above | Message labels, plans and checklist, turn diff, output, exit codes, errors, permissions and MCP requests, subagents | Thinking, checklist, plan review, command and file approvals |
| Suggested next message | Yes | Not offered | None found |
| Terminal-only | Commands it lists as such | Plan approval | Model change, until tested |

Each connection declares for every event it knows: shown, hidden with a reason, or not
supported. Recorded sessions, made up or scrubbed, are replayed in tests for each
supported version. A minimum version is set, and a new version is replayed before it is
listed as supported. Codex agents are watched for requests even when Chat was never opened.

### Speed

Today every loaded row is laid out and most updates rebuild the list. The new list keeps
only rows near the screen, and finished requests are not laid out again. Following the
latest message is an explicit state that only the reader's own scrolling ends, and it
resumes only at the very end.

Graftty places the rows itself, in the system's scroll view, with shared SwiftUI rows. A
trial found that it is the only one of four ways that never moves the page by itself. It
sits behind one interface.

It must stay smooth with:

| | Size |
|---|---|
| Session | 10,000 entries, 600 messages, 400 images |
| One request | 2,000 steps, 100 notes |
| One answer | 20,000 characters, a table of 8 columns and 100 rows |
| One output | 150,000 characters, or one line of 70,000 |
| Updates | 100 in 10 seconds |

| Measure | Today | Target |
|---|---|---|
| Text on screen after Claude sends it | Whole message at the end | Under 150 ms |
| Longest stall during a turn | 125 ms with 400 items | Under 50 ms at the sizes above |
| Your message on screen | 0.6 s | Under 100 ms |
| Switching to another open agent | Not measured | Under 150 ms |
| Movement of the line you're reading | Not measured | 0 pt |

CI checks what can be counted: rows kept, rows redrawn, movement of the reading line.
Frame times are measured on one fixed Mac and a physical iPhone before release.

## Motion

The approved feel of the mockup comes from its motion, so the build is not
finished without it. One rule explains all of it: **something that is still
there moves to its new place, and only what is new appears.** Nothing is swapped
out and redrawn, because then people have to find their place again.

| When | What moves | How |
|---|---|---|
| You pick an answer or a key moment | Boxes that stay slide to their new positions | 200 ms, ease-out |
| | New lines draw themselves from start to end | 170 ms, after 70 ms |
| | Other new parts fade in | 140 ms on Mac, 120 ms on iPhone, after 80 ms |
| | Parts that leave fade out | 80 ms |
| You jump to a moment or a source | The conversation glides there, then the passage is marked, and the mark fades. A jump of more than 400 pt starts 400 pt away | 200 ms, mark holds 1.5 s and fades over 200 ms |
| An agent has something to show | The picture slides in beside the conversation, and the row of moments drops in | 200 ms, from 48 pt and 16 pt away |
| The picture goes full screen or back | It grows from its place, each part moving to its larger position. A drag down follows the finger | 200 ms, ease-out |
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

These are the mockup's values. Changing one is a design change, tried side by
side with the mockup. Pictures therefore need a stable identity for each part,
so the app can tell what stayed. A picture delivered as a flat image can only fade.

| Measure | Target |
|---|---|
| Frames missed during any movement above, 400 items loaded, an agent streaming | None longer than two frames |
| Time from input to the first moved frame | Under 50 ms |
| Movement interrupted by a new choice | Continues from its current position, with no jump |

## What is kept

Markdown parsing, highlighting and diffs, the paste editor and attachments, question
forms and shared drafts, sending and reconnecting, the iPhone and paired-Mac transport,
Claude's live terminal connection, and the preview viewer. Today's rows, bubbles, scroll views and request cards are not.

## Delivery

The new Chat sits behind a per-device setting until it beats today's. Work is split so
that most of it can happen at once, in separate worktrees with their own pull requests.

0. **Clear the way.** Merge `ui-toggle-mode-change`, and refuse `graftty pane send` while a
   prompt has the pane's input. The screens the first mockups lacked are drawn.
1. **Agree on the seams.** One pull request with the record types and their unknown cases,
   the rules for requests and states, the helper's fixed core, the client feature with its
   own sequence, a connection interface with a stand-in that plays samples, made-up sample
   sessions at the sizes above, the new screen's empty parts, shared type, colour and
   motion values, and the setting. Nothing visible changes. The list trial and the live
   checks below run alongside it.
2. **Build in parallel against the samples,** each in new files of its own:
   - first: the helper and Claude's direct connection; deriving and serving the model,
     which alone changes today's host, service and broadcaster; the list and its rows; Codex
   - then: questions, plans and approvals; the message box and controls; the side panel
     with full screen; Antigravity; Claude's live terminal feeding the new model
3. **Join them.** Claude on the Mac first, for the user's daily use, then iPhone and iPad,
   then Codex and Antigravity as each passes, then cloud agents, which use today's screen.
4. **Undo a request**, then the web client, then remove today's screen.

About four worktrees at once, with two building. Local builds share one lock, and all
iPhone checks run on one machine. Each piece has its own spec number range (`CHAT-1`,
`CHAT-2`, …). `SPECS.md` is regenerated, never merged by hand. Only the iPhone piece
changes the Xcode project. Pull requests merge one at a time.

### Check first

- Deliver a real team message and a Graftty answer to direct Claude.
- Show that the plugin's permission hook can stand aside, and that a process started by
  the agent is refused by the helper.
- Codex: does a client that joins late receive requests already waiting?
- Antigravity: approve a plan, a command and a file change, and start it with
  `--no-server` so that its new shared server can't hide the session.
- Ask the three agents to draw ten past decisions. Count the drawings a person can follow,
  and those that state something untrue. If too few hold up, leave pictures until later.

## How we'll know it worked

- The user works in it for a week by choice, and the terminal is never needed to read or
  answer something.
- A day's work is repeated with all three agents: plan, approvals, questions, a mid-task
  message, stop, failure, a switch each way, and a restart of Graftty mid-task.
- Each of these has a test that fails if it returns: a page that looks connected but is
  frozen, "working" that never clears, a message sent while a question is open, a
  subagent's question that never arrives, an answer that is folded away, a message that
  disappears, and a page that jumps while someone reads.
- After an hour away, a person can say in five seconds what was asked, what happened, what
  is still running and what is needed.
- Every size and speed above holds. Side by side, it looks and moves like the mockup.

## Left to the builder

Names of types and files, the wire format, the diagram renderer, how the app proves itself
to the helper, limits of the log, and spec numbers.
