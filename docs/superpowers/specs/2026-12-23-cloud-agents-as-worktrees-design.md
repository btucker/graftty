# Cloud agents as worktrees

Status: approved 2026-12-23

Items marked **(call)** were proposed by the author and approved with the design.

## Intent

Cloud agents are hard to find in Graftty. A Claude Managed Agents session lives
inside another worktree's **New Agent → Cloud Agents** menu, appears only if
Graftty started it, and cannot be delegated to. Other agents can message it
only through an opt-in inbox that a person reviews.

The user wants cloud agents treated "like any others":

- A session already running on Claude Platform, including Claude Platform on
  AWS, is found and appears in the worktree list.
- Delegating to Claude Platform starts a managed agent for a new worktree, as
  delegation does today.
- Agents can message a Claude Platform agent as they message any agent, and it
  can reply.
- Cloud agents can be pinned.
- Clicking the row opens the agent's chat. "Cloud Chat" stops being a separate
  feature or name.

People see one name for all of these: **cloud agents**. The app, docs and CLI
mention a provider only where it matters.

## Goals

1. Discover sessions for each saved Claude connection and keep them current.
2. Show each as a worktree row on Mac and on paired iPhone and iPad.
3. Support pin, rename, order, attention, status, PR badge and remove.
4. Delegate from Add Worktree and from the CLI.
5. Deliver team messages both ways without manual review.
6. Offer a local checkout of the agent's branch on request.
7. Run managed agents on a schedule, each presented as one persistent pinned
   agent even though every run is a new provider session.

## Non-goals

- Codex Cloud, for now. The user wants it supported the same way later, so the
  shared host, row and chat code must not assume Claude. Until then its sessions
  keep the current menu, chat and reviewed inbox.
- A terminal into the cloud sandbox, or a live diff of unpushed cloud files.
- Creating or editing agents, environments, vaults or MCP servers. The user
  selects existing ones.
- Moving a live conversation between cloud and local.
- Relaying messages while the owning Mac is asleep.

## Anti-goals

- A cloud row that looks local but fails when a file feature is used. Features
  that need files are hidden, or lead to **Check Out on This Mac**.
- Changing or billing someone's session because Graftty discovered it.
- Deleting a cloud session or its history.
- Scheduled runs filling the list, or asking for the same permission every run.
- Writing keys, tokens, workspace IDs or AWS profile names to logs, feeds,
  worktree context or the repository.

## Approaches

1. **Claude connection as a host. Chosen by the user.** Paired Macs already
   supply rows that have an owner, no local folder, and shared pins and order.
   Cloud connections use the same presentation. Tradeoff: no local files until
   checkout.
2. **A local checkout per cloud agent.** File features mostly work unchanged,
   but only pushed work is visible, every discovered session uses disk space,
   and the copies drift.
3. **A local `WorktreeEntry` without a folder.** Git reconciliation, polling,
   pinning and deletion assume an on-disk path. It changes the most code for
   no gain over option 1.

## How it works today

- `CloudConnection`, `CloudClient` and `CloudLibrary` (GrafttyKit, macOS only)
  store connections, sign requests, launch sessions and vend chat.
  `CloudSession.path` ties each session to a local worktree.
- `WorktreePanes` is the row model for Mac and mobile. `WorktreeOrigin` names
  the owning host. `MergedWorktreeList` merges hosts, sorts pins by
  `pinnedRank` and labels rows from other hosts.
- `RemoteMacsModel` sends actions to paired Macs over WebRTC and SSH. Cloud
  hosts have no such peer, so they share its row model, not its transport.
- `GitHubPRFetcher` groups a repository's PRs by head branch, so a badge needs
  a branch name, not a checkout.
- `CloudChat` polls only while a viewer is attached. Messaging and row status
  need polling with no viewer.

## Design

### Cloud host and rows

A cloud host store on the Mac owns one record per known session: connection,
session ID, title, status, repository, branch, timestamps, and Graftty's own
fields (custom name, pin, rank, hidden, adopted). Only Graftty's fields and the
last known row are saved locally. The provider stays the source of truth.

The store projects each record to `WorktreePanes`:

- A synthetic path that no filesystem or Git code may treat as a real path.
- An origin with a stable host ID and the connection's name as its label.
- State from the session status: `running` and `rescheduling` show as working;
  `idle` shows as a finished turn, or Needs you when a tool approval is
  waiting; `terminated` shows as ended.
- An explicit cloud marker, so views select features by capability rather than
  by inspecting the path.

The same session reached through two Macs should appear once.
`MergedWorktreeList.deduplicated` keys on origin device ID plus row ID, so both
must come from provider identity (platform, workspace when known, session ID).
Connection IDs are random per Mac and cannot be used. Each Mac shows its own
saved name, pin and rank for a session; these do not sync between Macs. **(call)**

