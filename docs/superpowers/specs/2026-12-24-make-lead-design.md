# Make lead: choose a worktree's lead agent

## Why

Graftty picks a worktree's lead automatically and offers no way to change it.
The user wanted to move the lead from an Antigravity agent to a Claude agent in
the same worktree and couldn't.

## What lead means

The lead owns the worktree's retained context. Its card shows the "lead" label,
PR events and uncommitted line counts. It receives checks for new blockers that
no specific agent registered. Graftty tells it to stay open for ongoing work.

Lead does not control file access.

## Goals

- **Mac and mobile:** an agent card's context menu offers **Make lead**.
- **CLI:** `graftty agent lead <id>` does the same thing.
- The choice is saved and survives an app restart.
- A worktree has at most one lead.

## Non-goals

- Changing who receives messages sent to the worktree. They still go to the
  agent that registered first.
- A handoff summary, or any message or extra turn for either agent.
- Changing how Graftty picks a lead when the user has not chosen one.
- A web client action. The web client has no agent actions today.

## Behavior

- **Who can become lead:** a starting, running or waiting agent that belongs to
  the worktree and isn't already lead. Other cards don't show the item. The
  main checkout works the same way.
- **No confirmation:** the change is harmless and can be reversed the same way.
- **Old lead:** it stays open as an ongoing agent, whatever launched it. It must
  not become a temporary helper that gets finished and closed.
- **New lead:** a temporary helper that becomes lead is now ongoing, so its
  parent no longer has to close it.
- **Instructions:** both agents see their new role on their next turn, through
  the instructions Graftty already refreshes. A turn in progress is not
  interrupted.
- **Existing context:** purpose, progress and history stay as they are until the
  new lead updates them.
- **Existing blocker checks:** they stay with the agent that holds them. Only
  new checks go to the new lead.
- **Failed old lead:** if its launch failed, Graftty still refuses to retry that
  task after another agent becomes lead (AGENT-6.251).
- **If the chosen lead later fails or closes:** today's takeover rule applies.
- **Stale menu:** if the agent ended or changed before the click arrives, the
  host refuses and says to refresh.
- **Agents using the CLI:** the team skill tells agents to run the command only
  when the user asks.

## Approaches

1. **Role only (chosen by the user).** Smallest change. Messages sent to the
   worktree may still reach the old lead.
2. **Role and messages.** Worktree messages would follow the lead. This changes
   message delivery and needs more testing.
3. **Role, messages and handoff.** The old lead would also brief the new one.
   This costs a turn from each agent and fails when the old lead is stuck.

## How it fits the code

- One `WorktreeEntry` operation changes the saved `isPrimary` values together,
  including older records with no value. It leaves reservations for other
  worktrees alone. The host saves the change, or restores the old state if
  saving fails.
- Mac, paired viewers and mobile use a new `AgentConversationAction` case, which
  carries the assignment ID to catch stale clicks.
- The host marks eligible agents in `AgentSessionInfo` with an optional field.
  Older hosts omit it, so newer viewers don't show an item the host can't run.
- The CLI uses a new agent control action that calls the same operation.

## Testing

Write these tests first, each with an `@spec`:

- moving lead between two live agents, and saving and reloading it
- a CLI-launched old lead staying ongoing
- a temporary helper becoming ongoing when made lead
- refusing ended, stale and other-worktree agents
- restoring the old lead when saving fails
- refusing to retry a failed old lead's task
- context ownership and instructions following the new lead
- encoding the new action, and hiding the item for older hosts
- the CLI command
