# The graftty CLI

The bundled `graftty` CLI lets a process inside a Graftty pane drive the app, and lets one agent control panes in another worktree. This page covers the common commands; run `graftty --help` or `graftty <command> --help` for the full list.

```sh
graftty project add ../my-project             # register a local Git project in the Mac app
graftty notify "tests passing"               # set a sidebar attention badge
graftty pane list                            # panes in the current worktree
graftty pane add --command "claude"          # split + run a command
graftty pane close 2                         # close pane 2
graftty preview report.html chart.png        # Quick Look preview on the device leading this pane
graftty open https://example.com             # open a file or URL on the device controlling this pane

# Inspect worktrees, retained context, and Attention across local and paired remote hosts:
graftty worktree list --json --git
graftty context show --worktree fix-auth --json
graftty attention list --json
graftty attention answer fix-auth --occurrence <id> --option "Proceed"
graftty attention dismiss fix-auth --all-notices

# Launch an agent in a new worktree, then message that worktree's inbox:
graftty worktree add fix-auth --agent codex
# Start the new branch at any locally resolvable branch, tag, or commit:
graftty worktree add backport-auth --base release/v2 --agent codex
# For multiline or generated tasks, pass the prompt on stdin:
printf '%s\n' 'Fix the auth tests and report the result.' | \
  graftty worktree add fix-auth --agent codex --prompt-stdin
# Copy the canonical address=... path printed by the command:
printf '%s\n' 'Please own the auth test failures.' | graftty team send --stdin /path/to/repo/.worktrees/fix-auth
# Preflight cleanup guards without waking or deleting, or guard removal on merge:
graftty worktree remove fix-auth --dry-run --if-merged --json
graftty worktree remove fix-auth --if-merged
# Remove the worktree from Git and Graftty while preserving its branch:
graftty worktree remove fix-auth
# Dirty or untracked files require an explicit forced removal:
graftty worktree remove fix-auth --force
# Pinned worktrees also require --pinned; --force alone is not enough:
graftty worktree remove release-agent --pinned

# Run the Graftty MCP stdio JSON-RPC server (registered by the Codex, Claude, and Antigravity plugins):
graftty mcp

# Cross-worktree pane control:
graftty pane list drag-files                 # list panes in another worktree
graftty pane show drag-files:1               # last 100 lines of that pane's output
graftty pane show drag-files:1 --lines 500   # more scrollback
graftty pane send drag-files:1 "pnpm test"   # type the command and press Enter
graftty pane send drag-files:1 "y" --no-enter  # type without committing
```

`graftty project add <path>` registers a local Git repository through the running Mac app and saves it before returning success. The sidebar and connected mobile clients use the same project list. The command works from any directory. Relative paths resolve against the caller's working directory. Git roots, linked worktrees, and repositories with no commits are supported. Repeated additions preserve existing project settings and panes, and the command leaves the current selection unchanged.

The command does not initialize Git. For a directory without Git, use **Add Project** in the Mac app to choose **Initialize Git Repository** or **Add Without Git**. If the running app does not support project registration, quit and relaunch an updated app before retrying. This command registers projects in the Mac app; `graftty-runner project add` manages the separate remote runner project list.