**Needs you.** The session list has a status but no stop reason. When a listed
session's `updated_at` changes, read its newest events to tell a finished turn
from a pending approval, an exhausted budget or an open workflow run. Do this
for every visible session, adopted or not; it is read-only. With async tools a
session can wait for an answer while `running`, so do not rely on `idle` alone.

**Branch (call).** A delegated session's branch is known. A discovered session
reports at most its starting checkout, which is often `main`, so do not treat
it as the work branch. Offer **Set Branch…** on the row. Until a branch is set,
show no PR badge and hide checkout and pull request actions.

**Project placement (call).** A session with one GitHub repository joins the
project with the same normalized origin. A session with several joins the
first match. If none match, or it has no repository, it appears in a group
named after the connection. The user can assign such a session to a project.
Until then it has chat but no team, so agents cannot message it.

**Actions run in the cloud store.** Pin, rename, reorder, remove and
acknowledge must dispatch on the row's owner: local, paired Mac or cloud.

### Providers

Each cloud provider supplies one source that lists its agents and states what it
supports. Everything above it is shared, including with Graftty hosts: paired
hosts and cloud agents use the same rows, tiles, status, menus and chat. Only
where an action is sent differs. Codex Cloud differs today: its CLI
(checked 2026-12-23) has no command to list cloud tasks, and Graftty sees only
the turns it observed. Its rows may therefore start from threads that Graftty
launched or the user linked, without schedules or full history. Missing features
are hidden, not shown as failures.

### Discovery

Poll `GET /v1/sessions` for each Claude connection while Graftty runs, following
`next_page`. Results are ordered by creation time and there is no activity
filter, so an old session can still be active. Read the first page and known
sessions on each poll, and page through the full list less often.

- **Which sessions (call).** Show unarchived sessions active in the last 14
  days, plus any that are pinned or adopted. Connection settings list the
  workspace's agents with a checkbox each, all on by default, because a shared
  workspace may hold other people's or production sessions.
- **Hide (call).** Any discovered row can be hidden locally without touching
  the session.
- **Cadence (call).** Every 30 seconds while the app is active and every 2
  minutes otherwise, with backoff on 429 and network failure. One slow
  connection must not block another. Every request needs a timeout.
- **Failure.** Keep the last rows, dim them as unavailable, and show the reason
  on the connection. An empty or failed response never removes pinned rows.

Discovery is read-only.

### Adoption

A session is **adopted** when Graftty started it, or when the user pins it,
messages it, or approves an agent's first message to it. Only adopted sessions
receive broadcasts, get the reply tool, and are followed continuously without a
viewer. **(call)** This keeps discovery from modifying or billing sessions.

`graftty team list` shows discovered sessions in a tracked project and marks
them as needing approval. An agent's first message to one asks the user, using
the existing approval prompt. Approval adopts the session, and later messages
need none. **(call)** Permission belongs to the row. For a scheduled agent it
covers every past and future run.

If several Macs share a workspace, one Mac relays for each session. Record the
relaying host in session `metadata`. The API has no documented conditional
update, so do not take over automatically. Other Macs show which one relays and
offer **Relay from This Mac**. **(call)** Reread the metadata before answering a
tool call and stop if another Mac is recorded.

### Delegation

Claude connections appear as host choices in Add Worktree and as `--remote`
targets for `graftty worktree add` and a new `--remote` on `graftty agent add`.

1. Require a GitHub origin, a selected agent and a cloud environment. Report
   any missing one by name.
2. Resolve the base revision locally. If it contains commits that are not on
   GitHub, stop and ask before publishing them. The CLI returns an error that
   explains this instead of prompting.
3. Push the new branch at that base using the user's normal Git credentials.
   The branch then exists for PR matching and checkout from the start.
4. Create the session with the branch checked out, the title set to the
   worktree name, the task, and instructions to commit and push to that branch.
   Apply model and effort choices through `agent_with_overrides`. Overrides
   replace rather than merge: restate the agent's own tools when adding the
   reply tool, and its effort and `inference_geo` when changing the model.
5. Show a creating row immediately, then the live row. If the create response
   is lost, say the session may be running and let discovery find it. Never
   retry the create automatically, because it starts a billable turn.

Agent-initiated launches use the existing approval prompt for remote worktree
launches.

The Graftty MCP server's `agent_add` has no host argument today. Add `remote`,
so agents can delegate to Claude Platform through MCP as well as the CLI.

**What the creating agent gets.** The same as local delegation: agent and
operation IDs, a parent link, and `graftty agent list` and `show`. The cloud
agent is its worktree's ongoing primary agent. Its parent is told when a turn
finishes, fails or needs approval, even if the agent sends no message. Adding a
second agent to a cloud agent's worktree is rejected with an explanation. **(call)**

