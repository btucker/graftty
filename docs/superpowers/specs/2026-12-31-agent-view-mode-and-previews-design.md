# One Chat or Terminal mode, and one list of previews

Mockups, all clickable:

- [Where the switch goes](../../design-spikes/agent-view-mode/index.html) (A was picked)
- [Header layouts](../../design-spikes/agent-view-mode/headers.html) (3 was picked)
- [Previews in the sidebar](../../design-spikes/agent-view-mode/sidebar.html) (3 was picked)

## Why

Chat and Terminal are chosen agent by agent, so people keep choosing again. The
choice should be made once and hold for every agent until it is changed.

Putting that switch in the header exposed a second problem: small headers are
already full. Preview and Browser take up to two buttons there, and they do the
same job, which is showing something an agent made.

## Goals

- One mode, Chat or Terminal, for every agent. Changing it changes all of them.
- The switch is always one tap away and shows the current mode.
- The header holds only navigation, the name, the switch and the sidebar
  button. iPad also keeps its shell drawer and "…" buttons.
- A file and a page are both previews: one list, one viewer.
- Mac, iPad and iPhone.

## Not goals

- Syncing the mode between devices.
- A mode per project, worktree or agent.
- Changing the web client. It keeps its choice per agent for now.
- Changing which device may see a link, or what a device may reach on a host.

It has failed if an agent opens in the wrong mode and nobody can say why, or if
getting back to a preview becomes a hunt.

## Order

Two pull requests. Part 1 ships first and is useful alone. Preview and Browser
stay in the header until part 2, with one change in part 1 to save room: on
iPhone and iPad, Preview hides when the worktree has none.

## Part 1: the mode

### What people see

The switch is two icons, a speech bubble and a terminal, with a lit knob on the
current mode. It never has words. The whole control is one target: a tap
anywhere flips it. It is 72 × 44 pt on iPhone and iPad, 60 × 28 pt on Mac.

- **iPhone:** in the header's trailing capsule, before the sidebar button. It
  replaces the current single Chat button.
