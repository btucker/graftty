# Graftty simulated user trial, December 22, 2026

Graftty is strong at keeping work alive. It is weakest when someone is new, when an agent fails, and when a click destroys something. Five simulated users on the Mac, one of whom also tried the iPhone app, turned up 18 issues. Three deserve attention first:

1. **A new user cannot create a worktree with the default options.** The error tells them to pass a command-line flag.
2. **Close Pane kills running work without asking.** Stop asks first; Close Pane does not.
3. **An agent that fails to start looks the same as no agent.** The reason is only visible in the CLI.

Suggested order: fix 1 to 3 first, since they block or lose work. Issues 4 to 7 come next. The copy fixes in 18 are quick.

## Issues

| # | Severity | Issue |
| ---: | --- | --- |
| 1 | High | New Worktree fails with its default options |
| 2 | High | Close Pane kills running work without asking |
| 3 | High | A failed agent looks like no agent |
| 4 | Medium | Split commands add tabs instead of splits |
| 5 | Medium | An arriving alert moves the list, so a click can dismiss it |
| 6 | Medium | The delete dialog does not say what it will delete |
| 7 | Medium | “Shell only” does not show a shell |
| 8 | Medium | Terminal tabs are named with full paths |
| 9 | Medium | New worktrees show up as untracked files |
| 10 | Medium | First launch gives no way to start |
| 11 | Medium | iPhone asks for trust before showing anything |
| 12 | Low | CLI commands that need approval wait silently |
| 13 | Low | The New agent menu offers agents that are not installed |
| 14 | Low | Search results are cut off, and no result shows nothing |
| 15 | Low | A deleted worktree still offers New agent |
| 16 | Low | Adding the wrong folder is easy to get wrong |
| 17 | Low | Project artwork covers the Agents heading |
| 18 | Low | Small wording and menu fixes |

### 1. New Worktree fails with its default options

**High** · Nora, new to worktrees

Pressing Create with “Default agent” selected fails until a default agent has been chosen in Settings. The message tells a person using the app to “pass --provider”, and sends them to “Agent teams settings”, but the tab is called “Agents”. **New agent → New default agent** fails the same way. In the CLI, `graftty worktree add NAME` prints the same advice, but that command has no `--provider` option; its flag is `--agent`.

**Try it:** On a fresh install, add a repository, click New worktree, then Create.

**Suggestion:** Preselect an installed agent, or “Shell only” if there is none. If a choice is still needed, ask for it in the sheet. Give the app and each CLI command their own wording.

**Basis:** Seen in the app. Source: `AgentPreference.swift:10`.

![The Add Worktree sheet with a red error that mentions --provider](images/user-simulation/new-worktree-error.png)

### 2. Close Pane kills running work without asking

**High** · Maya, terminal power user

File → Close Pane ended a running web server, and then a build loop in the foreground. Neither showed a warning, and I found no way to undo it. Stop on the same worktree does ask when processes are running.

**Try it:** Run a long command in a pane, then choose File → Close Pane.

**Suggestion:** Use the check Stop already uses, and name the process: “Close pane? `pnpm dev` is running.” Or keep the closed session for a short time with an Undo.

**Basis:** Seen twice. Source: `needsConfirmQuit` is only used by the Stop flow (`MainWindow.swift:1728`); `PaneCommands.closePane` has no such check.

| A build loop running in the second terminal tab | The build tab is gone after Close Pane, with no prompt | The Stop Worktree dialog warns about running processes |
| --- | --- | --- |
| ![A build loop running in the second terminal tab](images/user-simulation/close-pane-before.png) | ![The build tab is gone after Close Pane, with no prompt](images/user-simulation/close-pane-after.png) | ![The Stop Worktree dialog warns about running processes](images/user-simulation/stop-confirmation.png) |

### 3. A failed agent looks like no agent

**High** · Andy, runs many agents

Claude was not on the PATH, so the agent exited with status 127. The app showed “Creation complete” and “No active agents”. The reason, “Check that claude is on the execution host’s PATH”, only appeared in `graftty agent list`.

**Try it:** Run `graftty worktree add demo --agent claude` where `claude` is not installed, then select the worktree.

**Suggestion:** Show the app’s existing “Launch failed” page here. It already has the reason, Retry launch, New agent and Close. Add Open terminal, and put the worktree in Needs you.