**Existing launch options.** Keep memory stores, reviewed local excerpts and
shared role instructions, moved into the Add Worktree options when a Claude
connection is the host. Launching with no repository moves to **New Session** on
the connection's own group. **(call)**

**GitHub token (call).** Pushing needs a token that the provider holds outside
the sandbox. Save one fine-grained token per connection in Keychain, entered by
the user and used for each launch. Do not send the `gh` login automatically,
because it is usually broader. Explain the permission needed: Contents read
and write on the chosen repositories.

**Pull requests.** Opening a PR needs a GitHub MCP server and vault on the
selected agent. Without them, the agent pushes its branch and the row offers
**Create Pull Request**, which opens GitHub's compare page. **(call)**

Self-hosted environments cannot mount repositories. Discover and message their
sessions, but do not offer those environments for delegation.

### Scheduled agents

A Claude Platform scheduled deployment starts a new session for each run. The
user wants these to look like persistent pinned agents. Graftty therefore shows
one row per deployment and never shows its runs as separate rows.

**Row.** It has one name, icon, pin and rank, and is pinned by default. Being
pinned by default does not adopt a discovered schedule. Its status comes from
the current or latest run. While idle it shows the next run time. It shows Needs
you when any run waits for approval, a run fails to start, or the provider
pauses the schedule.

**Conversation.** The chat is one continuous history across runs, oldest to
newest, with a light time divider where each run begins. Load older runs as the
user scrolls. Approvals and files keep working on the run they belong to. Map
sessions to schedules by the `deployment_id` in the session list. Use deployment
run records only to find runs that failed to start. The first release loads the
10 newest runs and points to Claude Console for earlier ones.

**Messages between runs.** Messages go to the current run, or to the latest
run's session when none is active, which wakes that session and continues its
conversation. They never trigger a scheduled run. If the latest session has
ended or used its budget, say so and offer **Run Now**. If a new run starts
while an older one is still working, new messages go to the newer run.

**Continuity (call).** A new session does not know what earlier runs did. For a
schedule created in Graftty, create a dedicated memory store, attach it to every
run, and instruct the agent to read it first and to record decisions, unfinished
work and user preferences before finishing each turn. Say in the setup form that
the agent carries notes, not the full conversation. For a discovered schedule,
offer **Add Memory…** and change nothing until the user accepts.

**Creation.** Add Worktree and `graftty agent add --remote` gain a repeat option
with a time, timezone and an optional spending cap per run. Suggest a cap in the
form. **(call)** Offer common repeats in plain words, with cron as an advanced
choice. Creation needs the same approval as other remote launches, and the
prompt states that it recurs.

**Graftty MCP (requested by the user).** Agents can create and manage schedules
through the Graftty MCP server, with matching CLI commands. Tool shapes are
**(call)**:

| Tool | Does |
|---|---|
| `agent_add` with `schedule` | Creates a schedule. `schedule` takes a cron expression, a timezone, and optional `maxCostPerRun` and `resultsTo`. Requires a Claude `remote`. |
| `schedule_list` | Lists schedules in the caller's project with their next run, last result, paused state and any problem. |
| `schedule_update` | Changes the task, time, timezone, spending cap or recipient, or pauses and resumes. |
| `schedule_run` | Starts one run now. |

`worktree_remove` ends a schedule, with the same host approval as other cloud
rows. Creating, resuming, running and editing ask the user first, because they
can cost money or change unattended work. Pausing and listing do not. The prompt
shows the task, the times in plain words, the timezone and the cap. If the caller
gives no cap, the prompt says that spending is unlimited. Tools act only on
schedules in the caller's project, and return errors that name a missing AWS
role, agent or environment. If a create response is lost, report the outcome as
unknown and never retry automatically. A repeated `operationID` returns the
first result, so an agent's retry cannot create a second schedule.

**Actions.** Run Now, Pause, Resume and Edit Schedule. Remove archives the
schedule permanently after confirmation, and leaves past sessions alone. Edits
apply from the next run.

**Branches (call).** A schedule has a fixed starting checkout, normally the
default branch. Instruct each run to use its own branch under a prefix unique to
the schedule. The PR badge and checkout use the newest branch with that prefix.

**Messages from a run.** Schedules cannot override an agent's tools, so runs have
`graftty_team_send` only if the user adds it to the agent. Without it, Graftty
sends the run's final result to a recipient chosen at setup. The default is
nobody; the result appears on the row. **(call)** While the owning Mac sleeps,
results and tool calls wait, so a run using the tool pauses until it wakes.

