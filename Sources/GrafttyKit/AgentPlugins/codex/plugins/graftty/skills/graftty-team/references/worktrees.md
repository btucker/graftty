# Worktree operations

## Creation options

Use `graftty agent add <name> --prompt-stdin --json` to create a worktree and its agent, or pass `--worktree <existing-name-or-path>` to add an agent to a tracked checkout.

- `--provider claude|codex|antigravity` overrides the destination host's Default agent. Without either choice, the host starts the first installed agent in the order Codex, Claude, Antigravity. If none is installed, launch fails with a message that explains how to choose one.
- `--base <ref>` selects the new branch's starting revision. It is incompatible with `--worktree`; `--base HEAD` includes committed changes only.
- `--prompt-stdin` conflicts with `--prompt`. Use stdin for dynamic task text.
- Creation is asynchronous. `--wait` waits for a new worktree to accept the launch, not for task completion.
- `--timeout <seconds>` bounds `--wait`, defaults to 300, and does not cancel accepted creation.
- The JSON response retains the managed identity, assignment ID, operation ID, and worktree. Use `graftty worktree status <operation-id>` for a new worktree's Git/hook progress.

The initial task is retained in the managed record for recovery. Confirm native-agent reachability before relinquishing the delegated scope. A new worktree's primary agent stays open for ongoing work, even when another agent created it. It reports a finished task to its creator with `graftty team send` and keeps the session available. Only additional agents added by CLI agent-launch commands to an existing worktree use `graftty agent finish` and the parent's explicit `graftty agent close --completion` for assignment cleanup, as described in the [team skill](../SKILL.md).

The lower-level `graftty worktree add` remains available for explicit branch selection with `--branch` and `--existing`. `graftty pane add --command` creates an ordinary terminal running a specified shell line. These commands are not the preferred agent-creation path.

## Another local project

Pass `--project` with the exact name of a Git project tracked in Graftty or the path to its main checkout. Use an absolute path if multiple projects share a name. Start a relative path with `./` or `../`, or include a directory separator.

To register a project first, run `graftty project add '<repository-path>'`.

```sh
graftty agent add fix-api --project '/Users/me/src/api' --provider codex --prompt-stdin --json <<'GRAFTTY_API_TASK'
Fix the API pagination tests.
GRAFTTY_API_TASK
```

The command works from any directory. With `--project`, `--base HEAD` refers to the destination project's main checkout. Use `--project` with `graftty worktree add` when you need `--branch`, `--existing`, or `--command`.

To confirm the agent is reachable, pass the returned absolute worktree path to `graftty team members --worktree '<worktree-path>' --json`. Copy the exact address from that roster for follow-up messages. A Codex agent's address changes when its first turn starts, so copy it after that.

## Another Mac

The compatibility command `graftty worktree add <name> --agent <codex|claude|antigravity>` accepts `--remote '<Mac-name-or-device-ID>'` over an active control connection. Over MCP, pass `remote` to `agent_add`. Both hosts must support remote creation. The destination defaults to the caller's Git origin; equivalent GitHub/GitLab SSH and HTTPS URLs match. Use `--project '<destination-name-or-absolute-repository-path>'` for another project, missing origin, or ambiguous matches, including calls outside a worktree.

If the host has no checkout of the caller's origin, Graftty sets up the project there before creating the worktree. It copies committed branches and tags, including unpushed commits, with the Git author, agent skills and plugins, and installs the agent you name if it is missing. For Claude it can also copy your preferences and global `CLAUDE.md`. Do not clone the project over SSH first. Setup can take minutes and continues after a timeout. If `agent_add` returns `pending`, call it again with the same arguments and the returned `operationID`. With the CLI, run `graftty worktree status <operation-id> --remote '<host>'`. Setup never runs for an explicit `--project`, and it needs a connection opened from this Mac.

If the host has no Git sign-in of its own, its `git fetch` and `git push` for `origin` go through the launching Mac while it is connected. The Mac accepts pushes only to the branches launched from it, never the default branch, deletions or force-pushes. This needs an origin match, so a launch with `--project` does not set it up.