- **iPad:** in its own toolbar group, before the group with the sidebar button.
- **Mac:** in its own capsule in the header, before the sidebar button.
- **Mac View menu:** "Show Agents as Chat" and "Show Agents as Terminal", with a
  check on the current one. Below them, "Switch Chat and Terminal" flips the mode
  with ⌃⌘T. An iPad keyboard has the same shortcut.
  (⌥⌘T is the system's Show Toolbar.) A shortcut the person has set in Ghostty
  wins over it.
- **VoiceOver:** a switch named "Agent view" with the value "Chat" or
  "Terminal".

The switch on agent cards and in split pane headers is removed. A click on a
card only puts that agent on stage.

The first three flips on each device show a short message under the header: "All
agents now open in Chat", or Terminal. If the focused agent has no Chat, it says
"This agent has no Chat. Others now open in Chat."

### Rules

An agent shows Chat when the mode is Chat, Chat is available for it, and it is
not on a terminal visit (below). Otherwise it shows its terminal. Finished agents
keep their finished page in either mode.

- The mode is stored on the device. It covers every window, every worktree and
  every paired host.
- A new device or a first launch after the update starts in Terminal, which is
  today's default. Old choices for single agents are ignored.
- "Available" means the host offers Chat for that agent, as today. If Chat then
  can't connect, it shows its own message with Try Again and Show Terminal.
- An agent on stage in its terminal because Chat wasn't available moves to Chat
  as soon as it is. If the person has typed in that terminal since it came on
  stage, it becomes a terminal visit instead, so the view never changes under
  their typing and the strip says why. A new agent follows the same rule.
- Shells are always terminals. Cloud agents are always Chat. The switch stays
  visible and still works while one of them is on stage. The iPhone's shell sheet
  covers the session and has its own header, so it has no switch.
- A flip sends nothing to any agent or host, keeps each view's unsent text, and
  does not ask for control of a terminal. Showing a terminal again follows the
  same rule as opening one: the device gets control unless another device has
  explicitly taken it.
- After a flip, keyboard focus goes to the focused agent's new view on Mac and
  iPad. On iPhone the keyboard does not open by itself.

### Chat ignores terminal control

One device at a time controls a terminal, because a terminal has one size and
one keyboard. That idea belongs to terminals only. Chat works the same whoever
controls the terminal, on every device at once.

- Reading, sending, steering, stopping, attaching and answering in Chat never
  need control, take it, give it up, or resize the terminal.
- Chat never shows "Take Control", or any sign of who has control.
- Opening an agent in Chat never takes control, including from a notification
  that asks for it. If the person then goes to the terminal, that request
  applies there.
- Another device taking control changes nothing in an open Chat: not its draft,
  its scroll position, its keyboard or its focus.

### Terminal visits

Chat can't answer some prompts, such as a plan review. "Answer in Terminal" and
"Show Terminal" in Chat start a visit: that one agent shows its terminal while
the mode stays Chat. A strip above the terminal says "Answering in Terminal.
Other agents stay in Chat." and has a "Back to Chat" button.

A control that names the terminal does what it says: "Open terminal" on Home and
"Show in terminal" in the Context on iPhone and iPad open that agent's terminal as
a visit too, and leave the mode alone. In Terminal mode they open the agent without a visit. "Show
in terminal" only scrolls a terminal that is already on screen. Opening an agent
any other way follows the mode.

For an agent whose Chat arrived while someone was typing, the strip says "Chat is
ready. Other agents are in Chat." with the same button.

The visit ends when the person taps Back to Chat, flips the switch, or takes the
agent off stage. If it began from a prompt, it also ends once the agent has
stopped needing input for two seconds, judged by the same signal as its orange
dot. A second prompt inside that time keeps the visit going. Typing in the
terminal after the prompt has cleared also keeps it, until Back to Chat.

Visits are kept in memory and never saved. An agent is off stage when no window
shows it, so going to another worktree ends its visit.

### How it fits the code

- One type in shared code holds the mode and decides what an agent shows, given
  the mode, whether Chat is available, and whether it is on a visit. All three
  platforms call it.
- It replaces `WorkspaceLayout.chatSessions`, `WorkspaceChatSwitch`,
  `MobileChatViewChoice` and `AgentCardChatSwitch`. Saved layouts that still
  carry `chatSessions` must load.
- `showsChat` feeds terminal visibility, focus and rendering in several places
  (LAYOUT-2.281, LAYOUT-2.288, OWN-1.17, PERF-1.96). Those rules still hold.
- Requirements that change: AGENT-6.183, AGENT-6.187, LAYOUT-2.257,
  LAYOUT-2.273, LAYOUT-2.278, IPAD-2.30, IPAD-1.31 and IOS-4.58.

### The drawer icon

The shell drawer's button uses the same terminal icon as the switch. It becomes
a bottom panel icon on iPad, in the iPhone sidebar and on the Mac's drawer bar.

## Part 2: previews

### What counts

A preview is one of:

- **A file** shown with `graftty preview`, as today. A request with several
  files is one preview.
- **A page** or file an agent opened with `graftty open`.
- **A running server:** a port the worktree's panes listen on now.

### The shelf

A strip fixed to the bottom of the agents sidebar on all three platforms. Closed,
it shows "Previews", a count, and the newest one. Tapping its top row opens the
whole list, up to 72% of the sidebar's height; the list scrolls. With no
previews, the shelf is not there on Mac; iPhone and iPad are covered below.

Each row has an icon, a title, and a second line with the agent's name and the
time, or "vite is running" for a server. A server's icon is green, and a
server's own row goes when it stops.

- Newest first. A server counts from when this device first saw it.
- When an agent has opened a page on a port that is listening, the page's row
  stands for that server and there is no separate server row. Two pages on one
  port are two rows. Their icons are green while the server runs. When it stops
  the pages stay, with a plain icon and "server stopped".
- Tapping a row opens it. Holding it, or right-clicking on Mac, offers "Open on
  Studio Mac" where the host allows it.
- On iPhone and iPad the open list ends with "Add a Chrome tab…", which is
  today's "Chrome on Studio Mac". The chosen tab opens in the viewer.
  With no previews, the shelf on iPhone and iPad is that one row, and it is absent
  when the host has no Chrome to offer.

Opening a preview needs no control of the agent's pane, so rows from finished
agents work. A localhost page asks the host to check the worktree's listener
first, the same request as opening a port today. "Open on Studio Mac" and "Add a
Chrome tab…" still need control of one of the worktree's panes, and are disabled
without it.

### The blue dot

The sidebar button gets a dot when a file or page arrives that this device
hasn't shown. Opening the sidebar clears it. The row keeps its own dot until
that preview is opened. One that opened by itself counts as opened. Servers
never cause a dot, because they come and go on their own.

### The viewer

Files and local pages open in the same place: the preview sheet on iPhone and
iPad, the preview window on Mac. The title is a menu of the worktree's previews,
so a person can go from a plan to the running page without closing anything. A
page adds Back, Forward and Reload. "•••" holds "Open in Safari" or the default
browser, and "Open on Studio Mac".

| | Localhost page | Any other site | Sign-in link |
|---|---|---|---|
| Mac | Preview window | Default browser | Default browser |
| iPhone, iPad | Preview sheet | Safari, inside Graftty | Safari, inside Graftty |

Localhost pages on iPhone and iPad move out of Safari's viewer, which the design
of 2026-12-27 chose. Apple allows no menu of ours there, so a page in Safari
can't switch to another preview. The cost is that these pages have no saved
passwords and don't share sign-ins with Safari.

#### Localhost pages load through the host

A page at `localhost`, a name ending in `.localhost`, `127.0.0.0/8` or `::1`
means the machine the agent runs on. On any other device it must be proxied to
that machine, and never load from the device itself.

- WebKit ignores a SOCKS proxy for these addresses. The device must hold the
  page's port itself and forward it through the paired connection, as
  `HostBrowserNetwork` and `LoopbackForwards` do now. The web view gets no
  address until the forward is ready.
- The host checks that the listener belongs to the worktree before each open.
- If the port is taken on the device, the viewer names the port and offers "Open
  on Studio Mac". It never shows whatever else is on that port.
- If the connection drops, the page stays, and says it is reconnecting. A reload
  waits for the forward.
- Requests the page makes to other localhost ports follow today's rules for the
  in-app browser. They are never answered by the device.
- The address shown is the one the agent gave, with "localhost via Studio Mac".
- On the Mac the agent runs on, the page loads directly.

On Mac, a localhost page on another host moves from a Chrome window to the preview
window. It no longer needs Google Chrome.

- New files still open by themselves, under the same rules as today.
- `graftty open` still opens at once on the device that controls the pane.
- Links tapped in Chat and terminals open by the same table, but add no row.
- An address the device can't reach is still refused, as today.

### Remembering pages

Today a link offer lasts 15 minutes, and a local Mac keeps no record of a link at
all. A phone locked for 20 minutes would never list the page.

The host keeps what `graftty open` was given for seven days, up to 32 per
worktree, as it does previews. It still shows each one only to the device it was
sent to, so a page opened on the Mac is not listed on the iPhone. A local Mac
records its own.

- Keeping the row does not extend permission. Reaching a localhost address still
  expires after 15 minutes and is asked for again on opening.
- An old offer never opens by itself. Only today's one-minute rule does that.
- Sign-in links (an OAuth address with a loopback redirect) are not kept past
  their 15 minutes and are never written to disk.
- Deleting a worktree removes them.
- Which previews have been opened is remembered on each device.

### What goes

- The Preview and Browser buttons in the iPhone and iPad headers.
- The Preview button and the port chips in the Mac header.
- The Preview button on the iPhone's worktree screen and in the Home hub stays,
  because those screens have no agents sidebar.

### Narrow headers

- **iPad**, under about 600 pt: the drawer button moves into "…".
- **Mac**, under about 560 pt: the project name goes before the worktree's name
  shortens.

The switch and the sidebar button never hide.

### Requirements that change

PORTS-3.1, PORTS-5.66, PORTS-5.69, PREVIEW-1.8, PREVIEW-1.14, PREVIEW-2.1,
LAYOUT-1.14, IOS-4.58 and IPAD-1.31, plus those that put a remote Mac's
localhost pages in Chrome. PREVIEW-4.1
(one poll per worktree) must keep holding with the shelf.

## Approaches

**Where the switch goes.** The header was picked over the top of the sidebar
(hidden with it, two taps on iPhone), beside the input (looks like it belongs to
one agent) and a menu only (hard to find). Its weak point is that the header also
names a worktree, which the first messages are there to correct.

**What shares the header.** Moving previews out was picked over one Files button
beside the switch (one tap closer, less room for the name) and a single flipping
button (never shows the current mode).

**Where previews go.** The shelf was picked over a section above the agents
(pushes them down) and rows on each agent's card (you must know which agent).

**How the mode is stored.** One value read everywhere, rather than writing the
choice into every agent's saved layout on a flip. Writing would miss agents that
don't exist yet and paired hosts that are offline.

**How pages are remembered.** On the host, keyed by the device each was sent to,
rather than on each device. A device only learns of an offer when it asks, so its
own memory would miss anything sent while it was asleep.

## Fitting the Chat design

The Chat design in PR #1253 (`2026-12-31-chat-next-level-design.md`) builds on this
one. Its stage 3 opens files and local pages beside the conversation or terminal on
Mac, with a button to move them into the preview window, and adds a Context button to
the iPhone header. For Part 2 that means:

- The viewer's content is separate from its window, so a panel can host it.
- The iPhone header keeps room for the Context button.

## Left to the builder

Type and file names, animation, exact colors within the current theme, the
strip's styling, and how the shelf's list is shared between platforms.

## Checking it

- Each rule above becomes a `@spec` with a test, first failing.
- iPhone and iPad code is only checked by the iOS build, not `swift test`.
- By hand, on a Mac, an iPad and the smallest iPhone: flip with several agents
  in two worktrees and on a second host; answer a plan review from Chat; resize
  each header to its narrowest.
