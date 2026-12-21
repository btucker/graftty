# RFC: Compute Expansion for local agents

Draft for discussion · Updated December 21, 2026

## Proposal

Keep more agents working on a responsive Mac. When the Mac running the agents
stays under heavy load and a paired computer can help, Graftty asks once to
use its spare capacity. After approval, Graftty expands automatically during
busy periods and returns to local execution when the pressure passes.

The agents, their sign-ins, and the writable worktrees stay on the first Mac.
The other computer works on copies and sends results back. Either computer
can host its own agents and help another computer at the same time.

## Implementation on this branch

The [agent interface](../../cli.md#compute-expansion) supports a Mac hosting
the agent and a directly paired Mac or Linux runner. A 15-second period of
high CPU utilization or memory pressure triggers a capacity check. Claude
receives guidance between tools and at turn start. Codex receives it at turn
start. Agents can offer work with `graftty remote run`. Existing shell
sessions keep their ordinary behavior.

The initial implementation makes the project part of the first approval.
Graftty has no existing persistent grant for sharing a whole project with a
destination. The user authorizes working changes and execution together for
one named project on that particular computer. A different project needs
its own approval. Settings can revoke every grant for the destination.

Each receiver admits one job at a time. It needs the base commit and tools
already installed. The Mac transfers a Git binary patch over the paired
connection. The receiver verifies the resulting tree, runs the program in a
temporary clone, and removes that clone afterwards. Affinity favors the last
approved computer for the worktree. Only caches outside the temporary clone
can survive.

The Mac saves pending job IDs for reconnection and recovery. A receiver
keeps the latest 32 results in memory. If it restarts or evicts a result,
the outcome can be unknown. A managed agent still on its original assignment
gets an inbox message. The status command returns output on the original Mac.
Provider provisioning and managed cloud sessions remain future work.

## What the user sees

Four agents are working on MacBook Pro. It has been struggling for a while.
Studio Mac is paired, has capacity, and can take some of the upcoming work.
The user sees one request on MacBook Pro, even if all four agents need help.

> **Use Studio Mac for extra compute?**
>
> MacBook Pro has been under heavy load. With your permission, Studio Mac
> will help now and whenever MacBook Pro gets busy again.
>
> Studio Mac can run work on copies of files from the Orchard project,
> including nonignored new files. Agents and sign-ins stay on MacBook Pro.
>
> **Not Now** · **Allow Automatically**

**Allow Automatically** remembers the choice across sessions and restarts.
**Remote Hosts** shows Studio Mac as *Helping MacBook Pro* while it works and
*Ready when needed* once the load subsides. The user can revoke permission in
**Settings → Devices → Studio Mac**. A paired iPhone shows the same activity
without asking again. Nobody needs to assign roles to devices, pick work,
or tune thresholds.

Try the [interactive prototype](../../design/remote-hosts-and-runs.html).
Allow expansion, simulate normal load, then return to heavy load. Studio Mac
helps again without a prompt. Try **Work needs a local service** with the
same permission. The work stays on MacBook Pro. The simulator uses sample
data and resets on reload.

## How the agent helps decide

**Graftty measures pressure. The agent understands the work. The user
controls where files can go.** The agent can use ordinary project guidance
to decide whether the work makes sense on another computer.

For example, a team could put this in `.graftty/GRAFTTY.md`.

> When Graftty reports that this Mac is busy, let another computer handle
> independent work that can finish from a copy of the working files.
> Keep work here if it needs a live local service, changes the working
> copy, or must leave something running for the next step. When unsure,
> keep it here.

A worktree investigating a specific problem could add this in
`.graftty/reproduce/GRAFTTY.md`.

> Keep this investigation on this Mac. We need to observe the same running
> process across attempts.

Use the existing [instruction hierarchy](../../../Sources/GrafttyKit/Instructions/InstructionChain.swift).
Both files are optional. The agent reads the guidance in context. Graftty
doesn't parse prose into rules or maintain a list of command names. The same
operation could be independent today and depend on a local service tomorrow.
For example, two agents may be checking the same change. One needs only
the files. The other is reproducing a failure in a running process. Graftty
can send the first agent’s work to Studio Mac while the second stays local.

Instructions are advisory. An instruction can steer the agent toward local
work, but it cannot authorize a destination, bypass a sandbox, or spend money.
A project that must never leave a machine needs an enforced access restriction
even if its instructions also say to stay local.

## When Graftty offers help

Start with one Mac running several agents and one paired computer. The Mac
observes CPU contention, memory pressure, and capacity already promised to
starting work. Reserve room for typing, switching windows, and the agents
themselves. Use a sustained signal so a brief spike passes quietly.

| Situation | Graftty’s response |
| --- | --- |
| Local capacity is healthy | Keep work local, even with permission and a warm remote cache. |
| Pressure persists | Tell supported agents that extra capacity may be useful. Check for upcoming work that can run independently. |
| The work needs local state or no compatible computer has capacity | Stay local or wait for room. Skip the request. |
| A paired computer can help for the first time | Ask once on the agent host. Combine requests from all its agents. Recheck conditions before transferring anything. |
| The user chooses **Not Now** | Stay local. Suppress further offers until the host recovers and comes under sustained pressure again. |
| A previously approved computer can help | Reserve capacity and send eligible work automatically. Keep small local tasks here when sending them would cost more. |
| Load stays below a lower recovery threshold | Stop sending new work. Let work already running finish where it started. Keep the permission. |

An offer expires if the need disappears. Stop new transfers immediately on
revocation and suppress further offers until the user allows requests again.
Explain that revocation cannot recall files already sent.

### What the first approval covers

Bind the grant to the authenticated pair and direction, MacBook Pro using
Studio Mac. A rename preserves the grant. Replacing or unpairing a device
invalidates it. A different destination needs its own approval.

Require a grant covering the project and destination. Pairing or finding
the same repository on both computers is insufficient. Check current file access and execution permissions
before each transfer and start. A missing grant keeps that work local.
Existing [remote approvals](../../cli.md#remember-remote-approvals-on-mac)
for copying files or launching worktrees keep their original scope.

## What has to happen underneath

### Give agents a way to hand off work before it starts

Load monitoring alone cannot move a running process. A supported agent needs
to receive the host’s pressure signal and be able to offer upcoming work to
Graftty before launching it. The agent supplies the worktree, relative
directory, required environment, and whether a copy will suffice. Graftty
chooses where it runs. The agent never needs to choose a machine or ask
the user for compute permission itself.

Expose pressure as temporary context at the next tool decision. For example,
“This Mac is busy. Offer independent work to Graftty when a copy of the
worktree is sufficient.” Clear the hint on recovery. Avoid interrupting
every agent with a message or waking idle agents to announce load. Recheck
actual pressure at dispatch so an old hint cannot keep sending work away.

Start with a single agent integration and one way to submit independent work.
The agent uses `graftty remote run -- …` to submit the work. Users and
projects can keep their existing workflows. Ordinary terminal sessions and agents without
the integration continue to run locally.

The first experiment should establish how much work reaches this point in
time. If one long-running process causes all the pressure and nothing else
is waiting, there is nothing to send. Graftty should stay quiet.

### Find capacity and preserve affinity

Match platform, toolchain, dependencies, isolation, and available resources.
Refresh stale observations. The receiving host reserves capacity before
transfer so concurrent agents cannot all claim the same free memory.
Include the cost of syncing, setup, and waiting for shared resources such
as the [SwiftPM build lock](../../../scripts/swiftpm).

When several approved computers can help, prefer the one with a warm
checkout and caches for this worktree if it improves time to result.
Reconsider if that computer fills up or the environment changes. Recheck
queued work when local capacity returns.

The [placement planner](../../../Sources/GrafttyKit/Placement/HostPlacementPlanner.swift)
already evaluates Linux host telemetry. Extend measurement to the Mac.
The [placement ledger](../../../Sources/GrafttyKit/Placement/HostPlacementLedger.swift)
tracks worktree admissions. Compute reservations can end as soon as the
work stops, even if the agent stays active all day.

### Send a consistent copy and return the result

1. Capture the worktree base commit and working files as they appear on disk,
   including deletions and permitted new files. Bound capture costs on the
   overloaded Mac. Retry or defer if inputs change during capture.
2. Prepare the same base in a private checkout. Apply a one-way incremental
   sync with `rsync` where supported, or adapt the existing
   [transfer channel](../../../Sources/GrafttyProtocol/ProjectHistoryCopy.swift).
   Verify the snapshot and preserve the relative directory. Keep credentials,
   ignored files, and agent profiles out of the copy. If required inputs or
   history fall outside the grant, keep the work local.
3. Isolate concurrent work. Reuse dependency caches with appropriate locks.
   Keep outputs separate from the original checkout. Release capacity at
   completion and expire temporary copies under a storage budget.
4. Return status and bounded logs to the requesting agent asynchronously.
   Record which snapshot produced the result and flag subsequent edits.
   Use the [team delivery pipeline](../../../Sources/GrafttyKit/Teams/TeamDeliveryPipeline.swift)
   where supported. If the assignment has changed, retain the result on
   the worktree for review.

Record a stable job ID on both hosts before execution. After a lost reply,
query the original host by ID. An unknown outcome must never trigger a
second execution. Deduplicate completion messages and confirm cancellation
before reporting that work has stopped.

## Managed capacity and cloud sessions

Start with paired computers. Later, a provider such as [exe.dev](https://exe.dev/docs/what-is-exe)
or [boat.dev](https://docs.boat.dev/quickstart) could supply additional
capacity. Check both the environment’s limits and the provider’s shared
quota. Require separate spending authorization and cleanup rules before
provisioning anything. A compute-only machine needs no model login.

A [managed agent or cloud session](../../agents.md) could also request help
if its provider exposes the actual working copy, a way to offer work, and
an authorized path to return results. Pressure on a Mac viewing that session
says little about the machine running it. Hosting the agent itself on an
ephemeral machine raises a separate question about retaining its sign-in.

## How we’ll know it helps

Replay concurrent work with local execution, a local queue, and automatic
expansion to one paired computer. Compare how many agents complete a cycle
while the Mac stays within an agreed input latency target. Measure peak
memory pressure, time to result, transfer cost, and how often upcoming work
can actually move. Repeat with warm and cold caches.

Exercise overlapping requests, short spikes, recovery, repeated overload,
a busy destination, and local-only work. Verify one offer across agents,
automatic reuse after restart, and no transfer after refusal or revocation.
Test edits during capture and execution, stale telemetry, and disconnects
around process start and completion.

The key question is whether enough independent work remains **after**
pressure becomes visible. If most of it has already started, compare earlier
detection using pending reservations before adding more placement controls.