Branches and `--base` resolve on the destination; `--base HEAD` uses its main checkout. Setup does not copy remote-tracking branches, so on a first launch use a local branch such as `main` as the base, not `origin/main`. Once the project exists there, later launches transfer no local commits. Uncommitted edits are never transferred.

From your tracked worktree, send a follow-up to the full returned `graftty-mac://...` address. This gives the child your cross-Mac reply address. Local roster paths cannot route replies across Macs. After timeout or lost acknowledgement, inspect the destination roster and worktrees before retrying.

## Recover launch failures

Inspect `git worktree list` and the roster before retrying creation. Failed hooks may leave directories behind; do not recreate or automatically delete them. Diagnose registration if Git lists a worktree that Graftty does not.

For an existing worktree with no suitable agent, use:

```sh
graftty agent add reviewer --worktree '<worktree-name>' --provider codex --prompt-stdin --json <<'GRAFTTY_AGENT_7F3A91C2'
<task>
GRAFTTY_AGENT_7F3A91C2
```

The host opens a closed worktree as needed. The agent starts even if its views are not selected. Its initial task belongs to its managed record and is not delivered to another agent sharing the same provider. Use the exact native messaging ID after startup.

Use `graftty agent show <managed-id>` to [inspect the agent's work](../SKILL.md#inspect-another-agents-work). To browse the worktree's panes directly, run `graftty pane list '<worktree-name>'` and use the 1-based pane ID with `graftty pane show '<worktree-name>:<id>'`. `graftty pane send` writes directly to the PTY with no inbox or consent layer and presses Return by default. Run `graftty pane send --help` before using it. Use team messages for coordination.

## List worktrees

Inspect tracked worktrees across the local host and directly connected paired Macs:

```sh
graftty worktree list
graftty worktree list --json
graftty worktree list --json --git
graftty worktree list --project '<project-name-or-path>' --local-only
graftty worktree list --remote '<Mac-name-or-device-ID>' --json
```

- `--json` returns `hosts[]` (with reachability status) and `worktrees[]` (status, brief, PR/CI, Attention items, blockers, active agents, and optional git summaries).
- `--git` adds bounded dirty, divergence, and changed-file summaries for local on-disk worktrees.
- `--remote` and `--local-only` are mutually exclusive.

## Remove a worktree

Removal keeps the branch. Pinned targets require `--pinned`; dirty files separately require `--force`. Remove pinned roles only when retiring them is authorized; do not unpin to bypass the guard. The default-branch checkout cannot be removed.

Pass `--dry-run` to evaluate removal guards (main checkout, pin, in-flight operation, uncommitted or untracked files, optional `--if-merged`, and active agent count) without waking or deleting the worktree. Pass `--if-merged` to refuse removal unless the branch has a merged PR or `HEAD` is an ancestor of the repository's default branch. Pass `--json` for machine-readable output.

```sh
graftty worktree remove feature-auth --dry-run --if-merged --json
graftty worktree remove feature-auth --if-merged
graftty worktree remove feature-auth
graftty worktree remove release-manager --pinned
```

Removal ends everything running under the worktree's terminals. It leaves processes that detached from them, such as background servers, and prints their PIDs (`remaining_processes` with `--json`). End the ones your work started with `kill <pid>`. Ask before ending one you don't recognize, because other worktrees can depend on it.

## Reconnect a paired Mac

On the viewing Mac, run `graftty remote reconnect '<host-name-or-id>'`. From a shell on the host, use `graftty remote reconnect-client '<viewer-name-or-id>'`; this requires a working control channel and support on both Macs. Use exact paired names or device IDs. Targeting errors list connected viewers.

Graftty must be running; a current worktree is unnecessary. Success acknowledges the request. Check the viewing Mac's Remote Hosts sidebar for status and pair again if needed. Preserve queued messages; reconnect does not resend them.
