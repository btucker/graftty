# RFC: Compute Expansion for local agents

Draft for discussion · December 20, 2026

## Decision requested

**Compute Expansion** lets an agent use another computer to run a command
on a copy of its working files. The agent, its login, and the original
worktree stay in place. For example, while one agent runs a build locally,
another can run a test suite on a paired machine.

The goal is to let more agents make progress on one Mac while someone uses it.
First prove that repeating a remote command after a local edit is as convenient
as repeating it locally. Then add background execution and local overflow as
separate steps. The commands below are proposals.

## Explain the action when the user chooses it

A computer can host its own agent while running commands for another agent.
In **Remote Hosts**, offer **Use for Compute…** alongside **Start a New
Agent…**. Use the actual command name in approvals, activity, and results.
The choice applies to one command at a time.

In the [interactive device study](../../design/remote-hosts-and-runs.html),
choose **Compute** and run the example. While the build runs, choose
**New agent** and start a second session. The same Studio Mac now appears
once with two activities. Switch to **iPhone** to follow the work.

| User action | What stays put | What the other device does |
| --- | --- | --- |
| View and reply on iPhone | The agent and files stay on their computer. | The phone displays the conversation and sends replies. |
| Use Studio Mac for compute | The agent and original worktree stay on MacBook Pro. | Studio Mac runs a command on a copy and returns the result. It needs no agent login for that job. |
| Start an agent on Studio Mac | The existing agent and local edits stay on MacBook Pro. | Studio Mac starts another agent with its own sign-in and worktree. |

In **Remote Hosts**, describe what each computer is doing for the current
project. When the user chooses an action, show where the agent stays, which
files leave, and what comes back. Use the same language in the approval
for a CLI request. The diagram in the study explains the difference between
actions. It need not appear on every run.

Keep **Settings → Devices** focused on connections and access. Separate
computers this Mac can reach from devices that can reach this Mac. A device
can appear in both groups. Leave cloud accounts under **Agents**. Defer a
separate Runs tab, host policies, and concurrency controls until people need
to change automatic placement.

### What the screens need from the host

Connection state belongs to the paired device. Setup and source access belong
to a project on that device. A connected Mac can be ready for one project and
missing dependencies for another. A busy runner keeps its project access.

The CLI, review sheet, and paired devices need the same placement decision
and reason. The coordinator can preview a choice without reserving it. Check
the destination, inputs, and capacity again when the user confirms. If an
explicit choice no longer works, show the problem before sending files.

For queued overflow, record the destinations the user approved at submission.
Intersect that list with current grants when dispatching. Removing access
prevents new transfers. Adding a runner later cannot send an earlier snapshot
there. Show running work separately because revoking access cannot recall
files already sent.

## First release: run the current worktree remotely

```sh
graftty remote run -- pnpm test:e2e
```

With one approved destination for the project, that is the entire workflow.
With several, pick a host by the exact name or device ID from the existing
`graftty remote hosts` command.

```sh
graftty remote hosts
graftty remote run --host linux-2 -- pnpm test:e2e
graftty remote run --host linux-2 -- pnpm test:e2e -g 'checkout flow'
```

The second run reuses the remote checkout and its dependency cache. There
is no separate checkout, sync, or cleanup command for the caller.

### Proposed help

```text
OVERVIEW: Sync the current worktree and run a command on a paired host.

USAGE: graftty remote run [--host <name-or-id>] [--dry-run] -- <command> [<arg> ...]

OPTIONS:
  --host <name-or-id>   Choose a paired host. Omit for a single approved destination.
  --dry-run             Show the destination and file changes without copying or running.
  -h, --help            Show help information.
```

Keep `--host` consistent with `remote placement create` and `remote skills sync`.
[`worktree add --remote`](../../cli.md) creates a worktree using the destination's
Git state. Here the source is always the caller's tracked worktree. Reuse the
existing origin matching rules to find the registered destination project.
If the match is ambiguous, require the user to resolve it before copying.