**Basis:** Seen in the app and compared with the CLI. Source: the page is `CompletedAgentContent` in `WorkspaceContentView.swift`. The likely cause comes from the source and the trial’s saved state, and was not reproduced separately: the failed agent was missing from the worktree’s layout, and `WorkspaceLayout.reconcile` skips a finished agent that is not already there. That rule also keeps dismissed agents hidden (AGENT-6.142), so a fix has to tell the two cases apart.

![The worktree shows Creation complete and No active agents after its agent failed](images/user-simulation/agent-failed.png)

### 4. Split commands add tabs instead of splits

**Medium** · Maya

Split Right, Left, Down and Up on a shell each added another tab to the bottom drawer. After three splits the active tab was outside the visible tab bar.

**Try it:** Open a shell and choose File → Split Down.

**Suggestion:** Decide which behavior is intended. Either split the drawer, or rename the commands to “New Terminal” for shells. Scroll the active tab into view either way.

**Basis:** Seen for all four directions. The specs disagree: TERM-8.5 says adjacent pane, LAYOUT-2.163 says new shells go in the drawer. The README advertises splits per worktree.

![Several drawer tabs and one full-width terminal after three splits](images/user-simulation/split-becomes-tab.png)

### 5. An arriving alert moves the list, so a click can dismiss it

**Medium** · Andy

When a notification arrives, a Needs you card is inserted above Recent and everything moves down. The card’s Clear attention button landed on the spot where a Recent worktree had been. Clicking where that worktree was cleared the alert unread.

**Try it:** In another worktree, run `sleep 5; graftty notify "test"`. Point at the first Recent row, about two thirds of the way across and just below its middle, where the checkmark is in the second image. Click when the card appears.

**Suggestion:** Ignore clicks on a newly inserted card for a moment, hold the reorder while the pointer is over the list, or offer Undo after clearing.

**Basis:** Seen in 3 of 3 attempts.

| Sidebar before the notification, no-agent-here is first under Recent | Sidebar after the notification, the new card has taken its place |
| --- | --- |
| ![Sidebar before the notification, no-agent-here is first under Recent](images/user-simulation/notify-before.png) | ![Sidebar after the notification, the new card has taken its place](images/user-simulation/notify-after.png) |

### 6. The delete dialog does not say what it will delete

**Medium** · Andy

The dialog says “Delete Worktree?” without the worktree’s name, and Return confirms. The row does not have to be the selected one, so a wrong right-click is easy to miss.

**Try it:** Right-click any worktree and choose Delete Worktree.

**Suggestion:** Use “Delete ‘Fix-Login-Page’?” and add whether it has uncommitted changes or running processes. Make Cancel the default.

**Basis:** Seen in the app. Source: `DeleteWorktreeConfirmation.swift:8`. Uncommitted changes and untracked files block the delete, though with raw Git output. Two things are not protected, according to the source and a separate Git check rather than the trial: ignored files such as `.env` are deleted, and running processes in a clean worktree are ended without a further warning (GIT-4.5; `DeleteWorktreeFlow.swift` never checks for them).

![Delete Worktree dialog without a worktree name](images/user-simulation/delete-dialog.png)

### 7. “Shell only” does not show a shell

**Medium** · Nora

After choosing Shell only, the main area says “No active agents” and offers New agent. The shell is running, but hidden behind a small unlabeled icon at the bottom left. Adding a project has the same result.

**Try it:** Create a worktree with Shell only.

**Suggestion:** Open the terminal drawer when a worktree has a shell and no agents, and let it fill the empty space.

**Basis:** Seen in the app; `graftty pane list` confirmed the hidden shell.

![A new shell-only worktree showing No active agents and no terminal](images/user-simulation/shell-only.png)

### 8. Terminal tabs are named with full paths

**Medium** · Maya

A tab at the prompt shows the whole directory path, so two tabs fill the bar and the active one is cut to `/private/`. After a restart, tabs are all called “Terminal” until something runs. The trial folder’s path is unusually long, so typical paths will look somewhat better.

**Try it:** Open two terminals in one worktree.

**Suggestion:** Show the running command, or the folder name relative to the worktree. Put the full path in the tooltip and give tabs a maximum width.

**Basis:** Seen in the app.

![Two tabs, the first showing a long path and the active one cut to /private/](images/user-simulation/tab-titles.png)

### 9. New worktrees show up as untracked files

**Medium** · Nora

Graftty creates worktrees in `.worktrees/` inside the repository, so `git status` in the main checkout lists `?? .worktrees/`. Someone new to Git may commit it with `git add .`.

**Try it:** Create a worktree, then run `git status` in the main checkout.