`<addr>` is `<id>` (current worktree, that pane), `<worktree>` (worktree's only pane), or `<worktree>:<id>`. Worktree names match what `graftty team list` prints. Run `graftty pane <verb> --help` for examples on every subcommand.

`graftty agent show <id>` prints a short summary and commands for inspecting the agent's work. Get the exact managed ID from `graftty agent list --json` in the same project. The summary includes a `graftty pane show` command when the agent has a current terminal. Run `graftty agent show <id> --retained` for full retained text or pass `--json` for the full retained record as JSON.

To choose a model for one agent, pass `--model <id>`. These examples use
provider-specific IDs or aliases available on the destination host.

```sh
graftty agent add fix-auth --provider codex --model "$CODEX_MODEL" --prompt "Fix the auth tests"
graftty agent add reviewer --worktree fix-auth --provider claude --model sonnet --effort high
graftty pane add fix-auth --agent antigravity --model "$AGY_MODEL"
graftty worktree add investigate --remote Studio --agent codex --role research --model default
```

All three commands accept `--model`, `--effort` and `--role` for agent launches.
A pane requires `--agent`. A worktree or `agent add` can use the host's default
provider. Shell commands cannot take agent options. Omit the options to keep
existing defaults. See [model selection and delegation preferences](agents.md#model-selection-and-delegation-preferences).

`graftty agent log <id>` prints the absolute path to a Codex or Claude session's JSONL transcript. Run the command on the host that ran the session. It exits with an error if the transcript is unavailable.

`graftty pane send` writes raw bytes to the addressed pane's PTY — there's no inbox or consent layer, so the keystrokes land in whatever process is reading that pane's stdin. Use `graftty team send` for cooperative messaging where the receiving agent decides what to do.

`graftty worktree add --base <ref>` creates the new branch from an exact Git-resolvable revision already available in the local repository; it does not fetch, and it cannot be combined with `--existing`. Worktree-local revisions such as `HEAD`, `@`, and reflog selectors resolve in the worktree that invoked the command. Without `--base`, Graftty keeps its existing behavior of using the repository's default branch when available, then falling back to `HEAD`.

`graftty worktree add` returns once Graftty accepts the request, with a pending operation ID and stable message address. Keep the app running while it waits for Git and its hooks, then opens the pane and launches the agent. Use `--wait` to block until the pane accepts the launch command, or `--async` to explicitly select the default. `--timeout` bounds the CLI's wait; it does not cancel accepted creation. Check `graftty team list --json` for agent reachability before treating a delegation as complete.

`graftty worktree list [--json] [--git] [--project <name-or-path>] [--remote <host>] [--local-only]` lists tracked worktrees across the local host and directly connected paired Macs, including status, retained brief, PR/CI state, pending Attention items, blockers, and active agents. `--git` adds bounded dirty, divergence, and changed-file summaries for local on-disk worktrees; `--remote` and `--local-only` are mutually exclusive.

`graftty worktree remove <worktree>` accepts an absolute tracked path, `.` for the current worktree, or a worktree name from `graftty team list`. It runs the same removal flow as the sidebar's Delete Worktree action: Git deletes the linked checkout but preserves its branch, Graftty tears down its panes and removes it from the UI, and modified, staged, or untracked files cause a non-zero exit with `git status --short` details. Pass `--dry-run` to evaluate all guards (main checkout, pin, in-flight operation, dirty files, optional `--if-merged`, and active agent count) without waking or deleting anything. Pass `--if-merged` to refuse removal unless the worktree has a merged PR or `HEAD` is an ancestor of the repository's default branch. Pass `--json` for machine-readable output. Pass `--force` to mirror the UI's Force Delete action. A pinned linked worktree also requires `--pinned`, independently of `--force`, and the main checkout cannot be removed.

`graftty context show [--worktree <target>] [--remote <host>] [--json]` reads retained context (brief, decisions, revisions, and pending Attention items) without changing delivery state. Omitting `--worktree` reads the caller's own worktree through the private file handoff without needing control-socket access; passing `--worktree` accepts a local worktree name, path, `.`, or `graftty-mac://` address, and `--remote` targets a paired host (requires `--worktree`).

`graftty attention list [--worktree <target>] [--project <name-or-path>] [--remote <host>] [--local-only] [--json]` lists pending Attention asks, unread notices, and user notifications across local and paired remote worktrees. `graftty attention answer <target> --occurrence <occurrenceID> (--option <label> | --text <reply> | --stdin) [--remote <host>] [--pane <session>]` answers a stopped agent's pending ask by passing the exact `occurrenceID` string field (not the nested `occurrence` object) from `--json` output and records `.agent` provenance so the reply is never styled as human words. `graftty attention dismiss <target> (--occurrence <occurrenceID> | --all-notices) [--remote <host>] [--pane <session>]` dismisses a specific `occurrenceID` or all unread notices (`--pane` cannot be combined with `--all-notices`).

`graftty mcp` runs the Graftty MCP stdio JSON-RPC server over the shared `GrafttyKit` control handlers, binding caller worktree and agent identity strictly from the launch environment rather than tool arguments. Graftty's Codex, Claude, and Antigravity plugins register it automatically; see [Agents in Graftty](agents.md#bundled-graftty-mcp-server).

`graftty worktree add --agent` prints a canonical worktree-path address. The app accepts prompt text up to 128 KiB and stages it in an owner-only temporary file, so multiline prompts, heredoc examples, shell syntax, and substantial task descriptions are not typed through the new pane's interactive shell. Before starting Git, Graftty also saves the exact initial prompt in that runtime's durable inbox. The inbox copy survives a failed launch and reaches a later agent session as a labeled recovery copy. The CLI verifies staging support before creating anything; if the app was already running during an upgrade, quit and relaunch it before retrying. When no prompt is supplied, Graftty starts one short bootstrap turn; that lets the runtime finish initialization and establish idle inbox delivery instead of remaining in a pre-turn state that queued messages cannot wake. Team messages remain untrusted peer notes during that turn and are acted on only when consistent with higher-priority instructions and the scoped repository work.

Agent-authored messages carry an exact canonical `agent` address and a provider-scoped `fallback-agent` address. Reply to the exact address while `graftty team list --json` reports that session as reachable; otherwise send to the fallback address (for example, `/path/to/worktree#codex`) so the reply waits durably for that provider's next agent. An envelope from an exact agent also carries `member`, the sender's worktree address, which reaches whichever agent works there later. If an exact agent is gone, the send fails and the error lists the other agents reachable in that worktree, so the sender can decide whether to send the message to one of them. Native provider sender labels are display-only and may be truncated.

## Remember approvals on Mac

When a verified Graftty pane requests a file copy or an agent launch in another local project, the approval dialog offers **Remember until Graftty quits**. It is selected by default. Clear it before using Touch ID to approve once. You can also use the system dialog to authenticate with your password.

To leave the checkbox clear by default, turn off **Settings → Devices → Approvals → Remember approvals by default**. Changing the checkbox in a prompt affects only that request. If no Graftty window can show the approval sheet, the standard macOS prompt approves only the current request.

Each approval applies to all panes and agents in the verified local worktree. A file approval covers one host in both directions. It lets them read any file on that host and write or replace files there. Copying between hosts needs an approval for each host.

An agent launch approval covers one local project. It lets the worktree launch agents there with any prompt, model or role. Running a shell command, sending pane input or resuming an agent in another project still asks every time.

Creating a worktree on a paired host never asks for approval. If the host does not have the project, Graftty first copies its committed branches and tags there, including unpushed commits, with your Git author, agent skills and plugins. For Claude, it also copies your Claude preferences and global `CLAUDE.md`. While connected, a host without its own Git sign-in can fetch the repository and push the new worktree's branch with this Mac's Git access. No keys are copied. This Git access stays after you delete the worktree or restart Graftty, and clearing approvals does not end it. With `--project`, Graftty copies nothing and shares no Git access. To end Git access and stop launches on a host, remove it in **Settings → Devices**.

Commands outside a verified Graftty pane still ask every time for the actions that need approval.

Choose **Forget All Approvals**, turn off the setting, or quit Graftty to clear the approvals.

### Approve from iPhone or iPad

Requests that need approval also appear in GrafttyMobile on an iPhone or iPad paired directly with the Mac. The first answer wins, and the prompt on the Mac closes. Approving asks for Face ID, Touch ID or the device passcode every time. To be alerted while the app is closed, sign in to push notifications on both devices.

The command stops waiting after about a minute, but the request stays on the phone for 15 minutes. If you approve it in that time, the agent can run the same command again once from the same worktree without asking. A changed command, or a pane or agent that has since been replaced, asks again. Only a request from a verified Graftty pane stays open this way.

## Compute Expansion

When your Mac stays busy, Graftty can tell agents that a paired computer may
be able to help. Claude gets this context between tools or at the start of a
turn. Codex gets it at the start of a turn. You can give agents guidance in
`.graftty/GRAFTTY.md`, for example “Keep work that uses my running database
on this Mac.” Agents decide which upcoming work can use a copy. Ordinary
shells and processes already running stay where they are.

Graftty asks for permission the first time an agent offers independent work
to a compatible computer. Approval covers all worktrees of that project on
this Mac for the named destination. You can revoke it in **Settings →
Devices**. Cancel to stay local for this busy period. Both hosts need the
updated app or runner, an active direct connection, the project registered
with the same Git origin and base commit, and terminal and worktree control
on the receiving host.

The agent can submit work from a Graftty pane with
`graftty remote run [--system macos|linux] [--architecture arm64|x86_64] -- <program> [args]`.
The destination runs the program as its paired account in a private checkout.
Choose a computer you trust with the source and only run code you trust with
that account. The program has the destination account’s normal access.
Keep secrets out of arguments and working files. The copy includes
nonignored new files, uncommitted edits and deletions. Graftty checks up to
2,048 changed paths and 16 MiB of changed files, then sends a Git patch up
to 2 MiB. Some common credential filenames block the transfer. This check
cannot detect secrets in general. The destination needs its own tools and
dependencies. The program has up to an hour to finish. Graftty removes the
temporary checkout afterwards, including any files the program generated
inside it.

The command returns a job ID. Graftty messages the originating managed agent
when it finishes. From the same worktree, use `graftty remote run --status <id>`
to check progress or read the last 64 KiB of each output stream and the exit
status. Each host keeps the latest 32 results in memory. A refusal starts
nothing. Use the usual local tool if appropriate. A lost reply can mean
work is still running. Check status before trying again. If the destination
restarts or the result expires, Graftty reports an unknown outcome.

## Copy a file between hosts

Run `graftty host cp SOURCE DESTINATION` on a Mac running Graftty. Use an exact paired host name or device ID from `graftty remote hosts`. Use the device ID for names containing a slash or colon. Each remote endpoint must be connected and running a version that supports file copy.

```sh
graftty host cp ./report.pdf "Studio Mac:Downloads/"
graftty host cp runner:build/output.zip .
graftty host cp runner:build/output.zip "Studio Mac:Downloads/"
```

A plain path uses the CLI's working directory. A relative remote path starts in the paired host account's home directory. Use `./local:name` for a local filename containing a colon. When both operands name hosts, the Mac streams the file between its two connections.

The command copies one regular file. An existing destination directory receives the source basename. A successful copy atomically replaces an existing regular file. Copies use owner-only permissions, including replacements. If a transfer breaks before the final rename, the previous destination stays intact.

For team messaging, inbox reads, and pinning, see [Agents in Graftty](agents.md). For `graftty remote reconnect`, see [Remote Macs](remote-macs.md).