Resolve the destination before any transfer. Pin the paired device identity
for the run. Check the user's grants for the project, command, and destination
every time. Pairing alone grants no permission to copy code or run commands.
Keep [remote approvals](../../cli.md#remember-remote-approvals-on-mac) for
file copies and worktree launches separate from approval to execute code.

| Invocation | Behavior |
| --- | --- |
| First use without an approved host | Point to `graftty remote hosts` and ask for `--host` to request approval. |
| One approved host | Use it. If disconnected, suggest `graftty remote reconnect <name-or-id>`. |
| Several approved hosts | Require `--host`, even if only one happens to be online. |
| Explicit `--host` | Use that host or fail. Never switch hosts or run locally. |

If the choice is ambiguous, list the candidates without echoing command
arguments that might contain sensitive data.

```text
Two approved hosts for this project: linux-1, linux-2.
Choose one by placing --host linux-2 before the -- separator.
```

### What crosses the connection

1. Resolve the worktree from the caller's directory. Capture its exact `HEAD`
   and the path relative to the worktree root. A call from `apps/web` runs in
   `apps/web` on the runner. No branch name or remote path is required.
2. Lock a dedicated checkout for this worktree and host. If it is in use,
   report the busy host and stop. Never sync over a running command or a
   checkout someone edits by hand.
3. Check out the base commit, including approved unpushed history if needed.
   Apply an incremental, one-way sync of the working files. Include deletions
   and approved new files. Keep the runner's Git metadata and dependency caches
   intact. Verify the inputs before starting. Release the lock on setup failure.
4. Run the command with the runner's prepared environment. Keep the caller's
   shell environment and credentials local. Release the lock after the process
   stops. Show the remote directory so the caller can retrieve a file with
   [`graftty host cp`](../../cli.md#copy-a-file-between-hosts) before the
   next sync replaces it.

Use `rsync` where the connection supports it. A paired Graftty connection
can lack shell access over SSH. The implementation must declare its transport
requirements up front and fail before transfer if the host lacks them.
`--dry-run` reports the resolved host, base, relative directory, included
changes, deletions, and missing prerequisites without modifying the runner.

### What the shell sees

Require `--` and a command. If either is missing, show the usage line
before connecting. Pass the remaining arguments unchanged. That includes the
child's `--help`, `--json`, and any further `--`. A local pipe stays local.
To evaluate a pipeline on the runner, request a shell explicitly.

```sh
graftty remote run -- pnpm exec playwright test --reporter=json > report.json
graftty remote run -- sh -c 'pnpm build && pnpm test:e2e'
```

Wait by default. Stream the child's stdout and stderr separately. Keep
Graftty progress on stderr and suppress routine progress when stderr is
redirected. Return the child's exit status. On a Graftty error, exit nonzero
and prefix the diagnostic with `graftty remote run:`. The first release supports
noninteractive commands with closed stdin and no terminal allocation.

Ctrl-C requests cancellation of the remote process group. A lost connection
can leave the command running. Distinguish a setup failure from an unknown
outcome in the diagnostic. In the latter case, show the host and checkout,
keep the checkout locked while the process runs, and never retry automatically.

## Next step: let the agent go idle

Add `--async` when Graftty can retain outcomes and deliver them to the
originating agent. Keep foreground execution as the default. Use the same
flag names as `worktree add`, with `--wait` as the explicit foreground form.

```sh
graftty remote run --host linux-2 --async -- pnpm test:e2e
```

```text
Job 482 accepted on linux-2 for snapshot A.
Check progress with graftty job status 482.
```

The CLI saves a submission ID before sending the request. Graftty returns
the job ID once it has saved the request and captured the inputs. If the
reply is lost, retrying that submission retrieves the same job. A successful
submission says nothing about the test result. When the command finishes,
Graftty messages the same agent.

```text
Job 482 failed on linux-2 in 46s. Two tests failed.
Tested snapshot A. The working copy has changed since submission.
Read the failures with graftty job logs 482.
```

`graftty job cancel 482` requests cancellation. Job IDs resolve on the
coordinator, so follow-up commands need no host argument. Reserve `--json`
before the separator for structured submission and status records. On Mac
and paired mobile devices, the worktree shows the same job, placement reason,
output, and cancellation control. Closing a view leaves the job running.

## Later: let local work overflow to runners

Reserve `graftty run -- pnpm test:e2e` for local-first placement. A project
could allow one E2E suite per host across all its worktrees. The first suite
runs locally. A second suite can use an approved runner. With both slots
occupied, the next suite queues. Unit tests can continue independently.

Start with a shared concurrency limit. Add resource estimates only if that
limit leaves the Mac overloaded or runners idle. Commands outside Graftty
still bypass the limit. Measure how often that happens before considering
shell integration.

### Five agents ask to build at once

Suppose a Mac has room for one more build after reserving capacity for the user
and active agents. Five requests arrive before the next CPU sample. A scheduler
that checks only the last sample could start all five.

Graftty admits one job locally and records its reservation before considering
the next request. It assigns two jobs to eligible runners with spare capacity.
The other two wait. All five agents can keep editing or go idle. As soon as a
job finishes, Graftty releases its reservation and rechecks the queue.

The same agent might run a small test locally a minute later. Placement lasts
for one job. The agent keeps its login, conversation, tools, and Git checkout
throughout.

### How automatic placement would work

A host can run an agent, execute jobs, or do both. An environment describes
the tools, dependencies, isolation, and limits available to a job on that host.
A compute provider supplies capacity, which several hosts may share.

The host that owns the working copy coordinates each job. The execution host
makes the final admission decision because several coordinators may request
the same resources at once. Where hosts share a hard quota, one authority
must reserve capacity for the whole pool. Utilization samples alone cannot
prevent two hosts from claiming the last slot. Start with independently
budgeted runners until a provider can enforce shared reservations.

1. **Check eligibility.** Match the project's approved destinations, platform,
   architecture, toolchain, and required services. A Linux test pass cannot
   certify a macOS build. Reject an impossible request with the reason.
2. **Protect local capacity.** Estimate CPU, peak memory, and disk demand from
   the project configuration or recent comparable jobs. Use conservative
   estimates for unfamiliar commands. Include memory pressure and resources
   promised to jobs that have yet to appear in telemetry. Count each allocation
   once. Reserve capacity for interactive use and agent activity first.
3. **Prefer local execution.** If the job fits, reserve its resources and run
   it locally. Otherwise compare eligible runners. Check the environment's
   limits, host load, and any shared provider quota or budget. A quiet VM
   can still belong to a saturated pool. Refresh missing or stale observations
   before admitting more work.
4. **Reserve before transfer.** The chosen host checks capacity and records
   the reservation in one operation. If another job took the space, reconsider
   the remaining candidates. Limit concurrent transfers. If setup stalls,
   expire the reservation and reject late starts. Once execution starts,
   keep the reservation until the runner confirms the process has stopped.
5. **Queue when busy.** Recheck on completion and fresh capacity reports.
   Give older requests priority among jobs that fit. Show the blocking resource
   and let the requester cancel. Never broaden destination permissions to
   shorten a wait.

### Execution affinity

When local execution would crowd out other work, choose the runner with the
earliest expected finish. These illustrative estimates explain why a busy
runner can win.

| Runner | Wait | Sync | Setup | Run | Total |
| --- | ---: | ---: | ---: | ---: | ---: |
| Previous runner with a warm cache | 30 s | 1 s | 0 s | 12 s | 43 s |
| Idle runner with a cold cache | 0 s | 15 s | 90 s | 60 s | 165 s |

Track affinity by worktree and compatible environment. A replacement agent
can reuse the same cache. Invalidate estimates when the toolchain, dependency
lockfile, or build configuration changes. Reconsider queued jobs if the
estimated wait grows or local capacity returns.

Release compute as soon as the job stops. Retain reusable files and caches
within a disk budget and idle timeout. An evicted cache costs time. Losing a
required database changes the meaning of the test. Jobs that depend on live
state need an explicit binding to that environment or a setup step that
recreates it. Defer such bindings until jobs can own long-running services.

## What a result proves

A job tests the source captured at submission. If an agent submits A and
edits two files while it waits, the compiler must never read one file from A
and the other from B. The same rule applies on the local host.

- Limit concurrent scans and disk space for queued snapshots on the local
  host. If capture exceeds that budget, return a busy response before
  accepting the job. Keep accepted snapshots available until the job ends.
- Record the base commit and a manifest of paths, content hashes, executable
  bits, and symlink targets. Include deletions and approved new files.
  For partially staged files, capture the working copy as it appears on disk.
  Commands that depend on the original Git index stay outside this first
  release. Retry or fail capture if inputs change during the scan.
- Let users approve source transfer per project and destination. Show the
  included paths before first use. Exclude ignored files by default. Require
  explicit inclusion for new inputs outside the approved paths. Keep machine
  credentials, agent profiles, and Git configuration out of the transfer.
  Report missing inputs and unsupported repository layouts before execution.
- Reuse the exact base commit on the runner if available. Otherwise require
  separate approval for the necessary Git history. If approval is missing,
  stop before copying. Transfer only missing approved content. Verify the
  base and manifest in a private checkout before running the command at
  the requested relative directory. Preserve Git operations that builds
  need, such as `git rev-parse --show-toplevel`. Avoid a network copy locally.
- Keep build caches separate from source. Follow the build tool's locking
  rules. For example, [`scripts/swiftpm`](../../../scripts/swiftpm) serializes
  access to its shared build directory. Include that wait in placement costs.
- Return logs and exit status. Keep generated files in the job workspace.
  Background jobs can retain selected artifacts for later download. Never
  overwrite newer local edits. If Graftty cannot verify the current inputs,
  label the comparison unknown.

A live mirror can reduce transfer time later. It still needs a fixed snapshot
for each job. Starting with one writable checkout avoids merge conflicts and
keeps Git history under the agent's control.

## Background jobs survive a disconnect

The coordinator records the job ID, requesting session and assignment,
snapshot ID, command arguments, environment, and placement. The runner saves
the job ID before starting the process. A retry with the same ID and inputs
returns the existing record. Reusing an ID with different inputs fails.

| Event | Expected behavior |
| --- | --- |
| The start reply is lost | Query the same runner by job ID. Keep the outcome unknown until reconciled. A disconnect alone never triggers a second execution. |
| The agent goes idle | Save the result and wake the originating session through its supported delivery path. Deduplicate notifications by job ID. |
| The agent closes or the assignment changes | Keep the result on the worktree for review. A replacement agent does not inherit the previous agent's messages. |
| The Mac sleeps during remote execution | The runner retains the outcome and bounded logs. The coordinator reconciles outstanding jobs on reconnect. |
| The user cancels | Remove queued work or ask the runner to stop the process group. Report cancellation only after confirmation. Preserve a result that won the race. |

Only an authorized runner can return a result for its assigned job. Treat
output as data. Keep the completion message short and let the agent fetch
logs on demand. Release reservations on setup failure or confirmed process
exit, independently of message delivery.

## What Graftty can reuse

The [placement planner](../../../Sources/GrafttyKit/Placement/HostPlacementPlanner.swift)
already evaluates Linux host telemetry. The [placement ledger](../../../Sources/GrafttyKit/Placement/HostPlacementLedger.swift)
records worktree admissions. Job scheduling needs local Mac measurements and
shorter reservations that end when a command stops.

[Project history transfer](../../../Sources/GrafttyProtocol/ProjectHistoryCopy.swift)
provides chunk transport. The [runner setup flow](../../remote-runner.md)
exports local branches and tags, including unpushed commits. Job transfers
need a narrower export scoped to the approved base and manifest.
The [team delivery pipeline](../../../Sources/GrafttyKit/Teams/TeamDeliveryPipeline.swift)
provides a starting point for waking agents. The runner only needs permission
to execute assigned jobs and return their results.

## Where managed services fit later

A provider can supply machines, manage an agent session, or do both. Keep
these choices independent where the provider permits it.

- [exe.dev](https://exe.dev/docs/what-is-exe) offers persistent VMs with
  shared capacity. [boat.dev](https://docs.boat.dev/quickstart) supports
  starting and resuming sandboxes. Either could supply execution capacity.
  Provisioning would require explicit spending limits and cleanup rules.
- A build runner needs no model login. To host an agent on a fresh machine,
  first verify that the requested account can start a session there. A
  persistent profile or an approved [provider credential profile](https://docs.boat.dev/ai-credentials)
  could meet that need. Copying an agent's login into job snapshots is out
  of scope.
- Graftty's [Codex Cloud and Claude Managed Agents integrations](../../agents.md)
  use provider sessions. Their team inboxes currently require review before
  forwarding a message. Automatic jobs need a way to capture the session's
  actual checkout and authorization to deliver results or start a billable
  turn. [Claude's self-hosted sandboxes](https://platform.claude.com/docs/en/managed-agents/choosing-an-environment)
  offer one possible way to connect a managed session to a runner.

## How we would test the proposal

Replay the same edit, build, and test sequence across increasing numbers of
local agents on one Mac. Compare today's direct commands, a local queue with
reservations, and that queue with one paired runner. Repeat with warm and
cold caches. Record idle and editing memory per agent before adding builds.

The primary measure is how many agents complete an edit and test cycle in a
fixed interval while the Mac meets a preselected input latency limit. Record
95th percentile input latency, memory pressure, job wait, transfer volume,
and time to result. If queueing alone gives the same throughput, reconsider
the cost of remote execution. If agent memory dominates, moving builds will
have limited effect.

For the foreground command, test a run from a subdirectory, quoted arguments,
child flags, output redirection, a nonzero exit, Ctrl-C, and an offline host.
Check that a second run drops deleted files and preserves the dependency cache.

Before enabling automatic placement, exercise simultaneous submissions, edits during
capture and execution, stale telemetry, a missing cache, and disconnects
before and after process exit. Verify that no job runs twice, no result
claims to cover newer edits, and no source reaches an unapproved runner.

## Questions for review

1. Which latency limit and workload best represent a Mac someone is actively
   using while several agents work?
2. Should the first release require SSH and `rsync`, or support every paired
   runner through Graftty's existing transfer channel?
3. What should the user approve when an agent adds a new file under a path
   previously cleared for remote execution?