**Suggestion:** Add `.worktrees/` to `.git/info/exclude` when creating the first one. That leaves the project’s own files unchanged.

**Basis:** Seen in the terminal.

### 10. First launch gives no way to start

**Medium** · Nora

The empty window says to “add a repository”, but has no button for it. The control is an unlabeled icon in the bottom left corner.

**Try it:** Launch with no projects.

**Suggestion:** Put an Add Repository button and a folder drop target in the empty area, with one sentence on what a worktree is for.

**Basis:** Seen in the app.

![Empty first-launch window with no button in the main area](images/user-simulation/first-launch.png)

### 11. iPhone asks for trust before showing anything

**Medium** · Nora, on iPhone

The first screen is “Graftty is locked”, before there is anything to protect. Next comes the notifications request, before any Mac is paired. Then the Hosts screen says “No paired hosts yet” without saying how to pair. The most prominent fields there are a relay URL and GitHub sign-in. The instructions behind + are clear.

**Try it:** Install and open the app on a phone with no paired Mac.

**Suggestion:** Start with “Pair your Mac” and a button. Lock only once a host is saved, and ask for notifications after the first pairing.

**Basis:** Seen in an existing Simulator build from December 21, whose exact commit is unknown. The lock is specified in IOS-3.1, so this is a request to change it.

| First screen: Graftty is locked | Notification request before pairing | Hosts screen with relay and GitHub fields | Pair a Host screen with clear instructions |
| --- | --- | --- | --- |
| ![First screen: Graftty is locked](images/user-simulation/mobile-1-lock.png) | ![Notification request before pairing](images/user-simulation/mobile-2-notifications.png) | ![Hosts screen with relay and GitHub fields](images/user-simulation/mobile-3-hosts.png) | ![Pair a Host screen with clear instructions](images/user-simulation/mobile-4-pair.png) |

### 12. CLI commands that need approval wait silently

**Low** · Chen, automates everything

From a shell outside Graftty, `graftty worktree add` printed nothing for more than 50 seconds, until it was stopped. The code asks for approval on the Mac at this point with a macOS authentication prompt, which is refused after 60 seconds (`SocketApprovalPrompt.swift`). When approval is refused, the CLI says only “Host approval required.”

**Try it:** Run `graftty worktree add demo --agent claude` from another terminal app.

**Suggestion:** Print “Waiting for approval on this Mac…” to stderr straight away. In the refusal, say where to approve, and that a command run in a Graftty pane for that pane’s own worktree does not need it. Starting something in another worktree, typing into its panes, or creating a worktree on a remote Mac can still need it.

**Basis:** The silent wait was seen once in the CLI. Screenshots covered only the app’s own windows, so the trial cannot say whether the prompt appeared. The approval itself is intended (ATTN-2.30).

### 13. The New agent menu offers agents that are not installed

**Low** · Nora

Codex, Claude and Antigravity were all listed as available, though none was installed. Settings already knows this and shows “CLI not found”. Antigravity is also the only one without an icon.

**Try it:** Open New agent on a Mac with no agent CLIs.

**Suggestion:** Dim missing agents with “Not installed” and link to setup.

**Basis:** Seen in the app.

![New agent menu listing three agents](images/user-simulation/new-agent-menu.png)

### 14. Search results are cut off, and no result shows nothing

**Low** · Nora

Results start with the project name, so in a narrow column “harbor-api / harbor-…” hides the part that differs. A search with no match leaves the column blank.

**Try it:** Search for “login”, then “zzzz”.

**Suggestion:** Put the worktree name first with the project below it. Show “No worktrees match ‘zzzz’”.

**Basis:** Seen in the app.

| Two truncated results for login | Blank column for zzzz |
| --- | --- |
| ![Two truncated results for login](images/user-simulation/search-results.png) | ![Blank column for zzzz](images/user-simulation/search-empty.png) |

### 15. A deleted worktree still offers New agent

**Low** · Rafael, keeps weeks of sessions

After its folder was removed outside Graftty, the worktree was correctly crossed out in Archive. Opening it shows the normal “No active agents” page and does not say the folder is gone.

**Try it:** Run `rm -rf` on a worktree folder, then open it from Archive.

**Suggestion:** Say “This folder was deleted” with Dismiss and Recreate from branch.

**Basis:** Seen in the app. New agent was not tried there.

![A deleted worktree showing the ordinary empty page](images/user-simulation/deleted-worktree.png)

### 16. Adding the wrong folder is easy to get wrong

**Low** · Nora

