# RFC: Keep more agents local by offloading builds and tests

Draft for discussion · December 20, 2026

## Decision requested

Keep agent sessions and their working copies on the local host. Let each agent
submit a build or test as an asynchronous job. Run it locally if the host can
stay responsive. Otherwise, send the same inputs to an approved runner and
deliver the result to the requesting session.

The goal is to increase the number of agents that can make progress on one Mac
while someone uses it. A faster build helps only if the Mac stays usable and
other agents can still work.

Start with local execution and already paired runners. Defer automatic purchase
of compute, session migration, and support for long-running services.

## Five agents ask to build at once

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

## What an agent sees

This example shows a proposed CLI for a project that allows Linux tests.

```sh
graftty run -- scripts/swiftpm test
```

```text
Job 482 accepted for snapshot A
Local capacity reserved for active work. Queued for linux-2.
```

The CLI saves a submission ID before sending the request. Graftty returns
the job ID once it has saved the request and captured the inputs. If the
reply is lost, retrying that submission retrieves the same job. The agent
can stop its turn. When the job finishes, Graftty messages the same agent.

```text
Job 482 failed on linux-2 in 46s. Two tests failed.
Tested snapshot A. The working copy has changed since submission.
Read the failures with graftty job logs 482.
```

The CLI also exposes `graftty job status 482` and `graftty job cancel 482`.
On Mac and paired mobile devices, the worktree shows the same job, placement
reason, output, and cancellation control. Closing a view leaves the job running.

Start with explicit submissions through `graftty run`. Project instructions
identify which builds and tests to submit and which platforms give valid
results. The user controls which projects, commands, and destinations can
participate. A job needs the same command approval as direct execution and
an explicit grant to run on the destination. Pairing alone grants neither.

Ordinary shell commands keep their current behavior. An agent that
runs the compiler directly can still overload the machine. Measure how often
agents bypass the scheduler before considering deeper integration.

## How placement works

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
recreates it. Defer such bindings until after the first release.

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
  separate approval for the necessary Git history or queue for a runner
  that already has it. Transfer only missing approved content. Verify the
  base and manifest in a private checkout before running the command at
  the requested relative directory. Preserve Git operations that builds
  need, such as `git rev-parse --show-toplevel`. Avoid a network copy locally.
- Keep build caches separate from source. Follow the build tool's locking
  rules. For example, [`scripts/swiftpm`](../../../scripts/swiftpm) serializes
  access to its shared build directory. Include that wait in placement costs.
- Return logs, exit status, and selected artifacts. Keep generated changes
  in the job workspace unless the agent explicitly requests a patch. Never
  overwrite newer local edits. If Graftty cannot verify the current inputs,
  label the comparison unknown.

A live mirror can reduce transfer time later. It still needs a fixed snapshot
for each job. Starting with one writable checkout avoids merge conflicts and
keeps Git history under the agent's control.

## Completion survives a disconnect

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

Before enabling offload, exercise simultaneous submissions, edits during
capture and execution, stale telemetry, a missing cache, and disconnects
before and after process exit. Verify that no job runs twice, no result
claims to cover newer edits, and no source reaches an unapproved runner.

## Questions for review

1. Which latency limit and workload best represent a Mac someone is actively
   using while several agents work?
2. Should the first release allow individual commands or only project-defined
   tasks with known inputs and resource estimates?
3. What should the user approve when an agent adds a new file under a path
   previously cleared for remote execution?
