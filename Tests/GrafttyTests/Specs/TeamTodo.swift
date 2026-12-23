// Auto-generated inventory of unimplemented specs in this section.
// Promote a @Test(.disabled(...)) entry to a real @Test in a *Tests.swift
// file before implementing the behavior, then delete the entry from this
// inventory file. SPECS.md is regenerated from these markers by
// scripts/generate-specs.py.

import Testing

@Suite("TEAM — pending specs")
struct TeamTodo {
    @Test("""
@spec TEAM-1.5: When the application routes a team event, it shall select recipients from the `teamEventRoutingPreferences` matrix (see TEAM-1.8) without consulting the retired `teamPRNotificationsEnabled` flag.
""", .disabled("not yet implemented"))
    func team_1_5() async throws { }

    @Test("""
@spec TEAM-1.8: The Agents Settings pane shall render a 4×3 matrix of toggles (rows: PR state changed / PR merged / CI conclusion changed / Mergeability changed; columns: Root agent / Worktree agent / Other worktree agents). Each cell binds to one bit of a `RecipientSet` field on the persisted `TeamEventRoutingPreferences` `Codable` struct. Defaults: state-changed/CI/mergeability → worktree only; merged → root only. The matrix is rendered under the Agents pane's Team events section, above the per-event prompt editor.
""", .disabled("not yet implemented"))
    func team_1_8() async throws { }

    @Test("""
@spec TEAM-1.9: When `PRStatusStore` fires a transition that produces a routable team event (`pr_state_changed`, `ci_conclusion_changed`, `merge_state_changed`), the application shall consult `teamEventRoutingPreferences` for the corresponding row and write one inbox row per recipient resolved by `TeamEventRouter.recipients`. The router classifies `pr_state_changed` events with `attrs.to == "merged"` as the *PR merged* row; all other `pr_state_changed` events are the *PR state changed* row. Single-worktree repos receive the event only when the relevant row's `Worktree agent` cell is set; root and other-worktree cells are no-ops there.
""", .disabled("not yet implemented"))
    func team_1_9() async throws { }

    @Test("""
@spec TEAM-2.2: A team's *member name* for a given worktree shall be `WorktreeNameSanitizer(worktree.branch)`, the same sanitization rule used for new worktree names per `GIT-5.1`.
""", .disabled("not yet implemented"))
    func team_2_2() async throws { }

    @Test("""
@spec TEAM-2.3: A team's main worktree shall be the worktree where `worktree.path == repo.path` (the repository's main checkout per `LAYOUT-2.3`). Every other member is a linked worktree.
""", .disabled("not yet implemented"))
    func team_2_3() async throws { }

    @Test("""
@spec TEAM-2.4: Team identity, membership, and main-worktree designation are derived live from `AppState`. The application shall not persist a separate team membership registry.
""", .disabled("not yet implemented"))
    func team_2_4() async throws { }

    @Test("""
@spec TEAM-4.1: The application shall provide a `graftty team` CLI group with direct-message, broadcast, inbox, and member-list commands. Direct-message and broadcast commands shall accept message text from standard input via `--stdin`.
""", .disabled("not yet implemented"))
    func team_4_1() async throws { }

    @Test("""
@spec TEAM-4.2: When `graftty team send [--urgent] [--stdin] <address> [text]` is invoked, the application shall resolve the calling process's worktree via `WorktreeResolver.resolve()`, resolve short member names within the caller's team or canonical worktree paths across tracked repositories, and write a `team_message` row in the recipient repository's inbox with the caller's member name and supplied body. If the caller has no team, the recipient cannot be resolved, or no non-empty body is supplied, then the CLI shall exit non-zero with a stderr message; unresolved-recipient errors shall list the caller's current teammates.
""", .disabled("not yet implemented"))
    func team_4_2() async throws { }

    @Test("""
@spec TEAM-4.3: `graftty team list` shall print one line per team member of the caller's team to stdout: `<member-name>  branch=<branch>  worktree=<path>  main=<true|false>  running=<true|false>`, followed by `  sidebar=<name>` when ATTN-1.34 applies. The first printed line shall be a header `team=<repo-display-name>  members=<count>`. The CLI shall exit non-zero with a stderr message if the calling worktree has no team.
""", .disabled("not yet implemented"))
    func team_4_3() async throws { }

    @Test("""
@spec TEAM-5.2: The application shall write a `team_member_joined` inbox row when a worktree is added to a team (a new worktree appears in a tracked repo, or a single-worktree repo gains a second worktree). Routing: addressed to the repository's main worktree only. Attributes: `team`, `member` (joiner's member name), `branch`, `worktree` (joiner's path).
""", .disabled("not yet implemented"))
    func team_5_2() async throws { }

    @Test("""
@spec TEAM-5.3: The application shall write a `team_member_left` inbox row when a worktree is removed from a team (the worktree is deleted, or the repo collapses to one worktree). Routing: addressed to the repository's main worktree only. Attributes: `team`, `member` (departing member's name), `reason` (`removed` or `exited`).
""", .disabled("not yet implemented"))
    func team_5_3() async throws { }

}
