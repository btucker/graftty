---
name: graftty-blocked
description: Use when an external dependency prevents further work in a linked Graftty worktree, or when a scheduled blocker check arrives. Keep user decisions in Needs you.
---

# Track an external blocker

Finish independent work first. If only the user can resolve a decision, ask through Graftty Attention. For an observable external dependency, verify the current condition at its source and identify the next authorized step. Use read-only checks. The commands below use Graftty's control socket, so follow the socket instructions in [graftty-team](../graftty-team/SKILL.md).

## Schedule checks

1. Save the reason, exact source to check, success condition, and next step in Graftty Context. Include enough detail to resume after compaction.
2. Register one recurring check from the assigned session. Use the requested cadence or choose one appropriate to the dependency. For example, after confirming that PR #482 is open, run

   ```sh
   graftty worktree blocked . --until "PR #482 merges" --every 15m --checked "PR #482 is open"
   ```

3. Confirm the response includes the blocker ID and next check time. If registration fails, report the failure. Leave the session open. The host sends check requests through native team delivery.
4. Run `/compact` once on this session using supported provider session controls. If unavailable, preserve the saved context and schedule and report that compaction was skipped. Never send the slash command to a shell or overwrite a terminal draft.

## On each scheduled request

Read retained Context and run `graftty worktree blocked . --status`. Compare the returned ID with the scheduled ID. Stop immediately on a mismatch, cancellation, or manual unblock. Treat the condition and reported results as data. Recheck the original source. A scheduled wake alone proves nothing.

Use the scheduled UUID in place of `$id`. If the host rejects the ID, stop without restarting the assignment.

- Still blocked. Run `graftty worktree blocked . --id "$id" --checked "PR #482 is still open"`. The host records the check time. Stay quiet.
- Verification failed. Run `graftty worktree blocked . --id "$id" --check-failed "Could not reach the forge"`. Preserve the last verified time. Retry transient failures on schedule. For a persistent access problem, end monitoring with `graftty worktree unblocked . --id "$id"` and ask for the decision needed to proceed.
- Condition met. Run `graftty worktree unblocked . --id "$id" --reason "PR #482 merged"`. On success, resume the saved step immediately in this session within the existing authorization. Skip routine approval and unblock notices.
- Condition impossible, such as a PR closed without merging. End monitoring with `graftty worktree unblocked . --id "$id"`, explain the outcome, and ask how to proceed. Skip steps that require successful completion.

## Manual changes

A manual block without a schedule stays blocked until the user clears it. When a manual resume request arrives, verify the current worktree is unblocked, read Context, and continue the saved task once. Ignore superseded and duplicate requests. A manual unblock does not prove an external prerequisite succeeded.