For a folder without Git, Return chooses Initialize Git Repository, which changes a folder picked by mistake. Choosing a subfolder of a project that is already added does nothing visible.

**Try it:** Add a folder without Git, then add `src` from an existing project.

**Suggestion:** Make Cancel or Add Without Git the default. For the subfolder, select the project and say it is already there.

**Basis:** Seen in the app.

![Dialog with Initialize Git Repository as the default](images/user-simulation/not-git-dialog.png)

### 17. Project artwork covers the Agents heading

**Low** · Andy

On the main checkout, the large project initials sit over the “AGENTS” heading and make it hard to read.

**Try it:** Select a project’s main checkout.

**Suggestion:** Darken the artwork more behind the heading, or move it clear of the column.

**Basis:** Seen in two projects. The overlap is specified: LAYOUT-2.265 anchors the artwork near the column’s top-left edge, and LAYOUT-2.244 already shades it behind text. The heading was still hard to read with that shading. Moving the artwork would mean changing LAYOUT-2.265.

![Large TM initials overlapping the Agents heading](images/user-simulation/artwork-overlap.png)

### 18. Small wording and menu fixes

**Low** · Everyone

- File lists Next Pane three times and Previous Pane three times (`GhosttyCommandRegistry.swift:55-58` plus two fixed commands). Only one of each showed a shortcut in the trial, but the others take theirs from separate Ghostty keybinds, so check that first (see “Needs a quick check by a person”) and keep those keybinds working.
- View has no items to show or hide the sidebar, terminal or agents column.
- “New worktree” opens “Add Worktree”; “Projects” are added with “Add Repository”.
- “Blank name generates one” refers to a field hidden under Worktree options.
- Settings says “Mergability changed”; it should be “Mergeability”.
- Settings → Agents tells people to copy commands “from Agents Settings”, which is where they are, and cuts the sentence off.
- One worktree is “harbor-api-fix-login” in the sidebar and “fix-login” in the CLI.
- At 900 × 600 the terminal gets less than a third of the width. Collapse the agents column first.

**Try it:** Browse the menus and Settings.

**Suggestion:** Each is a small copy or layout change and could go in one pull request.

**Basis:** Seen in the app.

| Provider plugins with a truncated message | A 900 by 600 window with a narrow terminal |
| --- | --- |
| ![Provider plugins with a truncated message](images/user-simulation/settings-plugins.png) | ![A 900 by 600 window with a narrow terminal](images/user-simulation/small-window.png) |

## What works well

- **Sessions survive a crash.** After a force-kill, the shell loop had kept counting, a web server still answered, and the same worktree was open again in about five seconds.
- **Renaming a project folder worked.** Graftty followed the move and updated the name within about three seconds. This was tried once, on a project with no open sessions.
- **Changes made in a terminal appear quickly.** Worktrees created or deleted with Git showed up within about two seconds.
- **`graftty notify` is dependable.** It rejects empty, overlong and multi-line text with clear messages, suggests a fix for typos, and handled 25 calls in under a second.
- **Uncommitted work is protected.** Deleting a worktree with changed or untracked files stops and lists them. Ignored files and running processes are not covered (see issue 6).
- **The terminal holds up.** vim, Ctrl-C and font changes from the Ghostty config all worked.

## Needs a quick check by a person

- **Keyboard shortcuts for splits.** The Split, Zoom and Close Pane menu items showed no shortcuts, and ⌘D did nothing, even with an explicit Ghostty keybind. The trial did load that Ghostty config, and the source includes these commands in the shortcut list. The test driver may still be the cause, since the app was never truly frontmost. Pressing ⌘D in the normal app settles it.
- **Manage Remote Hosts.** Its popover did not open under the test driver, so it was not reviewed.

## Not covered

- Real agent conversations, chat, approvals, teams and usage limits. No agent CLI was available in the trial.
- Pairing, remote and cloud hosts, the web client, Apple Watch, iPad and everything on iPhone after pairing.
- Pull request and CI status, dictation, dragging, VoiceOver, light mode and more than five worktrees.

## How it was run

The “users” are personas from `.blindspots/personas.md`, played by Claude. They are a way to find problems, not evidence of how often real people hit them. The Mac app was the released 0.10.1-alpha.2 build at `cedc39d96`, apart from the later PR link fix #1170. It ran as a separate copy with its own home folder and demo repositories, blocked from the real Graftty data. Clicks and keys were delivered inside the app, and screenshots are its own windows. Titles of open GitHub issues were checked for all 18 issues. Issues and pull requests in every state were also searched for the main ones. No duplicates turned up.
