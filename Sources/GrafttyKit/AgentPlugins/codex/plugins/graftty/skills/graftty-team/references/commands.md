# MCP tools and CLI equivalents

Each row lists two routes to the same operation. Choose between them with [Use the fewest calls](../SKILL.md#use-the-fewest-calls). Use the CLI when the bundled `graftty` MCP server is unavailable.

| MCP tool | CLI fallback | Purpose |
| --- | --- | --- |
| `worktree_list` | `graftty worktree list [--json] [--git]` | List worktrees across local and connected paired Macs (`project`, `remote`, `localOnly`, `includeGit`) |
| `context_show` | `graftty context show --worktree <target> [--remote <host>] [--json]` | Read retained brief, decisions, revisions, and pending Attention items without changing delivery state (omit `--worktree` for your own worktree) |
| `attention_list` | `graftty attention list [--worktree <target>] [--project <p>] [--remote <host>] [--local-only] [--json]` | List pending Attention asks, unread notices, and user notifications across worktrees |
| `team_list` | `graftty team list --json` | List team members and reachable agent addresses |
| `agent_list` | `graftty agent list --json` | List lightweight summaries of managed agents in the project |
| `agent_show` | `graftty agent show <id> --json` | Fetch the full retained record and transcript for a managed agent |
| `pane_show` | `graftty pane show <addr> [--lines N]` | Read bounded trailing terminal scrollback lines |
| `context_update` | `graftty context update --stdin` | Publish changed retained context groups or explicit Attention asks/notices for your worktree |
| `team_send` | `graftty team send --stdin '<address>'` | Send a cooperative inbox message (`urgent` optional) |
| `agent_add` | `graftty agent add <name> --prompt-stdin --json` | Launch a managed agent in a new or existing (`worktree`) checkout, or in a new worktree on a paired host (`remote`; CLI: `graftty worktree add <name> --remote <host> --agent <provider>`) |
| `attention_answer` | `graftty attention answer <target> --occurrence <occurrenceID> (--option <label> \| --text <reply> \| --stdin)` | Answer a stopped agent's pending ask by passing the exact `occurrenceID` string as `occurrence` (`option` or `text`) with `.agent` provenance |
| `attention_dismiss` | `graftty attention dismiss <target> (--occurrence <occurrenceID> \| --all-notices)` | Dismiss a specific Attention `occurrenceID` (passed as `occurrence`) or all unread notices (`allNotices`) |
| `worktree_remove` | `graftty worktree remove <target> [--dry-run] [--if-merged] [--json] [--force] [--pinned]` | Remove a linked worktree while preserving its branch (`target`, `dryRun`, `ifMerged`, `force`, `pinned`) |

Always copy the exact `occurrenceID` string field (never the nested `occurrence` object) from `attention_list`, `worktree_list`, or `context_show`, and pass it as the `occurrence` parameter (`--occurrence <occurrenceID>`) when calling `attention_answer` or `attention_dismiss`. Pass `option` (`--option`) for a live option label or `text` (`--text` / `--stdin`) for a free-form reply. Before removing a worktree, preflight guards without waking or deleting it via `worktree_remove` (`target`, `dryRun: true`, `ifMerged: true`) or `graftty worktree remove <target> --dry-run --if-merged --json`. Mutating MCP or CLI operations targeting a paired remote Mac go through the same remote approval flow.