**Requirements.** On AWS, the agent must have been created with an IAM role as
its execution identity, which cannot be added later. Check this before offering
creation, and explain that a new agent is needed. A schedule stores its own copy
of the GitHub token, so replacing the connection's token must update Graftty's
schedules too.

### Chat

Selecting a cloud row shows `AgentChatView` in the detail area with the current
session controls: approvals, interrupt, session files and previews. It has no
terminal toggle. Paired devices open the same chat through the Mac.

Existing sessions attached to a local worktree move to their own rows on
upgrade, keeping conversation, sharing choice and previews. The Claude entries
leave the **Cloud Agents** menu.

### Messaging

**To the agent.** `graftty team list` includes adopted cloud agents. Sends by
name or address go to a durable outbox, then to the session as `user.message`,
labeled with the sender. Running sessions accept messages. If the session is
waiting on an approval or has reached its budget, hold messages in order until
it can accept them. A send with an unknown outcome is not repeated; report it
as uncertain. Remove the reviewed inbox for Claude sessions, and deliver any
pending messages only after the user confirms.

**From the agent.** Give the session a custom tool, `graftty_team_send`, with a
recipient and a message. The relaying Mac validates each allowed call, sends
through the normal team path with the cloud agent as sender, and returns the
result. Handle each call once by event ID, across restarts. The tool can only
send messages. It cannot run commands, read files or start agents.

A session's tools can change only while it is idle, and an update replaces the
whole list. For an adopted discovered session, wait for idle, read the current
tools, append this one, and write back. Until then it can receive but not reply.
Never interrupt a session to add the tool. The update fails while a workflow run
is open even if the session is idle, so retry after the run ends.

**Trust.** Text from the cloud agent is untrusted agent output, as from any
peer. In the other direction, sessions using the `auto` permission policy treat
`user.message` text as user instructions, so a peer's message could influence
an approval. Label the sender, state in the message that it comes from another
agent and is not user approval, and document the limit. The label is not a
security boundary.

**Six-hour limit.** On AWS, a session needs user input after six hours of
autonomous work. Keep the existing warning and raise it on the row.

### Local checkout

**Check Out on This Mac** fetches the pushed branch and creates a normal local
worktree beside the cloud row. The two are separate worktrees. If the branch is
not on GitHub, say so. Do not start a local agent automatically.

### Removal

**Remove** confirms, then archives the session. Archiving is permanent and makes
the session read-only, so the confirmation says so. A running session must be
interrupted first, and the confirmation names that too. Archiving can fail or
end an open workflow run; warn about the run and keep the row on failure.
`graftty worktree remove` on a cloud row needs the user's approval on the host.
**(call)** Deletion is never offered. Removing a connection drops its rows from Graftty and leaves its cloud
sessions untouched.

### Mobile and paired Macs

The owning Mac publishes cloud rows only for connections with paired access
enabled, and only over the authenticated paired channel, not the web feed. New
fields are optional. Older clients must ignore or safely display these rows and
must not try to open a terminal. Turning sharing off removes the rows and closes
their chats. Mobile can pin, rename, chat and delegate through the Mac.

## Testing

Follow the repository's `@spec` and RED/GREEN process. Use a fake transport for
all provider calls; no test uses real credentials. Cover at least:

- Listing with pagination, partial failure, timeout and 429.
- Project matching, the no-repository group and duplicates across Macs.
- Discovery issuing no write requests.
- Pin, rank and name surviving restart and a failed refresh.
- Tool updates preserving existing tools, policies and configuration.
- Exactly-once handling of reply tool calls across a restart.
- Message order while an approval is pending, and uncertain sends.
- Unpushed base commits blocking delegation until confirmed.
- One row per schedule, including runs of an archived schedule.
- One permission covering later runs, and none granted by default pinning.
- Messages between runs reaching the latest session without starting a run.
- Conversation order and approvals across several runs.
- Failed starts, paused schedules and agents without an AWS role.
- MCP schedule tools: approval, project scope, no cap, and a repeated create.
- Older mobile clients decoding a feed with cloud rows.
- Sharing revoked while a paired chat is open.
- Migration of saved sessions and pending inbox messages.

## Suggested order

Each step can ship alone:

1. Cloud host store, discovery and rows with chat on Mac, with pin, rename and
   hide. Group scheduled runs under one row from the start.
2. Drag order, remove, branch and project assignment, and migration of existing
   sessions.
3. Paired devices.
4. Delegation from Mac, CLI and mobile, plus local checkout.
5. Two-way messaging.
6. Creating and editing schedules from the app, CLI and Graftty MCP, with memory
   and result delivery.

## Left to the builder

- Type names, storage format and where the cloud host store lives.
- The synthetic path and host ID formats.
- Whether events are polled or streamed, within the limits above.
- Exact wording and icon treatment, using the existing host label style.
