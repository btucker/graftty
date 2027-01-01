# Graftty — EARS Requirements Specification

Requirements for a macOS worktree-aware terminal multiplexer built on libghostty.

This file is generated from `@spec` annotations in `Sources/` and `Tests/`. Do not edit manually — run `scripts/generate-specs.py` to regenerate.

## LAYOUT — App Layout

### LAYOUT-1.x — Window Structure

**LAYOUT-1.1** While a main window is open, the application shall display a resizable sidebar on the left and a terminal content area on the right.

**LAYOUT-1.2** The sidebar shall be resizable via a drag handle between the sidebar and the terminal content area.

**LAYOUT-1.3** While a worktree is selected, the application shall show its repository and worktree as a breadcrumb above the agent tabs, keeping the full branch name and filesystem path in hover help instead of the navigation label.

**LAYOUT-1.4** While the sidebar is hidden (`NavigationSplitViewVisibility.detailOnly`), the breadcrumb bar shall apply a leading inset wide enough to clear the window's traffic-light buttons and the sidebar-toggle button so its text remains legible at the window's left edge. While the sidebar is visible, the breadcrumb shall use its standard 12pt leading padding because the sidebar column already offsets the detail content past the traffic lights.

**LAYOUT-1.5** When the user drags to select text in a terminal pane beneath the titlebar, the application shall deliver the drag to the terminal instead of moving the window.

**LAYOUT-1.6** When the breadcrumb displays a selected worktree, the application shall show its project icon for the home checkout or its assigned emoji for a linked worktree before its name, using the remote snapshot identity without falling back to a local worktree identity.

**LAYOUT-1.7** When the user selects a different worktree, the application shall record the visit in window-local history; Back and Forward shall traverse those visits without adding visits, with unavailable directions disabled.

**LAYOUT-1.8** When the user opens another worktree after navigating Back, the application shall replace the forward history while retaining previously visited worktrees in the recent-worktrees dropdown.

**LAYOUT-1.9** When the user clicks the breadcrumb, the application shall offer distinct recently visited worktrees in most-recent-first order, identify their repository and remote Mac when applicable, mark the current worktree, and select a chosen worktree through the existing selection flow.

**LAYOUT-1.10** If a visited worktree is unavailable, then the application shall skip it in Back, Forward, and the recent-worktrees dropdown, and shall distinguish local and remote visits with the same filesystem path.

**LAYOUT-1.11** When assistive technology focuses the breadcrumb button, the application shall expose the selected repository, worktree, and branch alongside the recent-worktrees action.

**LAYOUT-1.12** While the macOS window detail is visible, the application shall keep its breadcrumb header at the top and reserve the remaining height for content, including when no terminal pane is open and after resizing.

**LAYOUT-1.13** While agent tabs are visible, the application shall keep Back, Forward, the repository/worktree breadcrumb, and Context visible and clickable in the window header above the tabs.

**LAYOUT-1.14** While a worktree preview is open, the header shall name that preview and allow its primary control to hide it without deleting its history.

**LAYOUT-1.15** When the user opens another main window on macOS, the application shall open a separate window even when macOS prefers tabbing.

**LAYOUT-1.16** While several main windows are open on macOS, the application shall keep each window's worktree selection independent and restore the saved selection only when opening the first main window.

**LAYOUT-1.17** When the user selects a local worktree already displayed in another main window, the application shall bring that window forward and preserve the current worktree in each window.

**LAYOUT-1.18** While multiple macOS windows are open, the application shall share sidebar attention history and dismissals while keeping each window's navigation independent.

**LAYOUT-1.19** When the Mac breadcrumb renders an unchanged local selection and recent history, the application shall reuse their repository labels and update them when the worktrees or default branch change.

### LAYOUT-2.x — Sidebar — Repository List

**LAYOUT-2.1** While project navigation is visible, the application shall display an ordered project rail beside the selected project's worktrees and offer a global attention queue.

**LAYOUT-2.2** When the project rail is collapsed, the application shall retain project icons and attention badges in a 64-point Mac rail or a 48-point mobile rail and persist the collapse preference independently of recent history.

**LAYOUT-2.3** When a repository is expanded, the sidebar shall display the repository's own working directory as the first child entry, labeled by its current branch name.

**LAYOUT-2.4** When a repository is expanded, the sidebar shall display each linked worktree as a child entry beneath the repository's own working directory, labeled by branch name.

**LAYOUT-2.5** The sidebar shall display an "Add Project" button at the bottom.

**LAYOUT-2.6** When the user clicks a worktree or repository working directory entry, the terminal content area shall switch to display that entry's terminal layout.

**LAYOUT-2.7** When the user right-clicks a sidebar entry, the application shall display a context menu with actions appropriate to the entry's current state.

**LAYOUT-2.8** While a worktree is in the running state, the sidebar shall display one indented child row per terminal pane beneath the worktree entry, each labeled by that pane's current title.

**LAYOUT-2.9** If a terminal pane has no program-set title, then the pane's row shall display its last-known working directory's basename as the label. If the working directory is also unknown (root `/`, empty, or never reported), then the pane's row shall display the fallback label "shell".

**LAYOUT-2.11** The sidebar shall display the active worktree row and its status line inside a single unified highlighted block.

**LAYOUT-2.12** While a worktree entry is not in the stale state, its context menu shall include an "Open Worktree in Finder..." action that opens the worktree's filesystem path in the system file browser via `NSWorkspace.shared.open`.

**LAYOUT-2.13** The application shall reject incoming OSC 2 titles that match either of two shapes: (a) trimmed value matching `^[A-Z_][A-Z0-9_]*=` (an uppercase identifier followed by `=`), or (b) containing the literal substring `GHOSTTY_ZSH_ZDOTDIR` anywhere in the title. These shapes are command-echo leaks historically produced by ghostty's shell-integration `preexec` hook when the legacy native zmx bootstrap typed an `exec zmx attach …` line through an outer shell; propagating them to the sidebar would display a 200+ character shell-command string as the pane's title until the inner shell's first prompt overwrites it. Shape (a) catches the pre-`ZMX-6.4` naked-env-assignment form; shape (b) catches the post-`ZMX-6.4` conditional form (`if [ -n "$ZDOTDIR" ]; then export GHOSTTY_ZSH_ZDOTDIR=…; fi; ZDOTDIR=… exec zmx attach …`) and guards against any future bootstrap-like regression that preserves the `GHOSTTY_ZSH_ZDOTDIR` marker. The previously stored title (if any) is retained; if none, the pane falls back to the LAYOUT-2.9 chain.

**LAYOUT-2.14** When `PaneTitle.display` is asked to render a stored title consisting of only whitespace (spaces, tabs), the application shall fall through to the PWD basename (or the "shell" view-level fallback) rather than rendering visible blank space as the pane label. Real content with surrounding whitespace (e.g., `" claude "`) is preserved verbatim — the check is whitespace-only-vs-content, not a trimming operation.

**LAYOUT-2.15** `WorktreeEntry.displayName(amongSiblingPaths:)` shall grow its disambiguation suffix one path component at a time until the candidate is unique amongst siblings, rather than stopping at a single `<parent>/<leaf>` level. Previous behavior: two siblings like `/repo/.worktrees/deep/ns/feature` and `/repo/.worktrees/other/ns/feature` both rendered as `ns/feature` because the algorithm didn't grow past one parent. With `WorktreeNameSanitizer` now permitting `/` in worktree names (`GIT-5.1`), deeply nested worktrees that share both leaf and immediate parent are plausible. The new algorithm returns `deep/ns/feature` vs `other/ns/feature`; if a sibling's path is a strict suffix of another's (pathological), falls back to the full path so something still distinguishes them.

**LAYOUT-2.16** The application shall also reject incoming OSC 2 titles whose grapheme-cluster length exceeds `PaneTitle.maxStoredLength` (200), bounding the transient heap cost of the `titles[PaneSlotID: String]` dict against a misbehaving program that pushes a multi-kilobyte payload. The cap matches `Attention.textMaxLength` so the pane-title and notify-text surfaces share the same limit. Rejection semantics match `LAYOUT-2.13`: the previously stored title (if any) is retained; if none, the pane falls back to the `LAYOUT-2.9` chain.

**LAYOUT-2.17** The application shall also reject incoming OSC 2 titles containing any Unicode Cc (control) scalar — line feed, carriage return, tab, bell, ANSI escape (`\e`), DEL, or any other C0/C1 control. SwiftUI `Text` with `.lineLimit(1)` clips newlines but renders escape sequences like `\e[31m` as literal `[31m` glyphs (the ESC byte is invisible), producing sidebar strings like `[31mred[0m`. This is the same visual-garbage class as CLI's `ATTN-1.12` for notify text; the server-side OSC 2 surface was previously unchecked. Rejection semantics match `LAYOUT-2.13` / `LAYOUT-2.16`: the previously stored title (if any) is retained; if none, the pane falls back to the `LAYOUT-2.9` chain.

**LAYOUT-2.18** The application shall also reject incoming OSC 2 titles containing any Unicode bidirectional-override scalar — the embedding family (`U+202A`–`U+202C`), the override family (`U+202D`–`U+202E`), or the isolate family (`U+2066`–`U+2069`). These are Cf-category so `LAYOUT-2.17`'s Cc gate misses them, but they reverse surrounding text at render time — a rogue inner-shell program can push `printf '\e]0;\u202Edecoy\u202C\a'` and have the title display RTL-reversed in the pane row, the same "Trojan Source" visual deception (CVE-2021-42574) that `ATTN-1.14` blocks on the notify surface. Natural RTL text (Arabic, Hebrew, Persian) uses character-intrinsic directionality rather than these override scalars and still passes. Rejection semantics match `LAYOUT-2.13` / `LAYOUT-2.16` / `LAYOUT-2.17`.

**LAYOUT-2.19** When repeated terminal title or PWD actions leave a pane's rendered sidebar title unchanged, the application shall retain the latest raw metadata without publishing a sidebar invalidation.

**LAYOUT-2.20** While a program-set pane title is the rendered sidebar title, incoming PWD actions shall update the raw pane PWD without publishing sidebar invalidations.

**LAYOUT-2.21** When a terminal title action sanitizes to a rendered sidebar title equal to the current fallback title, the application shall store the raw title without publishing a sidebar invalidation.

**LAYOUT-2.23** When the user drags worktree rows within a repository section, the application shall reorder only that repository's persisted `worktrees` array so the order survives state save/load.

**LAYOUT-2.24** When a worktree enters the stale/yellow state, the application shall permanently move stale worktrees to the bottom of that repository's persisted `worktrees` array while preserving relative order within stale and non-stale groups.

**LAYOUT-2.25** The application shall display the repository's resolved default branch name as the main-checkout sidebar row's primary label, regardless of the worktree's current HEAD.

**LAYOUT-2.26** When a worktree name differs from its branch, the sidebar shall retain both in the heading tooltip while displaying only the worktree name in its original case.

**LAYOUT-2.27** The application shall render the `house` SF Symbol on the main-checkout sidebar row regardless of whether a PR is associated with that worktree, so the home affordance never disappears.

**LAYOUT-2.28** The application shall fall back to `main` for the main-checkout row label when no default branch has been resolved.

**LAYOUT-2.29** Repository's default branch derived from origin/HEAD's symbolic-ref in the combined local-ref scan, with a main/master/develop ref fallback. `nil` when no default branch can be identified.

**LAYOUT-2.31** The agent "needs input" attention (source .agentStop) shall render as a bare red `rectangle.and.pencil.and.ellipsis` SF Symbol (no pill) beside a red-colored pane title, with the text retained as the icon's accessibility label; user-notify and command-finished capsules shall render as text in a red pill.

**LAYOUT-2.32** When at least two pinned linked worktrees beneath `<repo>/.worktrees` share a directory component in their relative names, the host shall publish that component as a virtual folder in their worktree metadata for older clients, labeling each worktree relative to it. If fewer than two worktrees share a component, the host shall publish the worktree ungrouped with its full relative name.

**LAYOUT-2.33** When at least two pinned linked worktrees outside `<repo>/.worktrees` diverge beneath the same directory that is at least two components below the filesystem root and is neither the user's home nor an ancestor of the main checkout, the host shall infer that directory as an additional folder root in the metadata it publishes for older clients. Worktrees without such a shared root shall remain ungrouped.

**LAYOUT-2.34** When a user drops a pinned agent onto any other pinned agent in its repository, the application shall reorder the one flat list of pinned agents, whatever their names.

**LAYOUT-2.38** When projects are reordered, the application shall preserve their manual order across refreshes, retain unavailable projects, and append newly discovered projects.

**LAYOUT-2.39** When an attention target is opened, the application shall retain the last 20 distinct recently viewed targets locally across relaunches, newest first, without counting them as pending requests.

**LAYOUT-2.40** While the attention queue displays Needs you, the application shall include explicit agent and user requests, exclude command-finished markers, and order requests by occurrence time with newest first.

**LAYOUT-2.41** When an attention occurrence is acknowledged, the application shall clear only the matching occurrence and preserve a newer notification at the same target.

**LAYOUT-2.42** When a user reorders worktrees, the application shall preserve the default-branch checkout first among pinned agents, stale temporary worktrees last within their list, and virtual-folder and pinned-section boundaries while moving only eligible siblings.

**LAYOUT-2.43** When a recent target's live route changes, the application shall resolve its stable identity to the current worktree and pane routes without replacing its viewed occurrence.

**LAYOUT-2.44** If the owning Mac does not advertise worktree editing, then the application shall disable remote worktree reorder actions.

**LAYOUT-2.46** When a user searches worktrees, the application shall match the displayed worktree name, repository name, or branch, including snapshots without branch metadata.

**LAYOUT-2.47** When the user returns to a project on mobile, the application shall restore that project's previously visible worktree independently of other projects and search results.

**LAYOUT-2.48** When the user drags the project rail edge, the application shall resize the rail, collapse it to icons below the collapse threshold, and retain the last expanded width across relaunches.

**LAYOUT-2.50** While the project rail setting is disabled, the application shall show all projects together in the worktree sidebar without applying the previously selected project's filter.

**LAYOUT-2.51** When an agent requests user input in a stopped-turn recap, the application shall retain its latest unseen request across relaunches and include it in Attention until that agent resumes or the user visits the worktree.

**LAYOUT-2.52** While an unseen stopped turn appears in Attention, the application shall show elapsed time from its recorded stop timestamp and refresh that age as time passes.

**LAYOUT-2.53** While the project column is enabled, the application shall identify remote projects by their owning Mac in that column and omit the Remote Hosts grouping from the worktree column.

**LAYOUT-2.54** While the project column is enabled, the application shall align remote worktrees with the project column's row margins and height without reserving rows for Mac or repository headings.

**LAYOUT-2.55** While the Remote Hosts menu is open, the application shall show machine connection status and offer connection actions only for unavailable machines.

**LAYOUT-2.56** When a worktree has long directory and branch labels, the application shall keep its title row on one line and truncate labels within the available width.

**LAYOUT-2.58** While projects and worktrees are displayed, the application shall show working-agent counts in green for each project and show pending user requests as counts in the attention color, excluding routine recaps and command-finished markers.

**LAYOUT-2.59** When a remote worktree selection changes to another Mac with the same worktree path, the application shall update the selected project and remembered worktree for that Mac.

**LAYOUT-2.60** When a worktree is stopped and reopened, the application shall retain recent Attention pane targets for saved layout slots and resolve them to their new sessions without following reused routes.

**LAYOUT-2.61** When a remote worktree is dropped onto another worktree, the application shall reject the reorder if the source and destination belong to different Mac identities, including matching paths.

**LAYOUT-2.62** When the project rail setting changes, the application shall place Add Project beside Manage Remote Hosts in the project footer if enabled, or retain the labeled Add Project button in the single-sidebar footer if disabled.

**LAYOUT-2.64** When the pointer rests over a repository or remote Mac footer icon, the application shall display a tooltip describing the button's action.

**LAYOUT-2.66** When the macOS application is bundled, the application shall export its local worktree, remote worktree, and pane drag types as data so the system can recognize sidebar drag sessions.

**LAYOUT-2.68** While a worktree has a PR or MR, the application shall include its current reference, status, and browser link on its Attention items, including retained history on Mac and mobile.

**LAYOUT-2.69** When the user double-clicks empty space after the last worktree in the project column, the application shall open Add Worktree for the selected editable project without changing a worktree row's click behavior.

**LAYOUT-2.70** While an agent's stopped turn has a recap, the application shall retain its recognizable title, task context, completed work, next step, and user need in the Attention item across snapshot encoding.

**LAYOUT-2.71** When the user searches Attention, the application shall match the stopped turn's recap title, task context, completed work, next step, and user need.

**LAYOUT-2.72** When a stopped agent belongs to a named pane, the application shall retain that pane name in its Attention card and make it searchable.

**LAYOUT-2.73** When a worktree report is previewed, the application shall show the worktree heading, any gray pane title, and task context, any user question, and the next step in that order.

**LAYOUT-2.76** When a worktree has no emoji identity, the application shall leave it identity-less until the first valid agent recap proposes an unused emoji, then retain that emoji across later recaps and relaunches while honoring manual edits.

**LAYOUT-2.77** When an agent's proposed emoji is already used, the application shall try its task-related alternatives before assigning a worktree identity.

**LAYOUT-2.78** When upgrading from automatically assigned worktree emojis, the application shall remove generated identities while preserving edits that differ from the old automatic choice.

**LAYOUT-2.80** When a project or report target is opened, the application shall select the target project and worktree only after a successful visit and preserve newer navigation intentions.

**LAYOUT-2.81** While a linked worktree has an assigned emoji and is not in flight, its project-view row shall display the emoji, then the worktree name, then any PR/MR badge right-aligned on the name line; otherwise, the row shall use its type or progress icon in the same position.

**LAYOUT-2.82** While the main checkout is not in flight, its project-view row shall use the project icon ahead of the worktree name and any PR/MR badge, even if the checkout has an assigned emoji.

**LAYOUT-2.84** When an agent resumes after requesting user input, the application shall retain its latest request report as previous context and replace it when a newer request arrives.

**LAYOUT-2.85** While agent request context is retained, the application shall preserve it across acknowledgement, navigation, and relaunch without the recent-history limit; explicit dismissal shall hide the current request until a later request arrives.

**LAYOUT-2.87** When an Attention worktree card is dismissed, the application shall hide all retained requests for that worktree until a later request arrives.

**LAYOUT-2.88** While an Attention card's agent is running, the application shall display elapsed running time in compact units from its resume time, preserve that time across snapshots and relaunches, and clear it when a new request arrives.

**LAYOUT-2.89** While the ordinary worktree list scrolls with the project rail shown, the application shall keep the pinned tiles and the Add worktree line fixed above its viewport; without the rail, each project's tiles shall scroll with its list.

**LAYOUT-2.91** When a worktree request is opened, the application shall open its worktree directly in the project worktree list and acknowledge only a successful visit.

**LAYOUT-2.92** When an available project's worktree is deleted, the application shall remove all of its retained Attention cards and queued banners while preserving cards for offline projects.

**LAYOUT-2.95** While the sidebar displays a repository, the application shall continuously order its temporary worktrees by their latest creation, attention, agent progress, or stop time with the newest first, keep stale temporary worktrees last, place the default-branch checkout first among Pinned Agents above them, and preserve manual pinned order.

**LAYOUT-2.96** When a user right-clicks a linked worktree's emoji identity, the application shall offer Change Emoji and, while an emoji is set, Clear Emoji there instead of in the worktree row menu.

**LAYOUT-2.97** When a user picks an emoji from the native macOS emoji palette for a worktree, the application shall apply it as a manual identity only when it is a single emoji not used by another worktree.

**LAYOUT-2.98** When right-click menus are nested, the application shall open the innermost visible menu under the pointer, excluding hosts clipped out by a scroll viewport.

**LAYOUT-2.99** When the native macOS emoji palette inserts text into the worktree identity capture, the application shall deliver only the first insertion and release the capture responder.

**LAYOUT-2.100** When a user drags a worktree heading, the application shall begin an AppKit drag session after four points of movement with a labeled preview that avoids redrawing the window and whose pasteboard payload the worktree row drop destination decodes as that worktree move.

**LAYOUT-2.101** When a user drops a worktree onto another worktree's block, the application shall place it before that whole worktree from the block's upper half and after it from the lower half, never between its pane rows.

**LAYOUT-2.102** When worktree state is saved and restored, the application shall preserve explicit pin state and decode older linked worktrees as temporary worktrees.

**LAYOUT-2.103** While the sidebar displays a repository, the application shall show its pinned agents as tiles above its temporary worktrees, put the default-branch checkout first among the tiles, and preserve manual pinned order even when temporary worktrees use recent activity order.

**LAYOUT-2.104** When a worktree is reordered in the sidebar, the application shall constrain the move to siblings within the same temporary or pinned section, allowing manual pinned moves while temporary worktrees use recent activity order.

**LAYOUT-2.105** If a pinned worktree becomes stale, then the application shall retain its sidebar entry until the user explicitly dismisses it or removes its pin.

**LAYOUT-2.107** When a context menu or CLI changes an eligible worktree's pin state, the application shall change only its explicit pin state, preserving its identity, panes, and instructions and excluding the main checkout and in-flight worktrees.

**LAYOUT-2.108** When a host publishes sidebar metadata, the application shall include explicit pin state for remote clients while accepting older metadata without it.

**LAYOUT-2.109** When viewing sidebar membership from a host, the application shall group Pinned Agents before temporary worktrees, place the default-branch checkout first among pinned rows, preserve other supplied order, and retain the existing layout for hosts without membership metadata.

**LAYOUT-2.110** When a repository moves, the application shall preserve saved pinned order and pin state for both relocated and stale members while appending newly discovered worktrees as Tasks.

**LAYOUT-2.111** When a remote worktree is dragged across temporary worktrees and Pinned Agents, the application shall reject the destination before sending a reorder request to the owning Mac.

**LAYOUT-2.112** While the sidebar displays Pinned Agents, the application shall align its disclosure and title with worktree rows and use compact spacing when the section begins the list.

**LAYOUT-2.113** When a user drops an eligible temporary local worktree on the pinned tile grid or a pinned tile in its repository, the application shall pin it, preserve its workspace and existing peer order, and keep the default checkout first, including when temporary worktrees use recent activity order.

**LAYOUT-2.114** While worktree reports are displayed, the application shall use the worktree name as the heading and show the branch name dimmed on the next line only if it is nonempty and differs from the worktree name.

**LAYOUT-2.115** While the sidebar displays Pinned Agents, the application shall place that section below search and above temporary worktrees, including remote projects.

**LAYOUT-2.116** When the user clicks a visible worktree heading in the project column outside its embedded controls such as the PR/MR badge, the application shall select that worktree, including after another block changes height, after the column scrolls, and after the window resizes.

**LAYOUT-2.119** While a project has more pinned agents than fit in one row, the application shall wrap its tiles onto further rows without scrolling them separately, so every tile stays visible and the list below takes the remaining height.

**LAYOUT-2.120** While the macOS sidebar displays pinned agents, the application shall start their tiles below the dedicated search row without an extra title-bar inset.

**LAYOUT-2.121** When the user first clicks a pinned tile in an inactive macOS window, the application shall select that agent on the same click without requiring a second click.

**LAYOUT-2.122** While the macOS sidebar is displayed below native window controls, the application shall place pinned content below the native toolbar's full hit region, including after resizing.

**LAYOUT-2.124** While a repository's home checkout identity is displayed or serialized, the application shall use its current project icon and project fallback instead of any stored worktree emoji, including after restoration, while retaining linked worktree identities.

**LAYOUT-2.125** When a worktree has a pending agent question, the application shall keep a two-line question preview inline after opening the worktree until it is explicitly dismissed, superseded, or its agent resumes, while retaining the recap for preview.

**LAYOUT-2.126** When a remote client receives a retained agent recap, the application shall expose its context without counting it as a pending request and decode snapshots from older hosts without a retained recap.

**LAYOUT-2.127** When worktree search matches a retained report or current brief field, the application shall include that worktree without acknowledging its pending request.

**LAYOUT-2.128** When pending-worktree navigation is invoked, the application shall select the next pending worktree in displayed order within the requested project and wrap at the end.

**LAYOUT-2.131** While a mobile worktree report is previewed, the application shall wrap its full question and recap within the available width and keep Open and Close controls accessible without acknowledging the request.

**LAYOUT-2.133** While an inline worktree question is displayed, the application shall align its accent and text to the leading edge regardless of question length.

**LAYOUT-2.135** While a worktree report is previewed, the application shall group compact identity metadata on a contrasting background and display the retained current brief, live waiting question, and expandable checkpoint history.

**LAYOUT-2.140** While a mobile worktree report is displayed, the application shall freeze host-published project and worktree positions and folder and pin membership while keeping report and row content live.

**LAYOUT-2.141** When a mobile worktree row is touched and held, the application shall show a menu offering its report, and Dismiss Request while it needs the user, without selecting the worktree, acknowledging its request, or firing its terminal tap action.

**LAYOUT-2.142** When a mobile worktree search matches a retained report field, the application shall include that worktree without changing host-published order.

**LAYOUT-2.143** When mobile pending navigation is invoked, the application shall visit pending worktrees in displayed host order, wrap after the last worktree, and route to its project without entering Attention mode.

**LAYOUT-2.144** While a mobile pane has a pending report question, the application shall show a compact preview of at most two lines beneath the associated pane, retain the full question for its report and accessibility, and suppress its duplicate status label.

**LAYOUT-2.145** When the user clicks a local macOS worktree block, the application shall select that worktree, focus the requesting pane when its inline question is clicked, and preserve embedded controls and the previously selected agent tab.

**LAYOUT-2.146** When a periodic sidebar snapshot leaves application state unchanged, the application shall avoid writing back the state binding.

**LAYOUT-2.147** While a project's icon bytes remain unchanged, the application shall reuse its derived sidebar color and revision across refreshes and recalculate them when the icon changes.

**LAYOUT-2.148** When Change Emoji is chosen from a worktree identity menu, the application shall open the native picker after menu tracking ends with the owning window key and its capture responder ready, including on repeated attempts.

**LAYOUT-2.149** When a worktree is added while recent activity order is selected, the application shall place its creating row first among temporary worktrees, retain its creation time across completion and relaunch, and allow later activity to move other worktrees above it.

**LAYOUT-2.150** While a stopped agent request remains pending, the application shall display its inline question and waiting glyph even in the selected worktree when pane liveness still reports busy, until the request is dismissed or its provider reports progress.

**LAYOUT-2.151** When the user clicks the macOS sidebar search field, the application shall focus an editable search control below the native toolbar and filter worktrees as the user types, including after resizing.

**LAYOUT-2.152** When a host publishes a project's worktree order mode, the application shall retain that optional mode as its sorting capability while decoding older projects without it as unsupported.

**LAYOUT-2.153** When a remote client changes a repository's worktree order mode, the owning host shall persist the mode for older clients while publishing temporary worktrees by recent activity and preserving pinned order and the saved manual order.

**LAYOUT-2.154** While an editable remote project is connected, the application shall expose Add worktree before repository details are cached, resolve the promoted repository alias to its owning identity, and fetch the captured repository on action or report its error.

**LAYOUT-2.156** The application shall disable temporary worktree reordering on remote projects and preserve manual pinned worktree reordering.

**LAYOUT-2.160** When the user drags a project in the sidebar on Mac or mobile, the application shall show an insertion marker at the hovered row's upper or lower edge and move the project before or after that row only on drop, while rejecting unrelated payloads and disabled reordering.

**LAYOUT-2.161** When an agent moves between tabs and split groups, the application shall preserve its session identity and keep each session in exactly one position.

**LAYOUT-2.162** When the terminal drawer is hidden, the application shall retain its sessions and selected terminal while restoring the previously selected agent.

**LAYOUT-2.163** When workspace sessions close or appear, the application shall remove stale view references, collapse empty groups, and place new agents in tabs and new shells in the terminal drawer.

**LAYOUT-2.164** When migrating an existing split layout to workspace presentation, the application shall preserve the saved split directions, ratios, and session positions.

**LAYOUT-2.165** When publishing agent metadata, the application shall retain every session in the legacy pane inventory so older clients can still reach inactive tabs and drawer terminals.

**LAYOUT-2.166** While workspace tabs are active, the application shall use selected tabs and the visible drawer for spatial navigation without including hidden sessions.

**LAYOUT-2.167** When an agent resumes after completion, the application shall retain earlier assignment results in Context metadata.

**LAYOUT-2.168** When the user zooms a workspace pane, the application shall zoom only a selected canvas tab and shall exclude drawer terminals and hidden tabs from canvas zoom.

**LAYOUT-2.169** While workspace tabs or a terminal drawer are hidden, the application shall restore visibility only for the selected canvas panes and the open drawer, including after zoom changes.

**LAYOUT-2.170** When a remote workspace restores app visibility, the application shall show only that host's device-local selected sessions and keep hidden tabs hidden.

**LAYOUT-2.171** When a viewer receives newly discovered sessions, the application shall preserve its selected tabs and drawer state until a local selection changes them.

**LAYOUT-2.172** When a host explicitly publishes an empty agent inventory, the application shall initially place its ordinary terminals in the drawer while preserving legacy layouts from hosts without agent metadata.

**LAYOUT-2.173** When focus moves to a different canvas group while another pane is zoomed, the application shall reveal the focused pane and retain zoom only when it is explicitly rebound to that pane.

**LAYOUT-2.174** When keyboard resizing changes a workspace split, the application shall clear zoom unless the caller explicitly requests preserving it.

**LAYOUT-2.175** When resizing a terminal drawer after its viewport shrinks, the application shall begin the adjustment at its rendered height and use the same viewport bounds for rendering and resizing.

**LAYOUT-2.176** When cleanup removes the viewed agent's live pane binding, the application shall retain that agent's completed view using its stable agent identity and shall not replace it when another agent closes.

**LAYOUT-2.177** While a terminal attachment is loading or unavailable, the application shall keep its pane header mounted so users can still reach that pane's controls.

**LAYOUT-2.179** When the user opens an empty terminal drawer, the application shall request its first terminal automatically; reopening a populated drawer shall reuse its selected terminal.

**LAYOUT-2.180** When the user clicks empty space in the terminal drawer bar, the application shall toggle the drawer, while clicks on its individual controls shall perform only their own actions.

**LAYOUT-2.181** When the terminal drawer opens or closes, the application shall retain the mounted agent surface and resize it directly to the final canvas viewport without intermediate terminal sizes.

**LAYOUT-2.183** When a remote worktree is selected again from its sidebar rows, the application shall preserve its current agent tab.

**LAYOUT-2.185** When a user adjusts a native horizontal divider through accessibility, the application shall resize by twenty points and commit the adjustment.

**LAYOUT-2.187** While an agent status badge is visible, the application shall omit the running spinner and display static indicators for idle, waiting, completed, failed, or disconnected agents.

**LAYOUT-2.188** While a live agent is named on a gallery tile, a stage pane, or a sidebar logo, the application shall use its current terminal title, omit the provider's animated prefix, and fall back to its assignment name when the displayed title is blank.

**LAYOUT-2.189** When a removable linked worktree has a merged PR or MR, the sidebar shall replace its Git divergence counts with a remove button that invokes the existing worktree deletion flow.

**LAYOUT-2.190** When the user puts a live agent on stage or selects a terminal-drawer tab, the application shall give that terminal keyboard focus, including when it is already shown.

**LAYOUT-2.191** When an agent publishes a routine stopped-turn recap without an explicit request for the user, the application shall retain the recap without marking the worktree as needing input.

**LAYOUT-2.192** While the selected worktree has an emoji or drawing, the application shall draw a wash tinted with the icon's predominant color across the header and top row of agent tabs, together with a tilted watermark toward the right, clear of the header's trailing controls, leaving identity-less worktrees unchanged.

**LAYOUT-2.193** While an agent has a live input request, the application shall use the same waiting state in its sidebar and tab, retain the question when its worktree opens, and clear that state when the request is dismissed or its provider resumes.

**LAYOUT-2.194** While the selected worktree is its project's main checkout, the application shall draw the header wash from the project icon, or from the project's initials in its accent color when the project has no icon.

**LAYOUT-2.195** While a workspace shows pane headers, the application shall draw each pane header flush with its pane's leading edge and inset only leading-edge pane content from the sidebar divider.

**LAYOUT-2.196** When a live input request arrives, the application shall show its banner once at the top of the focused stage pane, whichever agent asks. While the banner is visible and another agent is on stage, the application shall offer to put the asking agent on stage.

**LAYOUT-2.197** When the user drags an agent's gallery tile on Mac, the application shall start a native in-app drag after the drag threshold, preserve contextual menus, and put the agent on stage on click without doing so on drag.

**LAYOUT-2.198** When the user expands the terminal drawer, the application shall give its selected terminal keyboard focus, including a first terminal created by that action.

**LAYOUT-2.199** When a linked worktree first receives a drawing, the application shall assign it a permanent OKLCH hue farthest from the hues of the other drawn worktrees in its project and from the project icon's dominant hue.

**LAYOUT-2.200** While a linked worktree has an adopted drawing, the application shall identify it by that drawing ahead of an agent emoji, while a home checkout keeps its project icon and an emoji the user chose keeps precedence.

**LAYOUT-2.201** When a host serves a worktree drawing, the application shall fill its palette tokens from the worktree's hue, render it to a PNG 256 pixels tall that keeps the drawing's width-to-height ratio, with a white outline, and answer only requests whose revision matches the current drawing.

**LAYOUT-2.202** While a linked worktree with a drawing appears in the Mac sidebar or breadcrumb, the application shall show its rendered drawing in place of the emoji.

**LAYOUT-2.203** When the selected linked worktree has a drawing whose image is available, the application shall draw the header wash from that image without clipping it, and otherwise from its emoji.

**LAYOUT-2.204** If a host cannot render worktree drawings, then the application shall not advertise their revisions, so clients keep showing the emoji instead of requesting images the host cannot serve.

**LAYOUT-2.205** When the user right-clicks a terminal while the web server is listening, the application shall offer Copy web URL for that pane.

**LAYOUT-2.206** When a user drags a pinned row or a project, the application shall write the new rank to the hosts that own it, so the same order appears on every device, and shall keep older hosts' moves on their existing request.

**LAYOUT-2.207** While a worktree is open, the application shall name its host when it's remote, and name this Mac only when the project also lives on another host.

**LAYOUT-2.208** While a Mac worktree needs attention, the application shall show its question or notification in the attention color on a tinted card.

**LAYOUT-2.209** While a status line asks for input, the application shall keep its text at 4.5:1 or better against its tint on both light and dark backgrounds.

**LAYOUT-2.210** While a project has worktrees waiting for the user, pinned or not, with a question, a notification, or an explicit agent notice, the application shall show how many as a count in the attention color rather than a hand.

**LAYOUT-2.211** While the Mac sidebar shows a Recent worktree on a connected host, the application shall display its artwork at full opacity.

**LAYOUT-2.212** While the Mac sidebar shows a project, the application shall keep its pinned tiles above the list and show Needs you, Working, and Recent in the list below them.

**LAYOUT-2.213** While a Needs you card is selected, the application shall highlight the whole card including the space beside its artwork and draw a contrasting outline that is absent from unselected cards.

**LAYOUT-2.214** While the sidebar lists worktrees with status lines, the application shall leave at least twice as much space between a status line and the next worktree's name as between a name and its own status line, so each row reads as one group.

**LAYOUT-2.215** While the sidebar shows a worktree row, the application shall draw its name at no less than 80 percent of the theme foreground, and at full foreground when the row is selected, brighter than the status line beneath it.

**LAYOUT-2.216** While a worktree row waits for the user, the application shall offer Dismiss Request in that row's or tile's menu, and dismissing shall move it out of Needs You until a later request or notice arrives.

**LAYOUT-2.217** When the user right-clicks a macOS worktree's status line, the application shall open that worktree's row menu.

**LAYOUT-2.218** When the user dismisses a worktree's request or unopened finished turn on any client, the application shall retire it on the owning host, so no client keeps showing it under Needs You.

**LAYOUT-2.219** When a user reorders pinned agents or projects, the application shall store a sortable fractional rank that always leaves room between two neighbors, so every device agrees on the order from the ranks alone.

**LAYOUT-2.220** When a dragged row lands between rows whose ranks tie, the application shall also rewrite the writable tied rows so the row lands exactly at the drop position on every device.

**LAYOUT-2.221** While a project is on several hosts, the application shall show its temporary worktrees as one flat list by recent activity across hosts and its pinned agents as one flat grid by shared rank, naming the host on every pinned agent and on every temporary row that is on another host.

**LAYOUT-2.222** While the sidebar displays a worktree, the application shall show at most one status line, choosing in order an agent question, a notification excluding earlier notices from agents currently working again, a working agent, the where-we-are text, or nothing.

**LAYOUT-2.223** When a host loads repositories and pinned worktrees without ranks, the application shall assign ranks from their current order without a change time and keep existing ranks.

**LAYOUT-2.224** When a row shows its host, the application shall place the host name after the worktree name on one line within the available width.

**LAYOUT-2.225** While a pinned agent is shown as a tile, the application shall show an orange dot before its name only while it asks for user input, a pulsing blue dot while it works even if a notification is pending, fade it while its host sleeps, and draw no dot otherwise, including after a turn stops.

**LAYOUT-2.226** While a pinned agent is shown as a tile, the application shall caption it with its whole worktree name, or the branch name for an unrenamed default checkout, on one line, ending in an ellipsis only when the name is wider than the tile.

**LAYOUT-2.227** While the sidebar shows a project that can add worktrees, the application shall offer Add worktree as a line directly below the pinned tiles and above Needs you, Working, and Recent, in both macOS sidebar modes.

**LAYOUT-2.228** When the pointer rests on a pinned tile on Mac, the application shall show the worktree's full name, its host when it has one, and the status line its row would show, including an agent's question.

**LAYOUT-2.229** While the application draws a header watermark, it shall show the tilted icon at uniform opacity without cropping it at the header's bottom edge, extending below the header band into the terminal and right sidebar.

**LAYOUT-2.230** While a Mac worktree appears in Recent, the application shall give its identity a 42 by 28 point slot that a wide drawing fills, start the row's text after that slot, and keep emoji and project icons at most 32 points.

**LAYOUT-2.231** When a sidebar worktree context is projected, the application shall look up retained reports by its exact stable stop identifier or, for older hosts, its project and path, preserving report order without scanning unrelated reports.

**LAYOUT-2.232** While a project is on several hosts whose checkouts share a path, the application shall draw a tile for each host's pinned agent rather than leaving an empty cell for the second.

**LAYOUT-2.233** While two hosts have worktrees at the same path, the application shall identify each list row by its host and worktree, so neither row hides the other.

**LAYOUT-2.240** When a host identifies a launched agent after its pane already appeared as a terminal, the application shall move that session from the terminal drawer into the agent tabs, leaving agents the user started by hand in a shell in place.

**LAYOUT-2.241** While a compact worktree row is shown in Recent on Mac, the application shall add six points of top padding above its icon and text.

**LAYOUT-2.242** While pinned agents are shown as tiles on Mac or mobile, the application shall place them in one shared niche, darker than the sidebar and inset into it, and draw each non-anchor tile as its icon with its name below, without a fill, band, or frame of its own, raising the selected tile on a borderless pad concentric with the shelf, and naming a tile's host only when another tile shows the same caption.

**LAYOUT-2.243** When a connected remote worktree advertises a drawing, the Mac application shall fetch its matching revision through the delivering host, cache the image, and show it in sidebar rows, pinned tiles, and the selected worktree header, while preserving user-chosen emoji and home checkout icons.

**LAYOUT-2.244** While header or right-column text overlaps the header watermark, the application shall shade the watermark beneath the whole of that text to nearly the background color, whatever the opacity of the watermark, leaving the rest of the watermark and the surface outside it unshaded.

**LAYOUT-2.247** When the user puts an off-stage agent on stage, the application shall show it in the focused stage pane and keep the agent it replaces in the gallery off stage.

**LAYOUT-2.248** When the user puts an agent on stage that is already on stage in another pane, the application shall focus that pane and shall not show the agent twice.

**LAYOUT-2.249** When the user removes a pane from a split stage, the application shall keep its agents in the gallery off stage, leave the remaining panes unchanged, and refuse to remove the last pane.

**LAYOUT-2.250** When the user drags a gallery tile before or after another, the application shall persist the new tile order, keep it across stage changes, and leave what is on stage and keyboard focus unchanged.

**LAYOUT-2.251** While an agent is shown as a card in the sidebar, the application shall show an orange dot before its name only while it asks for user input, a pulsing blue dot while it works, dim it once it has finished or while its host sleeps, and keep a one-line caption for it of its question, else its result, else its status.

**LAYOUT-2.252** While a worktree on iPad has one agent, the application shall keep the gallery collapsed so the terminal keeps its full width, and when a second agent starts, the application shall open the gallery without changing what is on stage.

**LAYOUT-2.254** While a worktree has two or more agents that have not finished, the application shall show one provider logo per such agent in the sidebar row footer, at most five followed by a count, leave finished agents out, ring a logo in orange while its agent asks for user input and in pulsing blue while it works, and draw a ringed logo above its neighbours with the asking one on top.

**LAYOUT-2.255** When a stage change would hide a shell, such as removing its pane from a split stage or putting an agent on stage in its place, the application shall return the shell to the terminal drawer, because a shell has no gallery tile.

**LAYOUT-2.256** When the user clicks an agent's logo in a Mac worktree row, the application shall deliver the click to that logo, so the agent goes on stage, rather than to the row, which only selects the worktree.

**LAYOUT-2.257** While the stage shows one pane on Mac, the application shall show no pane header, so the terminal keeps the row, and shall offer that pane's Chat / Terminal switch on its agent's card.

**LAYOUT-2.258** When a gallery tile is shown before its agent's terminal surface exists, such as while the application restores terminals at launch, the application shall reach that terminal from the agent's card once the surface exists.

**LAYOUT-2.260** When the user drags the leading edge of the agents column on Mac, the application shall resize the column between 180 and 600 points and keep the width for later sessions.

**LAYOUT-2.261** While the user drags an agent tile over a stage pane on Mac or iPad, the application shall highlight the half of the pane the agent would take, left or right over the pane's side thirds and upper or lower over the top or bottom of its middle, and the whole pane over its center, where the drop replaces what the pane shows.

**LAYOUT-2.262** While a worktree's sidebar holds agents that have finished, the application shall list them in their card order after the control for adding an agent, under a Finished heading that gives their count and stays collapsed until the user opens it.

**LAYOUT-2.263** While an agent is shown as a card in the sidebar or as a row under Finished, the application shall show its provider's logo before its name.

**LAYOUT-2.264** While a worktree in the Mac sidebar has a drawing colour, the application shall fill the agent logos in its sidebar row with that drawing's primary colour and draw the logos in white, and shall keep the neutral fill for a worktree with no drawing colour.

**LAYOUT-2.265** While the selected worktree has a header wash and its right-hand column is open, the application shall continue the header's predominant-color wash down the top of that column from the colours at the header's bottom edge, fading into the column's background, anchor the header watermark near the column's top-left edge so it moves as the column resizes, and carry any overhanging lower portion of the header watermark behind the column's content.

**LAYOUT-2.266** When the user clicks the sidebar button in the Mac worktree header, the application shall show or hide one right-hand column that holds the worktree's panel above its agents, however many agents the worktree has, and shall offer no separate control that opens or hides either part.

**LAYOUT-2.269** While an agent is shown as a card in the sidebar, the application shall show its clean handle, its state in a word and its role, show a finished agent's result where a role is missing, name what started a top-level agent, and show the milestone stepper only for an unfinished agent.

**LAYOUT-2.270** While the sidebar lists a worktree's agents, the application shall place each agent's card after the card of the agent that started it, indented one level and at most two, keep the order of agents with the same starter, put an agent whose starter has no card at the top level, and let a card be moved only among cards at the same level under the same starter.

**LAYOUT-2.271** While an agent has an unread result to review, the application shall show that result at the foot of that agent's card and on no other agent's card, finding the agent by the pane the result was reported from.

**LAYOUT-2.272** While a worktree has a purpose, the sidebar shall show its title and next step in full in a panel of their own above the agent cards, with the branch diff and pull request status when present and the current status in full when no active agent card carries it, and shall keep why it matters, the settled decisions and each purpose title with its date oldest first, folding all but the newest three behind a count, behind one row that names what it holds.

**LAYOUT-2.273** While an agent card offers a Chat / Terminal switch, the application shall reserve the switch's whole width beside the card's first line, which names the agent's runner with its logo above the agent's name and says the agent's state in words only while it asks, sleeps or has finished, so nothing is drawn under the switch.

**LAYOUT-2.275** When a new agent starts in a worktree that still shows a finished agent, the application shall keep the finished agent among the agents and move none of them to the terminal drawer.

**LAYOUT-2.276** While a finished agent is shown as a card in the sidebar, the application shall follow its state word with how long ago it finished, as just now or in whole minutes, hours or days, and shall show the word alone where the host sent no finish time.

**LAYOUT-2.277** When a host publishes a worktree whose agent has finished, the application shall send the time that agent finished.

**LAYOUT-2.278** When a user picks Chat or Terminal on the card of an agent that is off stage, the application shall put that agent on stage in the focused pane and show the chosen view, keeping the stage's other panes.

**LAYOUT-2.279** While a remote workspace drawer is being dragged, the application shall preview the height and save it to the workspace when the drag ends.

**LAYOUT-2.280** If a remote resize update describes different pane leaves or positions, then the viewer shall retain the device-local geometry.

**LAYOUT-2.281** When a remote Mac restores focus to a tab showing Chat, the viewer shall keep terminal input away from that tab and shall focus a different terminal when it becomes visible and selected.

**LAYOUT-2.282** When background state changes while the project icon picker is open, the application shall preserve those changes on confirmation and cancellation.

**LAYOUT-2.283** While a local workspace has a worktree binding, the application shall resolve reads and writes by worktree ID after reordering and discard writes after removal.

**LAYOUT-2.284** When the user switches local worktrees, the application shall mount workspace controls and keyboard focus state for the newly selected worktree.

**LAYOUT-2.285** While a macOS resize handle is visible, the application shall scope its resize cursor to the handle's bounds and remove it with the handle.

**LAYOUT-2.286** When the focused terminal closes, the application shall synchronize the stage with the surviving focus target and preserve a Chat or Completed tab already on stage.

**LAYOUT-2.287** While a pane request, worktree request, or notice is opening, the sidebar shall preserve the visit across snapshots that still contain its worktree.

**LAYOUT-2.288** When the user hides the terminal drawer, the application shall give the returning live agent terminal keyboard focus or clear terminal focus if the agent shows Chat or Completed content.

**LAYOUT-2.289** When the sidebar width observer disappears, the application shall cancel any pending width write and retain the saved positive width.

**LAYOUT-2.300** While an active agent is shown as a card in the sidebar, the application shall build a chronological milestone stepper of up to three visible steps with an inline count for earlier milestones, encode code-change magnitude logarithmically on milestones with line diffs, weave pull request landmarks without duplicating nearby checkpoints, fall back to prompt and response gists when no explicit milestones exist, and append the agent's live working, asking, or idle state.

**LAYOUT-2.301** While an agent card renders its header and milestones, the application shall replace raw bootstrap terminal titles with a clean agent handle and provider label, and clicking a milestone shall resolve to its direct or nearest timestamped scrollback anchor.

**LAYOUT-2.302** While an agent is shown as a card, the application shall say in one line under its name what it is doing now, falling back to its role and, for a finished agent, its outcome, and shall list its earlier steps newest first only on the card that is on stage.

**LAYOUT-2.303** While an agent card has a result to review and no question, the application shall show the result as one row at the card's foot that opens in place, and shall keep a question with its options open.

**LAYOUT-2.304** While the sidebar shows agent cards, the application shall head them with the number of unfinished agents and, when any of them asks or has a result to review, how many wait on the user.

**LAYOUT-2.305** While an agent has no name of its own, the application shall name its card by its terminal title once that title says what the agent is doing, without the title's leading status glyph, and by its starting name until then.

**LAYOUT-2.306** While an agent has no name of its own, the application shall ask Apple Intelligence on the viewing device for a name of at most four words from the agent's role and terminal title, and shall show the terminal title or starting name until one arrives or when none can be made.

**LAYOUT-2.307** While the terminal theme is light, the sidebar shall draw its secondary text, card borders and attention labels darker than it does on a dark theme, so they stay readable on a pale background.

**LAYOUT-2.308** While the sidebar shows an agent's steps, the application shall colour them as the terminal's scrollback rail colours its marks: the rail's orange for the user's own prompts, the rail's teal for the agent's steps, red for failed checks, and green only for code changes.

**LAYOUT-2.309** While an agent is working or asking, the application shall draw a steady halo round its card in the sidebar in the colour of the one round its logo in the worktree's logo stack, blue while it works and orange while it asks, and shall keep the staged card's own bright outline and lifted fill with the halo just inside it.

**LAYOUT-2.310** While the pointer rests on an agent's logo in a worktree's logo stack on Mac, the application shall show that agent's card, with its earlier steps and any request, in a popover beside the logo.

**LAYOUT-2.311** While a worktree's name is longer than the agents column is wide, the application shall keep the new-agent tile within the column and shorten the name in it, so the column's content never spills over the stage or past the window.

**LAYOUT-2.312** When a project whose hosts are all asleep is moved, the application shall wake one host and place the project using the ranks reported after the wake, not the ranks from before it.

**LAYOUT-2.313** While several Mac windows show the sidebar, the application shall send each project rank repair to its host once, not once per window.

**LAYOUT-2.314** While Graftty runs, the application shall refresh the sidebar's projects and other hosts' rows once for the whole app, so every window shares them and a window whose sidebar is collapsed still has them, and each window shall reconcile its selection only after a refresh completes.

**LAYOUT-2.315** When the user switches Mac Settings tabs, the application shall size the window to the selected pane, keep its top edge in place when space allows, and scroll content that exceeds the available screen height.

**LAYOUT-2.316** When naming a managed worktree, the application shall resolve path components lexically and preserve the nested name without consulting the filesystem.

**LAYOUT-2.317** When a Docker runner serves a linked worktree drawing, the application shall return a palette-colored, outlined PNG at the revision advertised to Mac and mobile clients.

**LAYOUT-2.318** While the same pinned worktree exists on multiple hosts, the application shall stack its hosts into one pinned pile tile showing the selected or local host on top, the host count, and the highest-priority status across its hosts, and shall fan the pile out inline inside the pinned shelf when opened so each host can be selected or collapsed back.

**LAYOUT-2.319** When the user right-clicks a sidebar worktree with other available hosts, the menu shall include a Move Worktree to submenu listing existing destination checkouts and hosts that need project setup, and omit it when no destination exists.

**LAYOUT-2.320** When a mobile worktree row or pinned tile has other directly paired hosts available, touching and holding it shall offer a Move Worktree to menu alongside its existing actions.

**LAYOUT-2.321** When a user drags a pinned linked worktree out of Pinned Agents onto its project's temporary worktree area or a temporary worktree row, the application shall unpin it, preserve its workspace and peer order, and keep the default-branch checkout always pinned.

**LAYOUT-2.322** When a user drags a worktree on macOS into the pinned tile shelf, onto a pinned tile, or out of Pinned Agents into the temporary worktree area, the drop target shall accept AppKit move drag operations and pin or unpin the worktree.

**LAYOUT-2.323** When a user drags an eligible temporary worktree into the pinned section or drags a pinned linked worktree out on Mac or mobile, the application shall plan a set-worktree-pinned change with any target rank for the owning host and keep the default-branch checkout always pinned.

**LAYOUT-2.324** While the user drags a worktree across the pinned tile shelf or into the temporary worktree list on Mac or mobile, the application shall open a live placeholder slot at the pointer's insertion position, lift a dragged pinned tile out of its original slot while keeping default-branch checkouts first, and land the worktree in that slot on drop.

**LAYOUT-2.325** While a local or remote worktree appears in Needs you on Mac, the application shall display its heading and summary on the leading side of an icon-tinted Liquid Glass card with large trailing artwork.

**LAYOUT-2.326** When the user clicks Clear attention on a Mac worktree card, the application shall dismiss the current request without selecting the worktree or opening the requesting pane.

**LAYOUT-2.327** While the Working section is visible, the application shall label its count in worktrees to distinguish it from the project’s working agent count.

**LAYOUT-2.328** While two or three pins fit in a single row, the application shall share the available width between them without reserving empty columns.

**LAYOUT-2.329** While a worktree is working, the application shall keep agent shortcuts beside its status in wide rows and below it in narrow rows without changing sides when the shortcuts expand.

**LAYOUT-2.330** While Pinned Agents displays a default-branch checkout on Mac or mobile, the application shall anchor it in the leading slot with a soft borderless resting pad dimmer than selection, draw a vertical hairline divider in its trailing gutter when trailing peers or a drag placeholder share the row (omitting the divider when sole, narrow to one column, wrapped at row end, or adjacent to an expanded pile), keep fanned pile tiles bare, and span an expanded multi-host default-branch pile full-width.

**LAYOUT-2.331** While a Needs you card has a full-width heading, the application shall keep the summary directly below it and keep the trailing drawing below the heading controls.

**LAYOUT-2.332** While a Needs you card offers removal, the application shall group its actions in a recessed top-trailing corner using the Ghostty sidebar background and foreground, keeping the PR badge outside.

**LAYOUT-2.340** While the pointer is moving over the Mac worktree list and for two seconds after it stops, the application shall keep each listed row in its section and order and shall not turn a row outside Needs you into a card, then shall apply the changes when the pointer rests that long or leaves the list.

**LAYOUT-2.341** If the user clicks a worktree row or its Clear attention button within 600 milliseconds after a new request reaches the list or a held card appears, then the application shall ignore the click on Mac and mobile, because the row may have moved under the pointer.

**LAYOUT-2.342** When a worktree search has results on Mac or mobile, the application shall group them under their project's name and show each row's worktree name without the project name.

**LAYOUT-2.343** If a worktree search on Mac or mobile matches nothing, then the application shall state that no worktrees match and repeat the search text.

**LAYOUT-2.344** While the selected worktree's folder has been deleted outside Graftty, the application shall state on Mac and mobile that the folder was deleted and offer Dismiss, plus Recreate from branch when the branch exists and no other worktree has it checked out, with a statement of what recreating removes, in place of the empty page and its New agent button. If terminals or conversations of that worktree remain, then the application shall show the notice above them.

**LAYOUT-2.345** When the user chooses Recreate from branch for a deleted worktree that still has terminals or conversations, the application shall ask for confirmation on Mac and mobile before it removes them. If the worktree has neither, then the application shall recreate it without asking.

**LAYOUT-2.350** While no worktree is selected on Mac, the application shall offer an Add Project button in the main area, and while there is no project it shall also say in one sentence what a worktree is for.

**LAYOUT-2.351** When the user drops folders on the main area while no worktree is selected on Mac, the application shall add each folder as a project and ignore dropped files.

**LAYOUT-2.352** While the Mac window leaves less than 400 points for the terminal beside the agents column, the application shall hide that column without changing the user's saved choice, show it again when the window has room, let the header button show it anyway, and keep a column that the user drags too wide to leave that room.

**LAYOUT-2.353** Where the application offers to add a project or a worktree on Mac or mobile, it shall call the actions Add Project and Add Worktree.

**LAYOUT-2.360** When a terminal-drawer tab's title is a directory path, the application shall name the tab by that directory relative to its worktree, by the worktree folder at the worktree root, or by the last folder outside the worktree, and shall keep command titles unchanged.

**LAYOUT-2.361** When a worktree with nothing on stage gets its first shell, the application shall open the terminal drawer to show it, give the drawer the whole page, and shall keep the drawer hidden if the user hides it afterward.

**LAYOUT-2.362** When a terminal-drawer tab becomes active, the application shall scroll the tab row so that tab is fully visible.

**LAYOUT-2.363** When the lead changes, the application shall show live uncommitted line counts only on the new lead’s card and preserve the former lead’s historical counts.

**LAYOUT-2.364** While the selected worktree's folder is missing on Mac, the application shall not show a terminal area or loading indicator for a terminal it no longer has open, shall show that terminal's agent as finished with the folder's deletion as the reason, and shall show the agent's saved output in place of its terminal.

**LAYOUT-2.373** While the terminal drawer's bar is at the top of the page, the application shall keep the header watermark behind the bar, so that its tabs and buttons stay visible.

**LAYOUT-2.374** When the user splits a shell in the terminal drawer on a Mac, the application shall show the new shell beside it in the same drawer tab, on the side the command names, and shall add a tab only for New Terminal.

**LAYOUT-2.375** When one shell of a split drawer tab closes, the application shall keep the tab's other shells in place and move keyboard focus to a neighbor in that tab.

**LAYOUT-2.376** When the application saves a split drawer tab, it shall also keep every shell in the drawer's terminal list, so that a version without drawer splits shows each shell as its own tab.

**LAYOUT-2.377** When the user clears a worktree search on Mac, the application shall bring the selected worktree's row into view.

### LAYOUT-3.x — Adding Repositories

**LAYOUT-3.1** When the user clicks "Add Project", the application shall present a standard macOS open panel for selecting a directory.

**LAYOUT-3.2** When the user drops a directory onto the sidebar, the application shall add it as a repository.

**LAYOUT-3.3** When the user adds a directory that is a git worktree (rather than a repository root), the application shall trace back to the parent repository, add the full repository with all its worktrees, and auto-select the added worktree.

**LAYOUT-3.5** If the user adds a project that is already in the sidebar, or a folder inside one, then the application shall not create a duplicate, shall select the existing entry, and shall say that the project is already there.

**LAYOUT-3.6** When the user chooses File → Add Project… or presses ⇧⌘O, the application shall run the focused window's Add Project action, and shall disable the command while no window publishes one.

### LAYOUT-4.x — Removing & Relocating Repositories

**LAYOUT-4.1** When the user right-clicks a repository header row in the sidebar, the application shall display a context menu containing a "Remove Repository" action.

**LAYOUT-4.2** When the user triggers "Remove Repository", the application shall display a confirmation dialog whose informative text explicitly states "This removes the repository from Graftty but does not delete any files from disk."

**LAYOUT-4.3** When the user confirms "Remove Repository", the application shall (a) tear down all terminal surfaces in every worktree of the repository whose `state == .running`, (b) stop the repository-level FSEvents watchers (`.git/worktrees/` and origin refs) and each worktree's per-path, HEAD-reflog, and content watchers, (c) clear the cached PR status and divergence stats for every worktree of the repository, (d) clear `selectedWorktreePath` if it pointed to any worktree in the repository, and (e) remove the repository entry from `AppState`. Steps (a)–(d) must precede (e) for the same orphan-surfaces / orphan-caches reasons as GIT-3.10 / GIT-4.10 / GIT-3.13 and the watcher-fd-lifetime reason as GIT-3.11.

**LAYOUT-4.4** The "Remove Repository" action shall not invoke `git` and shall not modify any files on disk. Worktree directories, branches, and git metadata remain untouched; the operation affects only Graftty's in-memory model and persisted `state.json`.

**LAYOUT-4.5** When the user adds a repository, the application shall record a `URL` bookmark (`URL.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)`) for the repository folder and persist it on the `RepoEntry` alongside the path. Bookmark minting failures shall be non-fatal — the repository entry shall be created with a nil bookmark and forgo auto-recovery.

**LAYOUT-4.6** On launch, before FSEvents watchers are installed, for each repository entry whose bookmark is non-nil, the application shall resolve the bookmark via `URL(resolvingBookmarkData:options:relativeTo:bookmarkDataIsStale:)`. If the resolved path differs from the stored `RepoEntry.path`, the application shall run the relocate cascade described in LAYOUT-4.8. If the bookmark is resolvable but stale (cross-volume move), the application shall re-mint and persist a fresh bookmark from the resolved URL.

**LAYOUT-4.7** When `WorktreeMonitor` reports a deletion event for a worktree path whose owning repository has a non-nil bookmark, the application shall resolve the bookmark and, if the resolved path differs from the stored `RepoEntry.path`, run the relocate cascade described in LAYOUT-4.8 before applying the existing transition-to-`.stale` path (GIT-3.3). If bookmark resolution fails or the resolved folder is no longer a git repository, the application shall fall through to the existing `.stale` path.

**LAYOUT-4.8** The relocate cascade for a repository resolved to `newURL` differing from the stored path shall: (a) verify a `.git` entry exists at `newURL.path`, aborting if not, (b) stop all existing watchers tied to old paths, (c) run `GitWorktreeDiscovery.discover(repoPath: newURL.path)`, running `git worktree repair` and re-discovering if any previously-known linked worktree is omitted from the discovery result, (d) update the `RepoEntry`'s `path` and `displayName` to the new location, (e) match each existing `WorktreeEntry` to a discovered worktree by **branch name** and preserve `id`, `splitTree`, `state`, `focusedPaneSlotID`, `paneAttention`, and `attention`, updating only `path`, (f) clear per-path PR-status and divergence-stats cache entries for every worktree whose path changed, (g) update `selectedWorktreePath` from its old path to the corresponding new path if applicable, and (h) re-install repository-level and per-worktree FSEvents watchers at the new paths. Steps (a)–(c) shall precede (d) so that a discovery failure leaves the model unchanged.

**LAYOUT-4.9** For a repository entry loaded from `state.json` without a bookmark (migration from a pre-LAYOUT-4.5 build), the application shall mint a fresh bookmark from the stored `path` if that path still resolves on disk, and persist it.

**LAYOUT-4.10** The application shall use regular (not security-scoped) bookmarks. Security-scoped bookmarks are unnecessary because Graftty is not sandboxed and `NSOpenPanel` already grants the app arbitrary-path URLs.

**LAYOUT-4.11** When repository discovery or repair suspends during relocation, the application shall apply the result only to the same repository identity at the expected path, preserving other repositories and skipping a removed repository.

**LAYOUT-4.12** When a repository is removed while launch-time location resolution suspends, the application shall continue resolving the remaining original repository identities without using stale array offsets.

**LAYOUT-4.13** When discovery or repair suspends during repository relocation, the application shall merge relocation decisions by worktree identity into current rows, preserving concurrent layout, state, order, additions, and removals without duplicate discoveries.

**LAYOUT-4.14** When selection changes while repository relocation is suspended, the application shall resolve the latest selection by current worktree identity, relocate a selected surviving worktree, clear a selected stale worktree, and preserve a selected replacement, selection outside the relocation, or an explicit deselection.

**LAYOUT-4.15** While repository relocation is in progress, concurrent worktree creation shall defer sibling adoption until relocation finishes and discovery is current, preserving original worktree identities and pane edits while retaining genuinely new siblings.

**LAYOUT-4.16** If relocation fails, is cancelled, or its repository is removed, then the application shall fail waiting worktree creation without adopting stale siblings; cancelling one waiting creation shall leave relocation and other waiting creations active.

### LAYOUT-5.x — Window Lifecycle

**LAYOUT-5.1** When the user closes the main window (`File → Close Window`, its Ghostty `close_window` shortcut, which is Shift+Cmd+W by default, or the red traffic-light button), the application shall keep running as a foreground app — the Dock icon remains visible, background services (socket listener, stats/PR pollers, filesystem watchers, web access server) keep running, and any running terminal panes stay attached to their underlying zmx sessions. Closing the window is not a quit; the user explicitly issues `Cmd+Q` or `File → Quit` to terminate the app.

**LAYOUT-5.2** When the user activates the app from the Dock (click, `Cmd+Tab`, or Spotlight) while no windows are visible, the application shall display the main window again, populated from the already-in-memory `AppState` (repositories, worktrees, selection, and split trees) and with the `WindowFrameTracker` frame-restoration of `PERSIST-3.4` applied to the recreated `NSWindow`. Existing running terminal panes are re-rendered from the persisted `TerminalManager`'s surface map without recreating their underlying libghostty surfaces or zmx sessions.

**LAYOUT-5.3** The application's one-time startup path (`ghostty_init` and the `ghostty_app_t` construction inside `TerminalManager.initialize()`, the `SocketServer.start()`, `reconcileOnLaunch()`, the stats/PR poller `start()` calls, the `restoreRunningWorktrees()` pass, and the `NSApplication.willTerminateNotification` observer registration) shall run exactly once per app-process lifetime, regardless of how many times the root `WindowGroup` scene is instantiated. The SwiftUI reopen flow (`applicationShouldHandleReopen` → `applicationOpenUntitledFile:`) and any future multi-window entry points (`File → New Window`) re-invoke the `WindowGroup` content closure and therefore fire `.onAppear` again; the implementation seam is a `@State` boolean on `GrafttyApp` whose storage persists across scene re-creations. Without this guard, `TerminalManager.initialize()`'s `ghosttyApp == nil` precondition traps the process on the second invocation.

**LAYOUT-5.4** When Graftty starts on macOS without Full Disk Access, the application shall check Full Disk Access off the main actor and present a window-attached sheet prompting the user to grant it in System Settings (`x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles`), firing at most once per process, skipping when Full Disk Access is granted or indeterminate, and remaining permanently suppressible via a "Don't Ask Again" choice persisted in UserDefaults.

**LAYOUT-5.5** When restoring a saved main window frame at launch, the application shall require at least 40 points of overlap in both dimensions on one screen, keep a frame fully covered by the screens' visible areas, and otherwise move and if necessary shrink it to fit the visible area with the most overlap.

**LAYOUT-5.6** When displays change after launch, the application shall leave the main window where AppKit places it and track its resulting windowed frame.

**LAYOUT-5.7** If a display change interrupts a main window move or live resize, then the application shall save the final windowed frame.

**LAYOUT-5.8** While the main window is in native full screen, the application shall leave placement to AppKit and preserve its saved windowed frame.

**LAYOUT-5.9** When the user invokes Close Pane while the key window shows no focused pane, such as Settings, an empty main window, a connecting screen in place of a worktree, or a page whose only shell is in the hidden terminal drawer, the application shall close that window and leave the panes that it does not show open.

**LAYOUT-5.10** When the user invokes Close All (Option+Cmd+W, unless Ghostty's configuration gives that chord to a menu command), the application shall close every open window that has a close button and shall leave the panes open.

## STATE — Worktree Entry States

### STATE-1.x — State Definitions

**STATE-1.2** While a worktree entry is in the closed state, the sidebar shall display its type icon (house for the main checkout, branch for linked worktrees) in a dimmed foreground color.

**STATE-1.3** While a worktree entry is in the running state, the sidebar shall display its type icon tinted green.

**STATE-1.4** While a worktree entry is in the stale state, the sidebar shall display its type icon tinted yellow, with strikethrough text and grayed-out appearance on the label.

### STATE-2.x — Attention Overlay

**STATE-2.1** A worktree entry in any state may additionally have a worktree-scoped attention overlay, and each of its panes may additionally have a pane-scoped attention overlay keyed by pane. Worktree-scoped overlays are driven by the CLI (`ATTN-1.x`); pane-scoped overlays are driven by per-pane shell-integration events (`NOTIF-2.x`).

**STATE-2.3** While a worktree has notification text, the sidebar shall show it in the status line of that worktree, ahead of a working agent, regardless of the worktree running state.

**STATE-2.4** When the user views a worktree or pane, the application shall clear its notification overlays while preserving stopped-agent attention, including a finished turn, until the user leaves the worktree, the agent resumes, or the request is explicitly dismissed.

**STATE-2.5** When the CLI sends a clear message for a worktree, the application shall clear the worktree-scoped attention overlay. Pane-scoped overlays are not affected by CLI clear messages; they auto-clear on their own timers.

**STATE-2.6** When an attention overlay was set with an auto-clear duration, the application shall clear that overlay after the duration elapses, unless by then the overlay has already been cleared or replaced by a newer notification. Pane-scoped overlay timers are independent per pane.

**STATE-2.7** When a pane is removed from a worktree (user close, shell exit, or migration to a different worktree via `PWD-x.x`), the application shall drop that pane's pane-scoped attention entry from the source worktree.

**STATE-2.8** If a notify request specifies an auto-clear duration of zero or negative, then the application shall treat the notification as having no auto-clear timer (the overlay persists until cleared by the CLI or replaced by another notification).

**STATE-2.9** If a notify request specifies an auto-clear duration greater than 86400 seconds (24 hours), then the application shall clamp the duration to 86400 seconds rather than schedule a timer that could leak onto the main queue for days or years. This backs up the CLI's `ATTN-1.8` validation for non-CLI socket clients.

**STATE-2.10** When the application receives a `notify` message over the socket whose text is longer than 200 Character (grapheme cluster) units, the application shall silently drop the message rather than render or persist a blob the sidebar capsule cannot display cleanly. This backs up the CLI's `ATTN-1.10` validation for non-CLI socket clients (raw `nc -U`, web surface, custom scripts).

**STATE-2.11** When the user triggers Stop on a running worktree (`TERM-1.2`'s companion — tears down all panes at once while preserving the split tree for re-open), the application shall drop every pane-scoped attention entry on that worktree. Extends `STATE-2.7`'s per-pane rule to the all-panes-at-once case. Without this, a stale pane attention badge from before the Stop would reappear on the fresh pane's sidebar row when the user re-opens the worktree — same-`PaneSlotID` leaves are reused on re-open to preserve layout, so the attention dictionary must be cleared explicitly. The worktree-level `attention` slot (CLI-notify) is left untouched — it's a worktree-wide concern independent of which panes are alive.

**STATE-2.12** When the application launches and loads persisted `Attention` entries (worktree-level `wt.attention` or pane-level `wt.paneAttention[terminalID]`), for each one that carries a non-nil `clearAfter`, the application shall reschedule the auto-clear timer against the remaining time derived from `attention.timestamp + clearAfter` relative to the current clock. If the deadline has already passed, the timer shall fire on the next main-queue turn (zero-delay `asyncAfter`) and clear the stale entry immediately. Without this resume, a force-quit during a `--clear-after` window leaves the attention stuck in state.json forever because the original `DispatchQueue.main.asyncAfter` is in-memory only. For defensive handling of a persisted timestamp in the future (clock skew, hand-edit), the remaining window shall be clamped to the full `clearAfter` duration measured from now rather than a negative elapsed value.

**STATE-2.13** When the user leaves a worktree for another one, the application shall clear that worktree's finished turn that asks nothing, while a turn that asks a question stays until it is answered or dismissed.

## TERM — Terminal Lifecycle

### TERM-1.x — Starting Terminals

**TERM-1.1** When the user clicks a worktree entry in the closed state that has no saved split tree, the application shall create a single terminal pane with its working directory set to the worktree path and transition the entry to the running state.

**TERM-1.2** When the user clicks a worktree entry in the closed state that has a saved split tree, the application shall recreate terminal panes matching the saved split tree topology, each with its working directory set to the worktree path, and transition the entry to the running state.

**TERM-1.3** When the user triggers Stop on a running worktree that has processes which need quit-confirmation, the application shall present a confirmation dialog whose informative text identifies the worktree by its sidebar display name (per `WorktreeEntry.displayName(amongSiblingPaths:)` / `LAYOUT-2.15`), not its raw `branch` value. For worktrees on a detached HEAD or other git sentinel (`(detached)`, `(bare)`, `(unknown)` — see `PR-7.3`), the display name resolves to the directory basename, which reads naturally ("running processes in my-feature") whereas the raw branch would render as "running processes in (detached)".

**TERM-1.4** When the application reopens a closed worktree with a saved multi-pane split tree, it shall designate exactly one pane for worktree-level startup-command eligibility: the remembered primary pane when it is still present in the split tree. Focus changes shall not change the primary pane. State saved before primary-pane persistence shall migrate once from a valid retained focus, then tree order.

**TERM-1.5** When the user confirms Stop after the worktree changes during the dialog, the application shall stop the current terminals of the same worktree if it still exists.

### TERM-2.x — Switching Between Worktrees

**TERM-2.1** When the user switches from one running worktree to another, the application shall hide the previous worktree's terminal views without destroying the terminal surfaces or their running processes.

**TERM-2.2** When the user switches back to a previously running worktree, the application shall restore the terminal views with all processes still running.

**TERM-2.3** When the user switches back to a running worktree, the application shall restore keyboard focus to the pane that was focused when the user last switched away.

**TERM-2.4** When the user clicks directly on a terminal pane's view (independent of the sidebar pane-row), the application shall persist that pane as the worktree's last-focused pane in the same model field that `TERM-2.3` reads on return. A visual-only focus change (libghostty / NSView side) without a matching model update would let focus snap back to the first leaf on the next return visit.

**TERM-2.5** When the selected worktree changes, the application shall call `ghostty_surface_set_occlusion(surface, false)` for surfaces in the old selected worktree and `ghostty_surface_set_occlusion(surface, true)` without a redundant `ghostty_surface_refresh(surface)` for surfaces in the newly selected worktree. The boolean passed to `ghostty_surface_set_occlusion` is Ghostty's `visible` flag, not an `occluded` flag. When a terminal pane's `SurfaceViewWrapper` is mounted, focused, resized, or receives keyboard input while not yet visible, the application shall mark the surface visible so libghostty presents the current state. The application shall not derive hidden state directly from SwiftUI `.onDisappear`, because transient unmount/remount callbacks can race with focus and attach. If SwiftUI/AppKit reports a collapsed zero- or sub-pixel resize, then the application shall ignore that resize rather than forwarding a one-pixel size to libghostty, so background output does not accumulate scrollback wrapped at one column while the pane is hidden.

**TERM-2.6** On application restart, persisted `.running` worktrees shall be marked as rehydrated but only the currently-selected worktree shall immediately recreate libghostty surfaces and run `zmx attach`. Other running worktrees shall attach lazily when selected. This keeps hidden panes from rendering or reattaching while they are not displayed, and prevents a large saved workspace from delaying input in the pane the user is actually returning to.

**TERM-2.7** When a user clicks or types in a native Mac terminal pane, the application shall update the pane focus model used for dimming even when a scroll-view wrapper consumes SwiftUI tap gestures.

### TERM-3.x — Splitting

**TERM-3.1** When the user triggers a horizontal split, the application shall insert a new terminal pane to the right of the focused pane with a 50/50 ratio.

**TERM-3.2** When the user triggers a vertical split, the application shall insert a new terminal pane below the focused pane with a 50/50 ratio.

**TERM-3.3** The new terminal pane created by a split shall have its working directory set to the worktree root path.

### TERM-4.x — Resizing Splits

**TERM-4.1** The application shall display a draggable divider between split panes.

**TERM-4.2** When the user drags a divider, the application shall resize the adjacent panes so that the divider tracks the cursor's position inside the enclosing split container.

**TERM-4.3** When the user releases a divider drag, the application shall persist the new ratio in the worktree's split tree so that the layout survives app restarts. Intermediate positions during the drag need not be persisted.

**TERM-4.4** When a pane is removed from the split tree, the application shall forward the new layout size to libghostty so remaining panes reflow to fill the vacated space.

**TERM-4.5** When a window changes screens or displays are reconfigured, the application shall resynchronize each local terminal pane's content scale and backing-pixel viewport even if the scale is unchanged. While the window has no screen, the application shall preserve the last scale and size except for follower sizes supplied in pixels.

### TERM-5.x — Closing a Pane

**TERM-5.1** When the user closes a terminal pane, the application shall remove it from the split tree and allow the sibling pane to fill the vacated space.

**TERM-5.2** When the user closes the last terminal pane in a worktree, the application shall transition the worktree entry to the closed state.

**TERM-5.3** When an interactive shell exits normally, the application shall automatically remove the pane from the split tree and free its surface without requiring user action.

**TERM-5.4** When an auto-closed pane was the last pane in its worktree, the application shall transition the worktree entry to the closed state, matching the user-initiated close behavior.

**TERM-5.5** If `ghostty_surface_new` returns null (libghostty resource exhaustion, malformed config, or any internal rejection) when the application tries to create a terminal surface, the application shall skip the failed leaf and propagate a nil result to the caller rather than trap via `fatalError`. Callers shall treat nil as "surface creation failed": `splitPane` shall roll back its split-tree mutation so no dangling leaf is left behind; `addPane` (CLI `graftty pane add`) shall return a socket `.error("split failed")`; `createSurfaces` (worktree open) shall leave the leaf's surface dict entry empty so the view renders the `Color.black + ProgressView` fallback without crashing the app. Observed pre-fix: `graftty pane add --command ...` triggered a SIGTRAP inside `SurfaceHandle.init` whenever libghostty couldn't build the surface.

**TERM-5.6** When a terminal pane is removed (user close via Cmd+W, shell exit, CLI `graftty pane close`), the application shall promote `focusedPaneSlotID` to `remainingTree.allLeaves.first` ONLY if the removed pane was the currently-focused one. If a different pane was focused, `focusedPaneSlotID` shall stay on that pane — it's still present in the remaining tree, and the user's keystrokes should continue to route there. Pre-fix behavior (unconditional promotion to the first leaf) silently jumped focus whenever the user closed a pane other than their focused one, mirroring Andy's "furious when any tool kills a long-running shell unexpectedly" pain point in the focus-redirection dimension.

**TERM-5.7** When libghostty's `close_surface_cb` fires for a pane whose `SurfaceHandle` has already been torn down by Graftty (e.g. via `terminalManager.destroySurfaces(...)` during a `Stop Worktree` action), the application's close-event handler shall observe the missing surface handle and no-op rather than modifying the worktree's `splitTree`. Without this guard, the async close-event cascade that follows `Stop` would re-enter `closePane` for each leaf and strip them from the preserved split tree, emptying `splitTree` and violating `TERM-1.2`'s "re-open recreates the saved layout" contract. The guard applies only to library-initiated close events; user-initiated closes are covered by `TERM-5.8`.

**TERM-5.8** When the user explicitly invokes a pane close (`Cmd+W`, CLI `graftty pane close <id>`, or a context-menu Close action) against a leaf whose `SurfaceHandle` is absent — i.e. a phantom pane whose surface never created successfully because libghostty refused (OOM / resource pressure, `TERM-5.5`) — the application shall still remove the leaf from the worktree's `splitTree`. Without this, a phantom leaf is uncloseable: the sidebar renders a black / progress placeholder, `pane list` reports it, but every close path silently no-ops via `TERM-5.7`'s guard. The implementation seam is a `userInitiated` parameter on `closePane`: user paths pass `true` to bypass the handle guard; libghostty's async `close_surface_cb` passes `false` (default) so Stop cascades continue to preserve the tree.

**TERM-5.9** When `SurfaceHandle.setFrameSize` forwards a backing-pixel dimension to `ghostty_surface_set_size`, the conversion from `CGFloat` to `UInt32` shall be performed via a defensive clamp that maps `NaN` and values `≤ 1` to `1`, `+∞` and values `≥ UInt32.max` to `UInt32.max`, and all other finite values to their truncated `UInt32` representation. Naive `UInt32(max(1, Int(dim)))` traps on `NaN` and on out-of-`Int`-range values; SwiftUI `GeometryReader` has been observed to emit `.infinity` transiently during certain rebinding flows, and a trap on the view's layout pass crashes the whole process (every open pane dies). The helper is `SurfacePixelDimension.clamp(_:)` in GrafttyKit so the rule is unit-testable without an NSView host.

**TERM-5.10** When `NativePtySession.close()` is called while a `writeToSurface` callback is mid-execution on the PTY reader thread, the application shall block `close()` until that callback returns and shall ensure no further `writeToSurface` invocation occurs after `close()` has returned. The barrier prevents `SurfaceHandle.deinit` (which calls `close()` and then `ghostty_surface_free`) from racing with an in-flight `ghostty_surface_write_buffer` on the reader thread; without it, the reader dereferences the freed surface and aborts with `BUG IN CLIENT OF LIBPLATFORM: os_unfair_lock is corrupt`.

**TERM-5.11** If a terminal attachment fails, then the application shall preserve the pane without marking its shell exited or allowing ordinary typing to close it.

**TERM-5.12** When the user retries a failed terminal attachment, the application shall preserve the pane identity and session mapping, and ignore failure or close callbacks from its replaced surface.

**TERM-5.13** When attachment recovery confirms that the previous daemon is gone, the application shall reset shell readiness and exclude the previous shell PID until a replacement shell is observed.

**TERM-5.14** When a terminal surface is torn down with output blocked on the app mailbox, the application shall invalidate queued output, drain the mailbox until active output finishes, suppress callbacks to the retiring view, and keep the native surface alive until then.

**TERM-5.15** If terminal recreation fails during Retry, then the application shall keep the pane eligible for another retry and discard the disconnected surface.

**TERM-5.16** When an explicit terminal launch is replaced before its shell becomes ready, the application shall ignore the old launch's timeout and deliver the replacement input once on shell readiness.

**TERM-5.17** When a Mac terminal surface retires, the application shall deny pending native clipboard requests exactly once and reject new requests for that surface.

**TERM-5.18** When a Mac terminal closes during a blocked PTY write or resize, the application shall terminate the attach process without waiting for the operation and keep the master descriptor open until the operation completes.

**TERM-5.19** When a new local shell is unavailable, the host shall reject the launch before spawning zmx without blocking attachment to an existing session or checking a container path locally.

**TERM-5.20** When zmx confirms signal termination of a shell, the Mac shall retain output and offer Close and Restart without replaying startup input.

**TERM-5.21** When the user closes a pane that is running a process or an agent, the application shall name what is running and close the pane only after the user confirms; if the shell is idle or exits by itself, then the application shall close the pane without asking.

**TERM-5.22** When the application checks whether a pane is running something, it shall read the terminal's foreground process from the kernel, treating a shell at its prompt or an exited shell as idle.

### TERM-6.x — Stopping a Worktree

**TERM-6.1** When the user triggers Stop on a running worktree, if any of its panes is running a process or an agent, including an idle agent, then the application shall name what is running and stop the worktree only after the user confirms; if every shell is idle, then the application shall stop the worktree without asking.

**TERM-6.2** When the user confirms stopping a worktree, the application shall close and free all terminal surfaces in the worktree's split tree, preserve the split tree topology, and transition the entry to the closed state.

**TERM-6.3** When the application asks before closing a pane or stopping a worktree, it shall order the buttons as in the Delete Worktree dialog, so Return does not end running work and Escape cancels.

### TERM-7.x — Focus Management

**TERM-7.1** When the user clicks a terminal pane, the application shall set keyboard focus to that pane, whether another pane or a text field held it.

**TERM-7.2** The application shall support keyboard navigation between panes using directional shortcuts (e.g., Cmd+Opt+Arrow).

**TERM-7.3** When the user navigates between panes via directional keyboard (Cmd+Opt+Arrow, or libghostty's `goto_split` left/right/up/down actions), the application shall move focus to the leaf that is spatially adjacent in the requested direction — determined by walking the split tree from the focused leaf up to the nearest ancestor whose split orientation matches the motion axis and whose source-side subtree contains the current leaf, then descending into the opposite subtree's near-edge leaf. If no such ancestor exists, the application shall leave focus unchanged rather than wrapping around the tree in DFS order.

**TERM-7.4** When the application launches with a selected running worktree, the application shall send typing to that worktree's focused pane, whatever order its panes appear in and however long they take.

**TERM-7.5** When the user selects a worktree in the sidebar, the application shall promote the target pane view to the workspace.

**TERM-7.6** When the user invokes `Previous Pane` / `Next Pane` (libghostty's `goto_split:previous` / `goto_split:next`), the application shall cycle focus through the worktree's leaves in DFS (reading) order regardless of spatial layout. This is distinct from the directional arrow-key navigation in `TERM-7.3` — round-robin cycling is an intentional second mode, not a fallback.

**TERM-7.7** When the application focuses a pane that is not on screen yet, as after a split or a tab switch, the application shall send typing to that pane once it appears, even if another pane holds the keyboard, and a pane that reappears without being the focused one shall not take the keyboard from another pane.

### TERM-8.x — Context Menu

**TERM-8.1** When the user right-clicks a terminal pane, the application shall display a context menu. When the user Control-clicks with the left mouse button on a terminal pane, the application shall display the same context menu, unless the terminal has enabled mouse capturing in which case the click shall be delivered to the terminal as a right-mouse-press instead.

**TERM-8.2** The context menu shall contain the following items, in this order, separated by dividers as shown:

**TERM-8.3** When the user selects "Copy", the application shall copy the current terminal selection to the system clipboard.

**TERM-8.4** When the user selects "Paste", the application shall insert the system clipboard's text contents into the terminal.

**TERM-8.5** When the user selects "Split Right", "Split Left", "Split Down", or "Split Up", the application shall create a new terminal pane adjacent to the focused pane in the corresponding direction.

**TERM-8.6** When the user selects "Reset Terminal", the application shall reset the terminal's screen and state to a pristine post-init condition.

**TERM-8.7** When the user selects "Toggle Terminal Inspector", the application shall toggle the display of libghostty's built-in debug inspector overlay on the terminal.

**TERM-8.8** While a terminal pane is in read-only mode, the "Terminal Read-only" menu item shall display a checkmark.

**TERM-8.9** When the user selects "Terminal Read-only", the application shall toggle the terminal's read-only state — in read-only mode the terminal renders updates but drops keyboard input from the user.

**TERM-8.10** When the user opens the right-click context menu on a pane via `TERM-8.1`, the application shall include the Move-to-worktree items defined by `PWD-1.1`, `PWD-1.2`, and `PWD-1.3` in the position specified by `TERM-8.2`. The semantics — cwd-matching, disabled-when-no-match, same-repo-only submenu, sanitized display labels per `GIT-2.10` — are inherited from those requirements; this requirement only fixes the menu position and the surface (Ghostty terminal pane) where the items appear, mirroring what's already required on the sidebar pane row.

**TERM-8.11** When a selected terminal line has an indented continuation whose first word would not fit within the current terminal columns, the application shall join the lines and remove continuation indentation while preserving paragraph, item, and code boundaries.

**TERM-8.12** When a selected agent transcript begins with a `└` or `⎿` line-numbered diagnostic and ends with an expansion hint, the application shall copy each visible entry as one line and omit the expansion hint.

**TERM-8.13** When a selected code block starts after the first line's number gutter and later rows have a consistent numbered gutter, the application shall omit the later gutter numbers while preserving diff markers and code indentation.

**TERM-8.14** When a terminal selection starts mid-line, the application shall include the starting column when checking whether the next word fits on the first row, while preserving paragraph, item, and code boundaries.

**TERM-8.15** When a terminal clipboard write requires confirmation, the application shall discard it before changing the pasteboard.

**TERM-8.16** When Ghostty keybinds load or change after the menu bar was built, the application shall refresh the menus so each command shows its shortcut and the shortcut works without first opening the menu.

**TERM-8.17** The Mac menu bar shall list Next Pane and Previous Pane once each, and the application shall still perform the other Ghostty shortcuts for moving between panes and tabs whether a terminal or other content has keyboard focus.

**TERM-8.18** The View menu shall offer to show or hide the sidebar, the terminal drawer, and the agents column, name each item by what it will do, and disable an item while the window has nothing for it to show.

**TERM-8.19** The application shall reserve Cmd+Comma for its own Settings, and shall list Open Ghostty Settings with a shortcut only when Ghostty's configuration gives `open_config` another chord.

### TERM-9.x

**TERM-9.1** When the user activates "Reload Ghostty Config"

**TERM-9.2** When the user activates "Open Ghostty Settings"

### TERM-10.x

**TERM-10.1** When the user drops one or more file URLs onto a terminal pane, the application shall insert each file's POSIX path at the cursor position. Paths that contain shell-special characters shall be POSIX-single-quoted (internal `'` rendered as `'\''`) so the inserted text can be passed unchanged to bash/zsh; paths made entirely of shell-safe characters shall be inserted verbatim. Multiple paths shall be joined with a single space, matching how Ghostty.app, Terminal.app, and iTerm2 render multi-file drops.

**TERM-10.2** When the user presses Ctrl+V in a remote Linux terminal on Mac, the application shall consume the press, repeats and release for a clipboard image and preserve normal key handling otherwise.

**TERM-10.3** When a Mac uploads a clipboard image to a Linux pane, the application shall send a named PNG through file upload and release queued input only after the matching host confirmation.

**TERM-10.4** When a sidebar worktree is dropped on a writable Mac terminal, the application shall insert its team address without submitting it, even in an unfocused pane, and reject read-only or composing targets.

### TERM-11.x

**TERM-11.1** When pane layout settles and no remote client is attached to the zmx session, the application shall resize the zmx PTY to the current libghostty grid size without waiting for user input.

**TERM-11.2** While no remote client is attached and layout has settled, a libghostty viewport callback shall resize the zmx PTY immediately, before any user input.

**TERM-11.5** The application shall track the number of remote clients attached to each zmx session; a session is remote-attached while its count is positive, and an observer fires when the count returns to zero.

**TERM-11.6** When input arrives before layout has settled, the application shall still defer PTY sync until layout settles rather than resize the PTY to the pre-layout grid.

**TERM-11.7** While layout has not settled, the application shall not forward viewport callbacks to the zmx PTY even after input.

**TERM-11.8** User-input scopes annotate libghostty callback bytes for input routing only; they no longer claim resize ownership.

**TERM-11.9** While a rapid sequence of libghostty viewport callbacks arrives, the application shall forward the first resize to the zmx PTY immediately and coalesce the remainder, delivering at most one trailing resize with the latest dimensions per quiet window, so a divider drag emits a bounded SIGWINCH stream that always ends at the final size.

**TERM-11.10** When a zmx-backed pane's surface is created or recreated, the application shall defer spawning the `zmx attach` client until the owning view's first layout settles, so the attach replay is parsed into a grid already at its settled size rather than the pre-layout placeholder. An explicit background workflow with no guaranteed mounted view may start the backend early and shall reconcile the live grid on first visibility per TERM-11.17.

**TERM-11.11** A show-time reconcile shall forward the live libghostty grid to the zmx PTY unless libghostty has yet to report that grid (TERM-11.29), not short-circuiting on an in-sync comparison against the optimistic last-forwarded record — a same-size forward is a kernel no-op (no SIGWINCH) so it never churns the TUI, while a Mac/daemon size divergence is always corrected on the next show instead of being hidden by a false in-sync check. The failure case that makes the optimistic record unsafe to trust is exercised by `TERM-11.15`.

**TERM-11.12** While the zmx session has not yet started, the application shall queue PTY writes and deliver them in order once the session starts (after any queued resize) — a `pane add --command` issued before the pane's first layout shall not be dropped.

**TERM-11.13** When a pane re-enters the visible set, the application shall forward the live libghostty grid to the zmx PTY unless libghostty has yet to report that grid (TERM-11.29) — so a row count latched while the surface was occluded (which libghostty never re-reported because the grid had no delta to emit) is corrected on every show rather than hidden by an optimistic last-forwarded record. A same-size forward is a kernel no-op (no SIGWINCH), so plain focus switches do not churn the TUI; a drifted grid produces exactly one real resize.

**TERM-11.14** When a kept-alive pane is switched back to and the live grid differs from the PTY, the application shall forward exactly that live grid once (a single real resize / SIGWINCH) and never a synthetic rows-1/rows bounce.

**TERM-11.15** When a forward to the PTY fails (a swallowed resize error), the application shall not record it as the last-forwarded size; a subsequent show reconcile shall re-forward the live grid and correct the divergence rather than treat the failed size as in sync.

**TERM-11.16** When AppKit resizes a zmx-backed terminal view, the application shall update libghostty's surface size before marking the pane visible and reconciling zmx to the live grid, so the show-time reconcile cannot forward the previous row count during a real resize.

**TERM-11.17** When a zmx-backed pane starts while backgrounded before its view lays out and then enters the visible set for the first time, the application shall forward the current live libghostty grid to the running zmx PTY unconditionally, without waiting for a later layout-settled or viewport callback; a same-size forward is a kernel no-op, so ordinary focus switches do not create harmful resize churn.

**TERM-11.18** When a local terminal view joins a window after receiving an offscreen frame size or its backing properties change, the application shall resynchronize libghostty's content scale and backing-pixel viewport in that order even if its point size did not change.

**TERM-11.19** When libghostty posts a wakeup notification, the application shall defer its tick to the main queue without running it inline or waiting for the main queue on the posting thread.

**TERM-11.20** When libghostty reports a viewport resize whose cell grid equals the bound live window size, the application shall forward the live window's pixel dimensions instead of the callback's, so every forward of one grid carries identical pixel fields and a same-grid forward never raises a spurious SIGWINCH.

**TERM-11.21** When a Mac pane resumes leading after applying an attachment grid, the application shall restore its full viewport before resizing the terminal, regardless of scrollbar style.

**TERM-11.22** When an off-main Ghostty action reaches the main queue after its surface is closed or replaced, the application shall drop the action without reading C surface state or routing it to a replacement surface.

**TERM-11.23** When a Ghostty action is deferred to the main queue, the application shall copy each consumed borrowed payload before the callback returns and preserve live-surface and app-scoped routing.

**TERM-11.24** When a new zmx session inherits a controlling client's dimensions, the native backend shall start its PTY at those dimensions even if its unmounted host renderer reports another grid.

**TERM-11.25** When a new pane inherits startup dimensions from an existing pane, the application shall use that pane's attached display owner's grid, falling back to its host viewport when it has no owner.

**TERM-11.26** When an authoritative viewport sync supersedes a pending drag resize, the application shall cancel its quiet window so the next resize can be forwarded immediately.

**TERM-11.27** When an engaging write is queued before a Mac follower attaches, the application shall use its startup grid to take control and deliver the write.

**TERM-11.28** When a Mac terminal backend closes while draining its startup input, the application shall discard the rest of the queued input.

**TERM-11.29** When a pane is shown at a new size while libghostty has yet to apply that size, the application shall leave the PTY resize to libghostty's own report of the change, so the prompt the shell redraws is not then erased.

### TERM-12.x — Paged History on Mac and Mobile

**TERM-12.1** When Graftty on Mac or mobile opens a terminal through a paging-capable attachment, the application shall restore the current screen and parser state with a bounded recent-history allowance before fetching older history, without serializing or transferring the complete retained history on the initial path.

**TERM-12.2** When the user approaches the oldest loaded history on Mac or mobile, the application shall request the next contiguous older page and retain fetched pages in a bounded in-memory cache, without requesting the entire remaining history.

**TERM-12.3** While older history is loading, the application shall continue applying live output and forwarding authorized user input without waiting for history completion, with bounded history work and queued history bytes.

**TERM-12.4** When a history page arrives, the application shall validate its session incarnation, checkpoint, screen, and page position before importing it, reject stale or duplicate pages, and preserve a contiguous history range without mixing content across checkpoints.

**TERM-12.5** When older history is inserted while the user is reading or selecting text, the application shall preserve the visible content anchor and selection on Mac and mobile; when the user follows live output, history insertion shall preserve that following behavior.

**TERM-12.6** When the terminal grid changes while history is pending, the application shall preserve access to retained older history through compatible reflow or explicit checkpoint recovery, reject incompatible page replies, and never treat discarded pages as successfully loaded.

**TERM-12.7** If a history request fails or its checkpoint expires, then the application shall keep the live terminal and already loaded content usable, distinguish unavailable history from fully loaded history, and provide explicit retry or recovery without silently removing the reader's current content.

**TERM-12.8** When the user selects an already mounted and connected Mac terminal, the application shall reuse its terminal state and loaded history without opening a replacement attachment or fetching a replacement checkpoint solely because of selection.

**TERM-12.9** When either endpoint lacks a compatible paged-history protocol or snapshot codec, the application shall select the existing VT attach path before rendering binary snapshot data, and shall not interleave that fallback with a partially imported checkpoint.

**TERM-12.10** When a paged attachment closes or a checkpoint is replaced, the application shall cancel its pending history requests and release its checkpoint resources; while attachments remain open, the host shall bound retained checkpoint resources across clients.

**TERM-12.11** When a mobile client requests paged attachment, the application shall negotiate support before accepting a bounded current-screen checkpoint and keep live output separate from requested history.

**TERM-12.12** When a client negotiates paged terminal attachment, the host shall send the current-screen checkpoint before an ownership hello, preserve live VT byte ordering, and send older history only in response to a bounded history request.

**TERM-12.13** While a mobile terminal displays a paged checkpoint, the application shall preserve its authoritative columns and rows in a canvas fitted to the pane width, allow vertical scrolling through overflow and history, and map touch and selection coordinates through that canvas.

**TERM-12.14** While an authoritative canvas is active, the application shall disable native font pinch through selection transitions and restore its prior state when the canvas is released.

**TERM-12.15** When zmx requests a paged client's size after transferring leadership, the application shall resend its latest explicitly requested grid without resizing a passive attachment.

**TERM-12.16** If a paged terminal socket write fails after sending part of an IPC frame, then the application shall close that attachment before sending another frame.

**TERM-12.17** When the renderer requests clipboard types only, the application shall report available text types without reading clipboard contents or taking display control.

**TERM-12.18** While a follower has unused vertical space above its width-fitted live grid and earlier rows are loaded, the application shall fill that space with available scrollback, clipping the oldest row when needed, without changing the leader's grid, cursor, or selection, bounded to 262144 additional cells.

**TERM-12.19** When a paged attachment receives repeated requests for the same grid, the application shall send one resize until the grid changes, while still answering explicit daemon size requests.

**TERM-12.20** While a mounted mobile follower has space for older rows above its live screen, the application shall request history for that visible space without scrolling, and stop prefetching for that space when it is filled or the follower canvas is released.

**TERM-12.21** When a mobile terminal with a runtime font adjustment becomes a follower, the application shall render additional history using its current font metrics.

**TERM-12.22** While a mobile terminal follows another display, the application shall allow local canvas zoom and horizontal scrolling without changing the native grid or font, and restore the physical viewport when it becomes leader.

**TERM-12.23** When a Mac attachment prefetches older history, the application shall install the current screen first and fetch at most one bounded history page at a time, including history on the inactive screen.

**TERM-12.25** When a native paged attachment negotiates pixel-size support, the application shall send current pixel metadata before each changed window size and daemon-requested size reply, including changes that preserve the cell grid.

**TERM-12.26** While a remote Mac follows a paged terminal, the application shall retain the last in-band source grid through ownership updates and restore-pin release until it becomes the display owner.

**TERM-12.27** While a remote Mac awaits or imports its initial terminal checkpoint, the application shall defer owner grid synchronization until that checkpoint is installed, then release the viewport without fetching older history.

**TERM-12.28** When an unloaded local Mac pane attaches to a paging-capable daemon, the default host-managed backend shall use native screen restoration and background history import without replaying history as terminal output.

**TERM-12.29** When a paged resize request carries zero pixel dimensions, the application shall treat the pixel size as unspecified and keep the last negotiated pixel metadata, so a grid-only follower repair never writes a zero pixel size into the session PTY or re-sends an unchanged grid.

**TERM-12.30** While a mobile follower scrolls older output, the application shall preserve its latest local row and fractional offset through delayed native scrollbar acknowledgements without repositioning the scroll view.

**TERM-12.31** When an older mobile terminal frame completes presentation after a newer frame of the same size, the application shall retain the newer frame without flickering back to the older image.

**TERM-12.32** When native navigation supersedes a pending mobile follower scroll request, the application shall accept the current native row even if the local acknowledgement was coalesced.

**TERM-12.33** When a mobile follower has no live native scrollbar query, the application shall accept native navigation without waiting for a local row acknowledgement.

**TERM-12.34** While a mobile follower displays full-width scrollback rows, the application shall preserve each row's columns and order across repeated history refreshes.

**TERM-12.35** When a renderer requests clipboard text together with available types and display control can be reclaimed, the application shall return both the exact text bytes and available types after reclaiming control.

**TERM-12.36** When a detached local Mac pane is mounted again, the application shall retain every history line, including history shorter than one viewport, through native paging or legacy replay.

**TERM-12.37** While a Mac terminal backfills history, the application shall preserve access to older pages when live output edits the active screen or reallocates its page storage.

**TERM-12.38** If live output resets a restored Mac terminal or explicitly erases its history, then the application shall reject pending older pages without restoring the discarded history.

**TERM-12.39** When the Mac takes control of a restored paged terminal from mobile, the application shall resize to the Mac viewport and keep the terminal attachment available for input and live output.

**TERM-12.40** While a paged terminal produces events faster than its renderer consumes them, the application shall preserve event order with bounded buffering, wait for available space without polling, and release a waiting reader when the attachment closes.

**TERM-12.41** While a local Mac follows a paged terminal, the application shall preserve the last in-band source grid when a temporary restore pin is released, independently of ownership metadata.

**TERM-12.42** While a native Mac terminal consumes a paged source stream, the application shall preserve its parser grid and synchronized output across local viewport and font resizes, report source dimensions, and release the source grid before legacy fallback.

**TERM-12.43** When retained history contains dense wide-character rows, the application shall transfer contiguous bounded pages on Mac and mobile without reporting a memory limit solely because a native page exceeds the transport budget, preserve identical retries, and continue scrolling and live output across checkpoint recovery.

**TERM-12.44** If the host cannot fit a history row within its page transport budget, then the application shall distinguish that refusal from local memory exhaustion, stop automatic retries, and preserve loaded content until explicit checkpoint recovery.

**TERM-12.45** When an older daemon refuses an oversized history page, the application shall report the host page limit without automatic retries and continue live terminal input and output.

**TERM-12.46** When a display owner sends complete terminal mouse reports through an owner-authorized SSH paged attachment, the application shall deliver those bytes without requiring daemon keyboard leadership, preserve ordinary keyboard leadership and passive input behavior, and keep input in order.

**TERM-12.47** While a session's scrollback fits within libghostty's default 50,000,000-byte page budget, the zmx daemon shall retain every row, so a Mac pane reattaching to a 20,000-line session restores every line instead of only the newest 10,000,000 bytes of pages.

**TERM-12.48** When a terminal's height changes within its current backing pages without changing its columns, the application shall keep retained older history fetchable on Mac and mobile without requiring a replacement checkpoint, including after a height round trip.

**TERM-12.49** If a height increase exposes older backing pages to live screen edits, then the application shall require checkpoint recovery on Mac and mobile even after the original height is restored, rather than import potentially edited history.

**TERM-12.50** When a Mac terminal receives a live source-grid acknowledgment, the application shall update its parser grid without refitting the owner viewport or entering checkpoint-restore presentation.

**TERM-12.51** If restoring a terminal checkpoint fails, then the application shall leave the restoring state, offer recovery from the live screen, and accept the same checkpoint when it arrives again.

**TERM-12.52** If a terminal checkpoint installation stalls, then the application shall fail the attachment within its restore deadline, leave the restoring state, and reject late completion from the stalled installation.

**TERM-12.53** When a mobile checkpoint arrives before its terminal surface mounts, the application shall install the checkpoint after the first mount and then parse live output at the checkpoint grid without requiring navigation.

**TERM-12.54** If applying a terminal source grid stalls, then the application shall fail the attachment within its restore deadline and release the wait on disconnect or cancellation so recovery can replace the stalled renderer.

**TERM-12.55** When a checkpoint installation completes or fails in the current attachment, the application shall retain only its latest elapsed installation duration and outcome for diagnosis without retaining snapshot contents.

**TERM-12.56** When live output fills the native app mailbox in a Mac paged attachment, the application shall keep main available to drain messages and apply subsequent output and control events in order.

**TERM-12.57** When a local Mac paged attachment receives title output that exceeds the native mailbox capacity, the application shall parse it off main and render its final output before reporting shell exit.

**TERM-12.58** When a Mac remote attachment closes during native parsing, the application shall stop admitting surface calls, drain the mailbox while joining parsing, and reject cancelled or late output before the surface is freed.

**TERM-12.59** When a Mac paged surface retires after native grid completion but before its renderer resumes, the application shall reject pending presentation callbacks.

**TERM-12.60** When a remote viewer scrolls toward unloaded history, the application shall pipeline a bounded window of at least two history pages in flight and continue only while the viewport needs history, without initial prefetch or recurring polling.

**TERM-12.61** When peers negotiate binary terminal paging, the application shall carry checkpoint and history bytes without base64 expansion while preserving their identities, limits, and complete payloads.

**TERM-12.62** When an SSH client requests binary-v1 paging before attachment, the host shall encode checkpoints and pages as binary while retaining JSON for clients that omit or request an unsupported encoding.

**TERM-12.63** If local eager history fails to send or times out, then the application shall release the restored source grid without waiting for another terminal event.

**TERM-12.64** When a mobile follower's current content fits within its viewport, vertical scroll intent shall request older history without requiring an offset change, while layout and horizontal gestures shall not request history.

**TERM-12.65** When an initial remote Mac owner resize changes the checkpoint width before history is read, the application shall refresh that checkpoint at the new width and keep older rows reachable on scroll demand.

**TERM-12.66** When a resolved history navigation shortcut is pressed, the application shall arm on-demand history loading while leaving native key handling intact, and shall publish those resolved shortcuts to paired viewers.

**TERM-12.67** If an expired history recovery finishes after a newer recovery begins, then the application shall ignore the stale completion and preserve the newer recovery state.

**TERM-12.68** When an agent input request appears, changes, or clears on Mac or mobile, the application shall update a single-line banner below the pane controls without covering recovery controls or resizing a Mac or embedded mobile terminal. While the banner is visible, the application shall offer a way to read the full question and a visible control that hides the banner for that request while keeping the question pending and the terminal size fixed.

**TERM-12.70** When a Mac terminal applies an authoritative source-grid change, the application shall preserve retained prompt and input rows and their rendered content rather than blank them for shell redraw.

**TERM-12.71** When a mobile follower's scroll crosses a row boundary, the application shall present the scrolled rows in the same main-actor turn that moves its live screen, so no displayed frame shows the text a row away from its scroll position.

**TERM-12.72** When a mobile follower's scroll changes the history rows shown above its live screen, the application shall present those rows in the same main-actor turn that moves their display.

**TERM-12.73** While retained terminal history remains readable, the application shall show checkpoint recovery only after user history interaction at the oldest loaded boundary on Mac and mobile, preserve retained content, and hide the warning when the reader moves away.

**TERM-12.74** If a Mac initial owner resize times out after the user requests history, then the application shall retain that demand and show recovery at the loaded-history boundary.

**TERM-12.75** While a terminal view is detached, the application shall preserve its pending rebuild even if its bounds remain usable.

**TERM-12.76** When a remote Mac types before its first ownership snapshot, the application shall queue that input and allow a fresh takeover after a later ownership change.

**TERM-12.77** While a remote Mac follows another display, the application shall discard native terminal replies that lack user input context without requesting ownership.

**TERM-12.78** When terminal teardown triggers a reentrant rebuild request, the application shall retain it until the active rebuild completes.

**TERM-12.79** While a remote Mac is waiting for display control, the application shall hold native input until the host confirms ownership.

**TERM-12.80** When a remote Mac loses display control or closes, the application shall discard all terminal writes that have yet to reach the socket.

**TERM-12.81** When a remote Mac becomes the display owner of a paged terminal whose source grid differs from the viewport, the application shall send the viewport size after installing the initial checkpoint, even if the ownership snapshot matches the viewport.

**TERM-12.82** When peers negotiate binary-v2 terminal paging, PagedTerminalBinary shall compress checkpoint and page payloads, decode both v1 and v2 frames losslessly, and reject decompressed payloads exceeding paging limits.

**TERM-12.83** When a terminal client reports `visibility(.hidden)`, the host shall pause live PTY output streaming and replay only missed bytes on returning to `visible`; when `visibility(.preview)` is active, the host shall suppress raw live PTY streaming, throttle updates to delta bytes when missed output is small and fall back to compact viewport checkpoints on overflow or above threshold, and replay missed delta bytes on returning to `visible` before forcing a full checkpoint.

**TERM-12.84** When a client pipelines two or more history page requests in flight on a paged terminal channel, `TerminalSessionHandler` shall forward them in strict FIFO order without dropping concurrent requests and deliver each page back to the client.

**TERM-12.85** While a mobile follower fills spare height with scrollback, the application shall count each loaded row once in the scroll range and scrollback map and keep the oldest row at the top when the content exceeds the viewport.

## GIT — Worktree Discovery & Monitoring

### GIT-1.x — Initial Discovery

**GIT-1.1** When a repository is added, the application shall run `git worktree list --porcelain` and populate the sidebar with all discovered worktrees in the closed state.

**GIT-1.2** When the user picks a folder in the Add Project flow and `git worktree list --porcelain` fails on that folder (not a git repository, missing `git` binary, permission denied), the application shall present an `NSAlert` showing the folder path and the underlying error message, rather than silently returning from the Task. Without this, the user clicks a menu, picks a folder, and sees nothing happen — no log, no error, no repo added.

**GIT-1.3** When the pre-`discover` step `GitRepoDetector.detect(path:)` throws while resolving the user-picked folder (e.g. the `.git` file exists but is unreadable due to permissions or a truncated write), the application shall present an `NSAlert` mirroring `GIT-1.2` rather than swallowing the throw via `try?`. Pre-fix the sync-detect path was the one remaining silent-return in the Add Project flow — the async discover path (`GIT-1.2`) and the Delete Worktree path (`GIT-4.11`) already alert on throws, so the sync-detect throw stood out as the odd silent failure.

**GIT-1.4** When `GitRepoDetector.detect(path:)` reads a linked worktree's `.git` file and finds a `gitdir: <path>` entry, it shall resolve a relative `<path>` against the worktree directory (the directory containing the `.git` file) rather than feeding it verbatim to `realpath(3)`. Git ≥ 2.52 with `worktree.useRelativePaths=true` writes entries like `gitdir: ../repo/.git/worktrees/name`; passing that to `realpath` resolves against the process cwd — usually unrelated to the worktree dir — so the returned `repoPath` was wrong and the Add Project flow attached a dragged worktree to the wrong repo (or none at all). The absolute-gitdir case (older git and the default config) is unaffected. Mirrors `GIT-3.14`'s same-class fix in `WorktreeMonitor.resolveHeadLogPath`.

**GIT-1.5** When the user adds as a project a folder with no .git entry up to the filesystem root, the application shall offer Add Without Git, Initialize Git Repository and Cancel, with Add Without Git as the choice for Return and Cancel as the choice for Escape, so that a stray Return leaves the folder unchanged.

**GIT-1.6** When the user chooses Initialize Git Repository at add-time, the application shall run `git init` followed by `git commit --allow-empty -m \

**GIT-1.7** When the user chooses Add Without Git, the application shall register a repository entry whose isGitTracked is false and whose worktree list contains exactly one entry with path equal to the folder path and branch equal to \

### GIT-2.x — Filesystem Monitoring

**GIT-2.1** While a repository is in the Mac sidebar, the application shall watch `.git/worktrees/` with FSEvents so an external worktree appears even when Git finishes writing its metadata after the directory was discovered.

**GIT-2.2** When a change is detected in `.git/worktrees/`, the application shall re-run `git worktree list --porcelain` and reconcile the results against the current model.

**GIT-2.3** While a repository is in the sidebar, the application shall watch each worktree's directory path for deletion using FSEvents.

**GIT-2.4** While a repository is in the sidebar, the application shall detect every operation that moves a worktree's HEAD — including commits on the current branch, `checkout`, `switch`, `reset`, `merge`, and `rebase` — and surface each as a HEAD-reference change.

**GIT-2.5** While a repository is in the sidebar, the application shall watch `<repoPath>/.git/logs/refs/remotes/origin/` using FSEvents so that any operation which advances a remote-tracking ref — `git push` (the common `gh pr create` path), `git fetch`, and prune — surfaces as an origin-ref change. One watch per repository covers all linked worktrees, since they share the main checkout's git directory.

**GIT-2.6** While a worktree is non-stale and its monitor was created with content watching enabled (`GIT-2.13`), the application shall recursively watch the worktree's directory with `FSEventStreamCreate` (coalescing latency 0.5s) so that working-tree edits, stages / unstages via `.git/index`, and untracked-file creation surface as content-change events. Events for the worktree root, the bare `.git` directory, and the `.git/objects/` subtree shall be filtered out: the root and `.git` are coarse parent-mtime bumps that fire alongside more specific descendant events and carry no additional signal, and `.git/objects/` is pure pack-churn noise from `git gc` / pack writes. The watched path shall be resolved via `realpath(3)` before use because FSEvents always reports canonical paths (e.g. `/private/var/...` rather than `/var/...`) and an unresolved root makes the filter's `hasPrefix` comparison miss every event. The membership, origin-ref and working-tree watchers use FSEvents to observe changes below a directory.

**GIT-2.8** While repositories are in the sidebar, the application shall scan local `refs/remotes/origin/*` for at most four repositories per ten-second tick without contacting the network and advance a round-robin cursor so every repository is scanned within `ceil(repoCount / 4)` ticks. The scan shall maintain repo-scoped locally-known remote branch names and shall not replace the repo-level fetch cadence that discovers branches created from another clone.

**GIT-2.9** When the origin-ref watcher from `GIT-2.5` observes a remote-tracking ref movement, the application shall refresh the repo's local remote-branch set before deciding which worktrees should receive PR/MR polling.

**GIT-2.10** When the application renders a worktree's branch name in the UI (the breadcrumb bar per `LAYOUT-1.3` and the secondary dimmed caption in the sidebar row), it shall read this property rather than `WorktreeEntry.branch`. `displayBranch` strips every Unicode bidirectional-override scalar (same ranges as `PR-5.5`) so a collaborator-controlled branch name like `"feat\u{202E}lanigiro"` — which git accepts and which propagates into `state.json` via `git worktree list --porcelain` — can't render RTL-reversed in the breadcrumb or row. `branch` itself is preserved unchanged so downstream `git` subprocess calls, `gh pr list --head <branch>`, and the `PRStatusStore.isFetchableBranch` gate keep operating on the real ref. This is the same strip-not-reject policy `PR-5.5` uses for externally-sourced text.

**GIT-2.11** When recurring remote-branch polling scans local Git refs, the application shall time-bound every subprocess so a filesystem-blocked repository releases its in-flight slot and retained pipe descriptors without requiring an application restart.

**GIT-2.12** If a repository's remote-branch scan remains in flight past the 30-second abandonment threshold, then the application shall treat that scan as abandoned, start a fresh scan for the next refresh request, and discard the abandoned scan's late result.

**GIT-2.13** While the monitor's owner has not opted in to content-change events, the application shall not arm the working-tree content watcher from `GIT-2.6`, because only the headless host's maintenance loop consumes those events and an unconsumed recursive stream still runs its path filter on every build-output write.

**GIT-2.14** When GitRunner launches a host Git command, the application shall override repository hooks, filesystem monitor, external diff, and SSH command configuration and enable system SSH only for an explicit transport operation.

**GIT-2.15** When a linked worktree's index, reflog or lock files change and its repository does not use reftable storage, the Linux worktree monitor shall not report a change to the repository's worktree list; it shall report one when a worktree is added, removed, locked, moved, or switches branch.

**GIT-2.16** While remote-tracking refs are unchanged, the Linux worktree monitor shall inspect only their directories, and it shall detect any created, updated or deleted ref regardless of how many exist.

### GIT-3.x — Change Handling

**GIT-3.1** When a new worktree is detected, the application shall add a new entry in the closed state and briefly flash its background highlight.

**GIT-3.2** When a worktree is removed via `git worktree remove`, the application shall transition the entry to the stale state.

**GIT-3.3** When a worktree's directory is deleted externally, the application shall transition the entry to the stale state.

**GIT-3.4** While a worktree entry is in the stale state and was running, the application shall keep terminal surfaces alive until the user explicitly stops the entry, manually dismisses it per `GIT-3.10`, or its one-hour automatic dismissal deadline expires per `GIT-3.21`.

**GIT-3.5** When a worktree's HEAD reference changes, the application shall update the entry's branch label in the sidebar.

**GIT-3.6** While a worktree entry is in the stale state, the context menu shall include a "Dismiss" action that removes the entry from the sidebar and drops its cached PR status, divergence stats, and any other per-path observable state so a future worktree added at the same path starts from a clean slate.

**GIT-3.7** When a worktree entry in the stale state reappears in `git worktree list --porcelain` output (e.g., after a transient FSEvents glitch, a `git worktree repair`, or a force-remove followed by a fresh `git worktree add` at the same path), the application shall transition the entry back to the closed state and adopt any updated branch label.

**GIT-3.8** When the user clicks a stale worktree entry whose directory still exists on disk (the stale state was a lingering artifact of a prior transient filesystem event), the application shall resurrect the entry to the closed state, clear any leftover split tree referencing destroyed surfaces, and proceed with the normal closed→running transition so terminals start rather than the content area showing the `Color.black + ProgressView` terminal-not-yet-created placeholder indefinitely.

**GIT-3.9** When resurrecting a worktree entry that was stale-while-running (per `GIT-3.4`, which kept surfaces alive across the stale transition), the application shall tear down every terminal surface in the entry's previous split tree *before* creating the fresh surface for the resurrected entry, so the old surfaces' render/IO/kqueue threads stop rather than running orphaned — orphaned surfaces have been observed to corrupt libghostty's internal `os_unfair_lock` during window resize and SIGKILL the app.

**GIT-3.10** When the user triggers "Dismiss" on a stale worktree whose surfaces are still alive per `GIT-3.4` (stale-while-running), the application shall tear down every terminal surface in the entry's split tree before removing the entry from the model, and shall clear `selectedWorktreePath` if the dismissed worktree was currently selected. Skipping the surface teardown is the same orphan-surfaces shape as `GIT-3.9` (different entry point) and has the same crash signature.

**GIT-3.11** `WorktreeMonitor`'s `DispatchSource` watchers (worktree paths, HEAD reflogs and the membership fallback) shall release their underlying file descriptors on cancel. Specifically: `createFileWatcher` installs `source.setCancelHandler { close(fd) }`, and no `watch*` method shall override that handler — DispatchSource allows only one cancel handler per source, and an override silently leaks the fd. A long-running session that churns repos (add/remove, stale/resurrect) would otherwise monotonically grow its open-fd count and eventually hit macOS's 256-fd ulimit, failing every subsequent `open` (including socket accepts, terminal PTYs, and config reloads).

**GIT-3.12** When `GitWorktreeDiscovery.discover(repoPath:)` throws (missing `git` binary, non-repo path passed due to a stale state.json entry, subprocess exceeding the timeout, transient FS glitch), the application shall log the failure via `NSLog` at every call site in `GrafttyApp` — `reconcileOnLaunch`, `worktreeMonitorDidDetectChange`, and `worktreeMonitorDidDetectBranchChange` — rather than swallow via `try?`. Analogue of `ATTN-2.7` / `PERSIST-2.2`. Without this, a transient discovery failure silently skips that repo's reconcile tick: Andy creates a new worktree, FSEvents fires, discover throws once, and the worktree never appears in the sidebar with no trail of why.

**GIT-3.13** When a worktree transitions to the `.stale` state — regardless of which FSEvents channel observed the disappearance (`worktreeMonitorDidDetectDeletion` for the worktree-directory watcher, or the reconcile-driven transitions in `reconcileOnLaunch` / `worktreeMonitorDidDetectChange` when `git worktree list --porcelain` stops listing the entry) — the application shall call `statsStore.clear(worktreePath:)` and `prStatusStore.clear(worktreePath:)` so the cached stats and PR status don't linger on the stale entry. Matches `GIT-4.10`'s rule for the explicit-remove path; the three stale-transition paths must be symmetric, otherwise a worktree made stale by reconcile keeps rendering its old PR badge until a Dismiss or Delete fires.

**GIT-3.14** When `WorktreeMonitor.resolveHeadLogPath` reads a linked worktree's `.git` file and finds a `gitdir: <path>` line, it shall resolve a relative `<path>` against the worktree directory rather than feeding it verbatim to `open(2)`. Git ≥ 2.52 with `worktree.useRelativePaths=true` writes relative gitdir entries like `gitdir: ../.git/worktrees/name`; passing that to `open` resolves it against the process cwd — usually nothing like the worktree dir — so the HEAD-reflog watcher silently targets the wrong path (or fails outright). The absolute-gitdir case (older git and the default config) is unaffected.

**GIT-3.15** When a worktree transitions to the `.stale` state — regardless of which channel observed it (`worktreeMonitorDidDetectDeletion` for the FSEvents path, or `reconcileOnLaunch` / `worktreeMonitorDidDetectChange` when `git worktree list --porcelain` stops listing an entry) — the application shall call `WorktreeMonitor.stopWatchingWorktree(_:)` to drop the path / HEAD-reflog / content watchers for that worktree. Otherwise the watchers stay registered with fds bound to the reaped inode. A subsequent `git worktree add` at the same path (resurrection) would hit the reconciler's "idempotent" re-register (`guard sources[key] == nil else { return }`) and leave the new inode uncovered — the next `rm -rf` would go undetected, and `git commit` would not refresh PR / divergence state until the 30s / 5m polling safety nets catch up. The three stale-transition paths must be symmetric on this, matching `GIT-3.13`'s rule for the stats / PR cache clear.

**GIT-3.16** When a stale worktree is resurrected via user click (`selectWorktree` per `GIT-3.8`) rather than via the reconciler, the application shall re-arm the path / HEAD-reflog watchers for the worktree on the new inode. A user-click resurrection does not fire a `.git/worktrees/` FSEvents tick (no git subprocess ran), so the reconciler's re-register loop in `worktreeMonitorDidDetectChange` never runs — without this, the resurrected worktree has no real-time PR refresh until the polling safety nets catch up or the user triggers a git operation that bumps the `.git/worktrees/` dir.

**GIT-3.17** When a worktree's current branch lacks a local `origin/<branch>` ref, the application shall skip GitHub/GitLab PR/MR host polling for that worktree and shall not mark the worktree as "absent PR" merely because the branch has not been pushed.

**GIT-3.18** When a local `origin/<branch>` ref appears for a non-stale worktree's current branch, the application shall begin PR/MR polling for that worktree on the pushed-branch cadence without requiring the user to select the worktree.

**GIT-3.19** When Git prunes a remote branch, the application shall refresh that repository’s PR/MR status without clearing the worktree’s link or merge notification baseline while the refresh is pending.

**GIT-3.20** If a linked worktree's `.git` entry is not a materialized regular file (an iCloud-evicted `SF_DATALESS` placeholder or a non-regular file type), then `WorktreeMonitor.resolveHeadLogPath` shall skip reading it — deciding via a metadata-only stat, which never triggers materialization — and fall back to the `<repoPath>/.git/worktrees/<basename>` guess, rather than issue a read(2) that blocks the calling thread on network materialization. `startup()` resolves reflog paths on the main thread, so a single iCloud-evicted `.git` file under `~/Documents` froze the whole app at launch (Application Not Responding).

**GIT-3.21** When a Task worktree has remained in the stale state for one hour, the application shall automatically dismiss it using the same teardown as the manual Dismiss action: destroy any retained terminal surfaces, clear per-path PR and divergence caches, clear selection when applicable, and remove the entry. The one-hour grace period shall begin when the stale transition is first observed, persist across app relaunches, and be cancelled if the worktree resurrects before expiry.

**GIT-3.22** If a stale worktree becomes pinned while automatic dismissal discovery is suspended, then the application shall preserve the entry and its surfaces and caches.

**GIT-3.23** When a stale worktree with retained terminal panes is explicitly removed, the application shall release its terminal runtime registrations before removing its model entry, including vanished-directory recovery.

**GIT-3.24** When an FSEvents subscription is cancelled, the application shall keep its callback context alive until the native stream finishes all callbacks and releases the context, and shall release the subscription's stream at most once.

**GIT-3.25** When a user renames a tracked worktree, the application shall persist its display name and resolve it by that name while preserving its Git path, branch, and terminal identity.

### GIT-4.x — Deleting a Worktree

**GIT-4.1** While a worktree entry is not in the stale state and is not the repository's main checkout, the context menu shall include a "Delete Worktree" action.

**GIT-4.2** When the user triggers "Delete Worktree", the application shall display a confirmation dialog that names the worktree, whose informative text explicitly states "This will delete the worktree but not the branch.", whose default button is Cancel, and that warns about processes still running in the worktree and about files ignored by Git, which are deleted without another warning. The dialog shall list the ignored files of a local worktree and shall warn about ignored files in general when it cannot list them.

**GIT-4.3** When the user confirms "Delete Worktree", the application shall run `git worktree remove <path>` in the repository, leaving the worktree's branch ref untouched.

**GIT-4.4** If `git worktree remove` fails (e.g., the worktree contains uncommitted changes), then the application shall present an error alert whose informative text leads with git's stderr and, when non-empty, appends the `git status --short` output below a blank-line separator, and whose buttons are "Cancel" (default) and "Force Delete"; the worktree entry and any running terminal surfaces shall remain intact unless the user confirms Force Delete (GIT-4.12).

**GIT-4.5** When `git worktree remove` succeeds on a worktree in the running state, the application shall tear down all terminal surfaces in the worktree's split tree.

**GIT-4.6** When `git worktree remove` succeeds, the application shall remove the worktree entry from the sidebar, and if that worktree was the selected worktree the application shall clear the selected-worktree state so the terminal content area shows the "no worktree selected" placeholder.

**GIT-4.10** When `git worktree remove` succeeds, the application shall drop the worktree's cached entries from every per-path observable store (PR status, divergence stats) before removing the entry from the model. Matches the contract GIT-3.6's Dismiss path already enforces — without it, orphan cache entries survive indefinitely and bleed into a future same-path re-add on its first reconcile tick.

**GIT-4.11** When `performDeleteWorktree` fails with a non-`gitFailed` error (git binary missing, subprocess launch failure, timeout), the application shall surface the error in an `NSAlert` analogous to `GIT-4.4`, not silently return. Without this, the user clicks Delete Worktree and nothing happens — matches the shape of the cycle 101 `addRepoFromPath` (GIT-1.2) silent-failure fix, on the symmetric delete path.

**GIT-4.12** If the user clicks "Force Delete" on the GIT-4.4 failure alert, the application shall re-run `git worktree remove --force <path>` and, on success, proceed through the same teardown path as GIT-4.5 / GIT-4.6 / GIT-4.10. If the forced remove also fails, the application shall surface git's stderr in a single-button error alert without offering Force Delete a second time, so the user is not trapped in a retry loop.

**GIT-4.13** When the user confirms Delete Worktree on a worktree whose directory no longer exists on disk, the application shall run `git worktree prune --expire=now`, drop the worktree entry from the sidebar without prompting the user with a Force Delete alert, and tear down any running terminal surfaces for the entry.

**GIT-4.15** When `DeleteWorktreeFlow.delete` runs and the early `notFound` / `mainCheckoutRejected` / in-flight / non-git-repo gates pass, the application shall transition the worktree entry to `.deleting` state synchronously before awaiting `git worktree remove`, so the sidebar row renders a spinner while git runs. On flow failure (forceable or final), the application shall restore the entry's prior state before surfacing the error alert; on success the entry is removed entirely. Mirrors `GIT-5.4` on the symmetric delete path so a long-running `git worktree remove` (which can take seconds when the worktree contains many untracked files or holds a slow lock) produces visible feedback rather than a frozen row.

**GIT-4.16** While a worktree entry is in the `.deleting` state, the sidebar row shall render a `ProgressView` in place of its type icon (`house` / `arrow.triangle.branch` / `arrow.triangle.pull`), shall present an empty right-click context menu (Stop, Delete Worktree, Open in Finder would all either error or race the in-flight remove), shall reject same-repo pane drops (the target worktree is about to disappear), and shall ignore selection clicks — the user keeps their previous worktree focused until the entry is removed or restored. Mirrors `GIT-5.5` for the symmetric delete-in-flight indicator.

**GIT-4.17** When persisting `WorktreeEntry` to `state.json`, the application shall encode `.deleting` as `.closed`. The `.deleting` state is in-memory-only; if the app crashes mid-deletion, the next launch's reconciler classifies the entry from `git worktree list --porcelain` rather than restoring a phantom spinner that would never resolve. Mirrors `GIT-5.9` for `.creating`.

**GIT-4.18** While a worktree entry is in the `.deleting` state, the reconciler (`WorktreeReconciler.reconcile`) shall not transition the entry to `.stale` even when the path is absent from `git worktree list --porcelain` output. The placeholder is in flight by definition — `git worktree remove` is mid-call and the admin entry may disappear from porcelain before `DeleteWorktreeFlow` removes the model entry — and only `DeleteWorktreeFlow` is permitted to clear the placeholder (success → remove from model, failure → restore prior state). Mirrors `GIT-5.8` for `.creating`.

**GIT-4.19** When the user invokes a delete-flow confirmation dialog (GIT-4.2 Delete Worktree, GIT-4.4 force-delete recovery, GIT-4.11 final failure, or the GIT-3.6 Remove Repository menu item), the application shall present it as a window-attached sheet via `NSAlert.beginSheetModal(for:)` rather than `NSAlert.runModal()`. Otherwise the nested-event-loop `runModal()` freezes libghostty's PTY callbacks for every embedded terminal pane while the dialog awaits a click.

**GIT-4.20** When Delete Worktree is invoked on an unselected local sidebar worktree, the application shall present confirmation on that row's owning window after menu tracking ends and delete the requested path without changing selection first.

**GIT-4.21** If the user confirms Delete Worktree or Force Delete for a worktree whose creation or removal is already in progress, then the application shall refuse the deletion with a single-button error alert, without running Git or changing the worktree's row.

**GIT-4.22** While a worktree is blocked or archived, the application shall keep it outside the active queue, showing blocked pins only on the pinned shelf, other blocked worktrees in Blocked, and archived worktrees in Archive.

**GIT-4.23** When an agent registers a recurring blocker, the host shall persist its condition and cadence, record verified check times separately from failures and reject stale results after an unblock.

**GIT-4.24** When a linked worktree is removed, the host shall retain its branch in Archive and offer to recreate its checkout while the branch is available.

**GIT-4.25** When the user expands Archive below Blocked, the application shall offer overlapping filters for merged requests, open requests, local edits and deleted worktrees.

**GIT-4.26** When a user marks a linked worktree blocked or unblocked from its context menu, the host shall update the queue and cancel any superseded check.

**GIT-4.27** When a scheduled check falls due, the host shall request verification from the assigned agent without clearing the blocker based on elapsed time.

**GIT-4.28** When Graftty prepares provider plugins, the application shall direct agents to reserve scheduled blocks for external waits and request user actions through Needs you, including when a scheduled check requires intervention.

**GIT-4.29** While a Mac or mobile sidebar shows a blocked worktree row, the application shall align the waiting condition under the title beside the same full-strength artwork slot as Recent.

**GIT-4.30** When a blocker has a check result, the application shall show it only if it adds information to the condition and replace it with any later check failure without changing the verified time.

**GIT-4.31** While Archive shows a deleted worktree, the application shall keep the host and omit the branch from the subtitle only when it matches the name.

**GIT-4.32** When `graftty worktree list` is invoked, the application shall return local and paired remote worktrees with explicit host availability statuses, optional bounded `--git` summaries capped at 200 changed files, and capability gating.

**GIT-4.33** When `graftty worktree remove` is invoked with `--dry-run` or `--if-merged`, the application shall require the `worktree_remove_preflight` capability and dispatch the distinct `remove_worktree_guarded` wire request; evaluate main-checkout, pin, in-flight, dirty-tree (using porcelain status with untracked files enabled), and optional merge guards (cached `PRStatusStore` `.merged` whose `headSHA` matches live `HEAD` or `git merge-base --is-ancestor -- HEAD <qualifiedDefaultRef>`, failing closed otherwise); return a structured `WorktreeRemoveDryRunResult` without waking or deleting on `--dry-run`; and enforce pin and `--if-merged` guards at admission and immediately before Git worktree deletion (including after stopping any dev container).

**GIT-4.34** While a temporary worktree is stale and has no creation diagnostics to show, the application shall list it in Archive under All and Deleted and exclude it from active sidebar sections and counts.

**GIT-4.35** When a worktree is deleted or its stale entry is dismissed, the host shall end every process under its terminals' shells, including those in process groups or sessions of their own, sending SIGKILL to any that outlast SIGTERM.

**GIT-4.36** When a worktree is deleted, the host shall leave running the processes that detached from its terminals, except those the user chose to end, and shall end a chosen process only if it is still a detached process of that worktree.

**GIT-4.37** When the application lists the ignored files that deleting a worktree removes, it shall list each file or folder a tool can't make again, name build output and caches once each on a separate line, and leave out symbolic links and files identical to the main checkout's.

**GIT-4.38** When the user triggers Delete Worktree while detached processes of that worktree are running, the application shall name each one with its listening ports, group those that look alike, and end only those the user chooses. The Mac shall offer a checkbox for each, off at first, and mobile shall offer a second button that ends them all. If the host doesn't report them within two seconds, then the application shall ask without them.

**GIT-4.39** When `graftty worktree remove` leaves detached processes running, the application shall print the PID, name and listening ports of each, and with `--dry-run` it shall print them before removing anything.

### GIT-5.x — Creating a Worktree

**GIT-5.1** When the user types or pastes into the "Worktree name" or "Branch" field of the Add Worktree sheet, the application shall replace any character outside the set `A-Z a-z 0-9 . _ - /` with `-`, and shall collapse any run of consecutive `-` (including dashes the user typed directly) into a single `-`. `/` is permitted so branch names can use the conventional namespace separator (`feature/foo`); the resulting worktree path becomes a nested `.worktrees/<ns>/<leaf>` directory that `git worktree add` creates. Ref-format rules git already enforces (`//`, leading/trailing `/`, components beginning with `.`) are not duplicated here — git reports them at submit time. The replacement shall apply live on every edit so the field shows only sanitized content.

**GIT-5.2** While the branch field is still mirroring the worktree name (i.e. the user has not manually diverged the branch field), the sanitized worktree name shall be propagated into the branch field on each edit so both fields stay in sync.

**GIT-5.3** When the user submits the Add Worktree sheet, the application shall additionally strip leading and trailing `-`, `.`, and whitespace from both values before invoking `git worktree add`. Live editing intentionally preserves those characters (trimming them as-you-type would swallow the separator between words); the final submit trim ensures no request ever asks git to create `-foo` or `foo.` as a branch.

**GIT-5.4** When the user submits the Add Worktree sheet and validation passes (the target repository is still tracked and no entry already exists at `<repoPath>/.worktrees/<name>`), the application shall (a) insert a placeholder `WorktreeEntry` for the target path in the `.creating` state, (b) dismiss the sheet immediately, and (c) run `git worktree add` in a detached `Task` so a slow Git invocation does not hold the sheet open.

**GIT-5.5** While a worktree is creating, the application shall show a working indicator, hide terminal panes and Git statistics, suppress worktree actions, and allow selecting the row to inspect creation in the terminal content area.

**GIT-5.6** When local Add Worktree succeeds, the application shall adopt the resolved branch, start watchers and divergence tracking, start the first pane, mark the worktree running, and select it only if the agent has no initial prompt or the user chose a shell.

**GIT-5.7** When `git worktree add` started by `GIT-5.4` fails, the application shall (a) retain the row with failed creation diagnostics that can be inspected in the sidebar and (b) present an `NSAlert` titled "Could not create worktree" whose informative text shows git's stderr (or "git worktree add failed" when stderr is empty). Inline error display in the sheet is no longer reachable since `GIT-5.4` already dismissed the sheet on submit. Mirrors `GIT-1.2` / `GIT-4.4` / `GIT-4.11`'s alert-not-silent-return policy on the symmetric create path.

**GIT-5.8** While a worktree entry is in the `.creating` state, the reconciler (`WorktreeReconciler.reconcile`) shall not transition the entry to `.stale` even when the path is absent from `git worktree list --porcelain` output. The placeholder is in flight by definition — git hasn't finished writing its admin entry yet — and only `AddWorktreeFlow` is permitted to clear the placeholder (success → `.running`, failure → retained diagnostics). Without this guard, an FSEvents tick on `.git/worktrees/` that fires before git's admin write completes (or one driven by an unrelated change in another worktree) would briefly flash the spinning placeholder to `.stale`.

**GIT-5.9** When persisting `WorktreeEntry` to `state.json`, the application shall encode `.creating` as `.closed`. The `.creating` state is in-memory-only; if the app crashes mid-creation, the next launch's reconciler classifies the entry from `git worktree list --porcelain` rather than restoring a phantom spinner that would never resolve.

**GIT-5.10** When BranchSelection.useExisting is submitted with a local source, the application shall verify that `refs/heads/<name>` exists and invoke `git worktree add -- <path> <name>` (no `-b` flag), so commit-ish values cannot create a detached worktree and option-shaped names cannot alter Git's parsing.

**GIT-5.11** When BranchSelection.useExisting is submitted and the same repo already has the branch mounted in another worktree, the application shall reject the create with branchAlreadyMounted(at:) before invoking git.

**GIT-5.12** When BranchSelection.useExisting is submitted with a remoteOnly source, the application shall invoke `git worktree add --track -b <name> -- <path> origin/<name>` so a local branch is created and checked out and Git treats the path as an operand.

**GIT-5.13** While the user is in existing-branch mode, the application shall display branches sorted by last-commit date descending in an always-visible list, with branches mounted in another worktree dimmed and unselectable.

**GIT-5.14** When a branch row in the existing-branch picker has an associated open PR/MR, the application shall surface the PR number and title alongside the branch name.

**GIT-5.15** When the user selects a branch from the existing-branch picker, the application shall auto-fill the worktree name with the branch name unless the user has already edited the field.

**GIT-5.16** While the user is in existing-branch mode, the application shall render a filter `TextField` above the branch list whose contents narrow the list to branches whose name contains the typed substring (case-insensitive).

**GIT-5.17** When the filter text changes and the currently selected branch no longer matches the filter (or no branch is selected), the application shall auto-select the first non-mounted branch in the filtered list. When the filter is cleared, the prior selection shall be preserved if it still exists.

**GIT-5.18** While the user is in existing-branch mode, the Create button shall remain disabled until a branch row is selected; the filter `TextField`'s contents shall not be treated as a freeform branch name.

**GIT-5.19** When the user toggles the branch-mode picker between "New branch" and "Existing branch", the application shall preserve each mode's prior input independently — the new-branch name shall not be clobbered by an existing-branch selection, and an existing-branch selection shall not be cleared by a temporary switch to new-branch mode.

**GIT-5.20** While the user is in existing-branch mode, the BranchPicker's branch list shall reserve a fixed vertical height regardless of the parent view's proposed height, so the list never collapses to zero when nested inside a `Grid` cell whose row height is driven by sibling cells' intrinsic content.

**GIT-5.21** When worktree creation launches an agent or originates from the CLI, the application shall start the first terminal backend before reporting success. When native sidebar or web creation explicitly requests only a shell, the application shall defer the first Mac attach until the terminal view has a nonzero layout or the web client attaches.

**GIT-5.22** When Graftty creates a worktree, the application shall disable Git hooks, including post-checkout hooks in the shared Git directory.

**GIT-5.23** When a paired client creates a worktree, the application shall register its first pane for terminal attachment and listening-port discovery without requiring a Mac terminal renderer or changing the Mac's selected worktree.

**GIT-5.24** When a local or paired client opens an ordinary terminal, the application shall start a shell without executing a legacy default command or launching the default agent.

**GIT-5.25** While Git is creating a worktree, the application shall publish bounded stdout and stderr before Git exits, without waiting for a CLI connection.

**GIT-5.26** While creation is pending, discovery shall preserve the creating row and its progress whether Git has registered the worktree yet or not.

**GIT-5.27** When creation moves from Git to pane startup and then finishes or fails, the application shall retain the bounded output with a fixed completion time and the terminal outcome.

**GIT-5.28** When saved creation progress was pending at host shutdown, the application shall restore it as interrupted, retain its output, and state that Git may still run without automatic pane launch.

**GIT-5.29** When a creation operation is inspected, the application shall expose only that operation's output, including for paired callers and after a host restart.

**GIT-5.30** When a creating worktree is selected, the application shall display its progress and output in the terminal content area, switch to the terminal on success, and retain failed or interrupted diagnostics until a terminal is explicitly opened.

**GIT-5.31** When worktree creation succeeds on Mac or mobile, the application shall hide the sidebar's Creation complete status no later than one minute after completion. While a worktree is running, the application shall hide prior failed or interrupted creation statuses in the sidebar and retain their diagnostics.

**GIT-5.32** When pulling the default checkout before worktree creation, the application shall bound branch validation to five seconds and retain the fast-forward pull's twenty-second timeout.

**GIT-5.33** If default-checkout branch validation times out, then the application shall report the failed lookup with exit code 124 and shall not run a pull.

**GIT-5.34** When a worktree is created without an explicit shell command, the application shall launch exactly one primary agent using the selected provider or the owning host's default, with the optional description as its initial message.

**GIT-5.35** When a client creates a worktree with an agent choice and optional task description, the application shall preserve the provider and exact multiline description across transport and use the destination's default agent when the provider is omitted.

**GIT-5.36** When a user creates a worktree with an agent from the Add worktree form, the application shall retain user-origin creation history rather than recording the repository as its creating agent.

**GIT-5.37** When a worktree creation request specifies an agent or task, the application shall use a distinct request type so older hosts reject the request rather than silently discard its configuration.

**GIT-5.38** When Git worktree creation fails after leaving its directory on disk, the application shall preserve the Git failure for native alerts and web responses.

**GIT-5.39** When a remote CLI requests worktree creation with the destination's default agent, the application shall use a distinct request type so older hosts reject the request rather than create a shell-only worktree.

**GIT-5.40** When the user submits Add Worktree on Mac or mobile with a blank worktree name and a task description, the application shall request a task-specific on-device Apple Intelligence name without supplying the repository name, normalize it to lowercase kebab-case of at most four words and 40 characters, and use it for an unnamed new branch while preserving explicit worktree and branch names.

**GIT-5.41** If Apple Intelligence is unavailable, fails, exceeds an eight-second generation budget, or returns no usable name, then the application shall use a brief unique kebab-case fallback; if name generation is cancelled, then the application shall stop submission.

**GIT-5.42** When creation fails with an error that its captured output already contains, the application shall record a short failure summary instead of repeating that output.

**GIT-5.43** When creation diagnostics contain carriage-return progress updates, the application shall place each update on its own line.

**GIT-5.44** When the user opens a terminal from a failed creation whose worktree exists, the application shall start a shell there even when a failed agent launch is recorded.

**GIT-5.45** When a retried agent launch starts in a worktree whose creation failed, the application shall mark that creation complete so the failure no longer replaces the worktree's content.

**GIT-5.46** When the user pastes images into the initial worktree prompt on Mac or mobile, the application shall preserve the images in order with the optional text and send them to the owning host for the first agent turn.

**GIT-5.47** When the user removes an image attached to the initial worktree prompt, the application shall show each remaining image's own preview, including on the render that follows the removal.

**GIT-5.48** When first-time host setup finishes, Add Worktree shall keep an explicit launch choice or select an installed agent, opening a shell when none was selected.

**GIT-5.49** When a mobile worktree prompt includes files, the application shall send their names and bytes with the draft, require a host that supports files, and give the first agent turn private host paths for those files.

**GIT-5.50** When a generated worktree name repeats the repository name alongside at least two task words, the application shall omit the repository name before applying the length limits and use a numbered suffix for collisions.

**GIT-5.51** When both worktree name and task description are blank, the application shall choose a short two-word local name without waiting for Apple Intelligence and avoid known collisions.

**GIT-5.52** When the user opens Add Worktree on Mac or mobile, the application shall place the Agent prompt composer above a collapsed Worktree options row summarizing the host, worktree name, and branch, auto-focus the prompt when launching an agent, and auto-expand the options row whenever Shell only is selected, a host or project needs attention, a repository load fails, or the default branch is behind.

**GIT-5.53** When the user presses Command-V in the Add Worktree prompt on Mac or iPad, the application shall insert clipboard text at the selection and attach copied images and files for the first agent turn.

**GIT-5.54** When the user drags images or files into the Add Worktree prompt on Mac or iPad, the application shall attach their contents to the draft without replacing the prompt text.

**GIT-5.55** When the user expands Worktree options on Mac, the Add Worktree sheet shall grow to keep the prompt and creation controls visible, including when an image is attached.

**GIT-5.56** When the application creates a worktree under `<repoPath>/.worktrees/` and Git does not already ignore that directory, the application shall append `.worktrees/` to `info/exclude` in the repository's common Git directory without repeating an existing entry or changing a tracked file, and shall continue creation if the file cannot be updated.

**GIT-5.57** If a new worktree's agent could not start, then the application shall not show Creation complete on that worktree's row on Mac, a paired Mac or mobile, and shall not show a creation failure beside the notice that the agent could not start.

**GIT-5.65** While Add Worktree on Mac or mobile is set to launch an agent, the application shall say that it names the worktree from the task and that a name can be entered under Worktree options.

**GIT-5.70** When Add Worktree opens for a host that has no default agent to offer, the application shall preselect an installed agent, or Shell only if the host has none, and shall keep any choice the user makes.

**GIT-5.75** If a generated worktree name only repeats an example from the naming prompt that the task does not mention, then the application shall reject it and build the name from the task's own words; if the task is about that example's subject, then the application shall keep the name.

### GIT-6.x — Auto-tracking Pinned Agents

**GIT-6.1** When the user enables auto-tracking on a pinned agent or main checkout, the application shall persist the opt-in across relaunches and default older worktrees to disabled.

**GIT-6.2** When the origin default branch changes and the main checkout has auto-tracking enabled, the application shall attempt a git pull in that checkout before merging the resulting local default branch into opted-in pinned agents.

**GIT-6.3** When the local default branch changes, the application shall attempt git merge in every opted-in pinned agent, including closed worktrees, without requiring main-checkout tracking or a remote change.

**GIT-6.4** If an automatic pull or merge fails, then the application shall leave Git's resulting state for the user, refresh divergence stats, and retry only when its upstream commit changes or tracking is re-enabled.

**GIT-6.5** While an automatic tracking operation is in flight, the application shall serialize tracking within that repository, coalesce new signals, and recheck current opt-in and worktree eligibility before subsequent operations.

**GIT-6.6** While an on-disk Git worktree is the main checkout or an explicitly pinned agent, the application shall offer an auto-tracking context-menu toggle that is checked when enabled and labeled Auto-Track Remote for the main checkout or Auto-Track Default Branch for linked agents.

**GIT-6.7** While a pinned agent has auto-tracking enabled, the application shall measure its divergence against the local default branch plus its own remote branch when present, so failed merges remain visible before local default commits are pushed.

**GIT-6.8** When auto-tracking resolves an existing local default branch and its origin tracking ref, the application shall read both commit IDs with one Git command.

**GIT-6.9** When Auto-Track Remote pulls a main checkout that has uncommitted or untracked changes, the application shall stash them under a unique message, pull with merge reconciliation, reapply that stash by commit ID, and drop it once it reapplies cleanly, leaving nested linked worktrees untouched.

**GIT-6.10** If an automatic main-checkout pull fails or its stash does not reapply cleanly, then the application shall keep any unapplied stash, restore the changes itself under a fresh time budget when no merge is in progress, and hand off the stash commit ID and everything Git printed about the failure for the main checkout's agent and the user to resolve.

**GIT-6.11** When an automatic main-checkout pull hands off unfinished work, the application shall append one auto_track_handoff inbox row to the main worktree naming the stash commit, the apply and drop-by-index commands for that commit, and Git's error, without suggesting git stash pop, and shall raise a sidebar notice on the main worktree.

**GIT-6.12** When Auto-Track Remote reapplies stashed main-checkout changes whose staged part still applies to the pulled commit, the application shall restore those changes as staged.

**GIT-6.13** While the main checkout has a merge, cherry-pick, or revert waiting to be committed, Auto-Track Remote shall neither stash nor pull it.

**GIT-6.14** While auto-tracking is enabled, recurring polling ticks shall check each repository on a 30-second fallback cadence using the cached origin default branch while event-driven ref changes and fetches continue triggering immediate checks.

**GIT-6.15** If Auto-Track Default Branch fails to merge into a linked worktree, then the application shall leave Git’s resulting state intact, send one auto_track_handoff inbox message with the default branch and Git’s output to that worktree’s agent, and raise a sidebar notice on that worktree unless it would replace an unanswered agent prompt.

**GIT-6.16** When a Git step fails during Auto-Track Remote, the application shall identify the step in the handoff and include its exit status and both output streams when available, without echoing the argument list.

**GIT-6.17** If the checkout index is locked before an Auto-Track Remote mutation, then the application shall wait briefly within the command deadline and leave a persistent lock untouched without replaying the mutation.

**GIT-6.18** If the checkout changes branch or starts a pending Git operation during an index lock wait before a pull and no changes were stashed, then Auto-Track Remote shall skip the checkout without a handoff, notice or recorded attempt and retry the same target when eligible.

**GIT-6.19** If an index lock prevents stash restoration from starting, then Auto-Track Remote shall report the stash as unapplied and include the lock diagnostic and the command to apply that commit.

**GIT-6.20** If a linked worktree’s index is locked before an Auto-Track Default Branch merge, then the application shall wait briefly within the command deadline, report a persistent lock without removing it or starting a merge, skip the attempt if the branch changed during the wait, and defer merging while a merge, cherry-pick, or revert remains pending.

## ATTN — Attention Notification System

### ATTN-1.x — CLI Tool

**ATTN-1.1** The application shall include a CLI binary (`graftty`) in the app bundle at `Graftty.app/Contents/Helpers/graftty`. The CLI is placed in `Contents/Helpers/` (not `Contents/MacOS/`) because on macOS's default case-insensitive APFS, the binary name `graftty` collides with the app's main executable `Graftty` if both are in the same directory. The Swift Package Manager product that builds this binary is named `graftty-cli` for the same reason; it is renamed to `graftty` when installed into the app bundle. When the user invokes "Install CLI Tool…" and the bundled CLI is missing at this path (typical for a raw `swift run`-built Graftty that hasn't been put through `scripts/bundle.sh`), the application shall surface an actionable "CLI Binary Not Found" alert rather than create a dangling symlink at `/usr/local/bin/graftty`. `CLIInstaller.plan` returns `.sourceMissing(source:)` in this case.

**ATTN-1.2** The CLI shall support the command `graftty notify "<text>"` to set attention on the worktree containing the current working directory.

**ATTN-1.3** The CLI shall support the flag `--clear-after <seconds>` to auto-clear the attention after a specified duration.

**ATTN-1.4** The CLI shall support the command `graftty notify --clear` to clear attention on the current worktree.

**ATTN-1.5** The CLI shall resolve the current worktree by walking up from `$PWD` looking for a `.git` file (linked worktree) or `.git` directory (main working tree). When normalizing `$PWD` before the walk, the CLI shall use POSIX `realpath(3)` semantics (physical path, `/tmp` → `/private/tmp`) rather than Foundation's `URL.resolvingSymlinksInPath` (logical path, which collapses the other direction). This must match the path form that `git worktree list --porcelain` emits — the same form the app's `state.json` stores — so the tracked-worktree lookup matches when the user's `$PWD` traverses a private-root symlink. Without this, `graftty notify` fails `"Not inside a tracked worktree"` from any `/tmp/*` or `/var/*` worktree even when the worktree is tracked.

**ATTN-1.6** If `graftty notify` is invoked with both a `<text>` argument and the `--clear` flag, then the CLI shall exit non-zero with a usage error rather than silently dropping the text and performing a clear.

**ATTN-1.7** If `graftty notify` is invoked with text that is empty or contains only whitespace characters (including tabs and newlines), then the CLI shall exit non-zero with a usage error rather than sending a visually-empty attention badge.

**ATTN-1.8** If `graftty notify` is invoked with `--clear-after` greater than 86400 seconds (24 hours), then the CLI shall exit non-zero with a usage error. Values at or below 86400 are accepted; values at or below zero are handled server-side per `STATE-2.8`.

**ATTN-1.9** If `graftty notify` is invoked with both `--clear` and `--clear-after`, then the CLI shall exit non-zero with a usage error. `--clear-after` applies only to notify messages; combining it with `--clear` is ambiguous and previously resulted in the `--clear-after` value being silently dropped.

**ATTN-1.10** If `graftty notify` is invoked with text longer than 200 Character (grapheme cluster) units, then the CLI shall exit non-zero with a usage error. Attention overlays are designed for short status pings rendered in a narrow sidebar capsule; large inputs (e.g. a piped `git log` or `ls -la`) blow up layout and drown the intended signal.

**ATTN-1.11** Each row of `graftty pane list` output shall be formatted as `<marker> <id><padding> <title?>` where `marker` is `*` for the focused pane or a space otherwise, `id` is right-padded to at least width 3 for typical layouts (so ids 1–99 align their titles at the same column), and exactly one space separates the id from the title regardless of id width — so ids ≥ 100 don't collide visually with their title. Panes with no title render without trailing whitespace. A whitespace-only title is treated the same as nil / empty (same blank-vs-content rule as `LAYOUT-2.14`) so the row clips cleanly rather than rendering `*  3      ` with trailing spaces where a label should be.

**ATTN-1.12** If `graftty notify` is invoked with text containing any Unicode Cc (control) scalar — line feed, carriage return, tab, bell, ANSI escape, DEL, null byte, or any other C0/C1 control — then the CLI shall exit non-zero with a usage error reading "Notification text cannot contain control characters (newlines, tabs, ANSI escapes, or other non-printable characters)". The sidebar capsule renders `Text(attentionText)` with `.lineLimit(1)` + `.truncationMode(.tail)`; newlines clip to the first line, tabs render at implementation-defined width, and ANSI escape sequences like `\e[31m` show up as literal glyphs (the ESC byte is invisible in SwiftUI Text, producing strings like `[31mred[0m`). All of those are data loss or visual garbage from the user's perspective. The server-side `Attention.isValidText` applies the same rejection (silently drops) as a backstop for raw socket clients (`nc -U`, web surface, custom scripts) bypassing the CLI.

**ATTN-1.13** If `graftty notify` is invoked with text whose scalars are entirely Unicode Format-category (Cf) and/or whitespace — e.g., `"\u{FEFF}"` (BOM), `"\u{200B}\u{200C}\u{FEFF}"` (mixed zero-width scalars) — then the CLI shall reject the message as `emptyText`. Swift's `whitespacesAndNewlines` trim strips some Cf scalars (ZWSP U+200B) but not others (BOM U+FEFF), producing a would-be zero-width badge; the extra allSatisfy check closes the gap. Mixed content that still carries at least one visible scalar (including ZWJ-joined emoji sequences like `👨‍👩‍👧`) remains valid. `Attention.isValidText` applies the same rejection server-side.

**ATTN-1.14** If `graftty notify` is invoked with text containing any Unicode bidirectional-override scalar — the embedding family (`U+202A`–`U+202C`), the override family (`U+202D`–`U+202E`), or the isolate family (`U+2066`–`U+2069`) — then the CLI shall reject the message as `bidiControlInText` with the user-visible error "Notification text cannot contain bidirectional-override characters (U+202A-U+202E, U+2066-U+2069) — they visually reverse the text in the sidebar". These scalars are Unicode Format (Cf) so they slip past both `ATTN-1.12`'s Cc-control check and `ATTN-1.13`'s all-Cf-invisible check when mixed with visible content; a notify like `"\u{202E}evil"` renders RTL-reversed in the sidebar capsule (the "Trojan Source" class of visual deception, CVE-2021-42574). RTL-natural text (Arabic, Hebrew) uses character-intrinsic directionality and does not use these override scalars, so it still validates cleanly. `Attention.isValidText` applies the same rejection server-side for raw socket clients that bypass the CLI.

**ATTN-1.15** When `pane show <addr>` is invoked against a running pane, the application shall return the last `--lines` lines (default 100) of that pane's `zmx` scrollback as plain text on the CLI's stdout.

**ATTN-1.16** When `pane send <addr> <text>` is invoked, the application shall inject `text` into the addressed pane's PTY and, unless `--no-enter` is set, additionally send Return so TUI consumers in raw mode (Codex, Claude) treat the input as committed. When Graftty's in-memory surface is absent but the pane still has a zmx session, it shall send the same bytes through `zmx send` instead of reporting `pane has no surface`.

**ATTN-1.17** When any `pane` subcommand (`list`/`add`/`close`/`show`/`send`) is invoked with a `<wt>` or `<wt>:<id>` address, the application shall resolve the worktree by its branch/member name, its creation-time directory name, or its canonical absolute path and operate on that worktree regardless of the caller's current working directory; an unknown address shall produce a stderr error and a non-zero exit.

**ATTN-1.18** When `pane show` or `pane send` is invoked against a worktree that is not in the `running` state, the application shall fail with a `worktree not running` error rather than auto-launch the worktree's panes.

**ATTN-1.19** When `pane show` or `pane send` is invoked against a worktree that has more than one pane and the address omits the `<id>` part, the application shall print the equivalent of `pane list <wt>` to stderr, append a 'specify a pane' hint, and exit non-zero. With exactly one pane, the bare-worktree form shall target that pane.

**ATTN-1.20** When `pane show` is invoked against a pane whose `--lines` argument is non-positive or exceeds the pane's available scrollback, the application shall clamp non-positive values to the pane's full scrollback and clamp excessive values to the available scrollback length.

**ATTN-1.21** When the CLI is invoked with an unknown subcommand at any level, the application shall append a `Did you mean '<closest>'?` suggestion to the error message whenever a registered subcommand name is within Levenshtein distance 2 of the input.

**ATTN-1.22** When `pane show` or `pane send` errors out due to ambiguity, unknown worktree, or missing-current-worktree, the error text shall include the literal next-step invocation the caller should run.

**ATTN-1.23** The Graftty Team provider skill shall name the `pane list` / `pane show` / `pane send` commands, warn that `pane send` writes directly to the PTY without an inbox or consent layer, and point to `graftty pane send --help` for details.

**ATTN-1.24** When `graftty pane add` is invoked with `--agent <codex|claude|antigravity>`, the CLI shall request an agent launch in the new pane with the initial task from `--prompt` or `--prompt-stdin`, and shall reject a prompt flag without `--agent`, both prompt flags together, `--agent` with `--command`, and an unknown runtime.

**ATTN-1.25** When `graftty pane add` runs a command or agent, the application shall hand it to the new pane as initial shell input that runs once the shell is ready, rather than typing it into the PTY after the split, and shall run nothing for an empty or whitespace-only command.

**ATTN-1.26** When `graftty pane add --agent` is used, the CLI shall first verify that the running app advertises pane agent launch, and the add-pane request shall carry the agent runtime and initial task so an older app cannot silently treat it as a plain split.

**ATTN-1.27** If an add-pane request carries an agent prompt without an agent runtime, or an agent runtime together with a command, then the application shall reject it before splitting a pane.

**ATTN-1.28** When a pane added with `graftty pane add --agent` is destroyed, the application shall delete that pane's staged agent prompt file and withdraw its pending durable initial task, so a pane closed before its agent starts leaves no task behind for the next agent of that runtime.

**ATTN-1.29** If the application answers a CLI request that expects a response with a response of a different type, then the CLI shall print `Unexpected <type> response for <command>` naming the wire type it received, and exit with code 1. `team hook` keeps its unrendered-output fallback, and `remote setup-linux` keeps its update-the-app error.

**ATTN-1.30** When a CLI command needs app capabilities, the CLI shall check all of them with one `capabilities` request, and if the running app closes that request without a response or answers it with anything other than a capability list, then the CLI shall fall back to the single-capability probes that older apps answer.

**ATTN-1.31** When a managed agent launch into an existing worktree is retried after a lost reply, the CLI shall reuse the operation ID during transport retries and accept the same ID on a later invocation.

**ATTN-1.32** When `graftty attention list`, `answer`, or `dismiss` is invoked, the application shall require capability support, validate exact occurrence IDs and live options, authorize answers semantically without double-prompting `sendPane`, dismiss without changing worktree selection, and route local and paired remote targets cleanly.

**ATTN-1.33** If a worktree name given to the CLI matches no path, custom name, branch name, or `.worktrees` directory name, then the application shall resolve it as the name the sidebar shows for a linked worktree, and shall reject the name when more than one worktree shows it.

**ATTN-1.34** When `graftty worktree list` or `graftty team list` prints a worktree whose sidebar name differs from its CLI name, the application shall print both names and shall keep the CLI name in the existing name field.

### ATTN-2.x — Communication Protocol

**ATTN-2.1** The application shall listen on a Unix domain socket at `~/Library/Application Support/Graftty/graftty.sock`.

**ATTN-2.2** The CLI shall communicate with the application by sending JSON messages over the Unix domain socket.

**ATTN-2.4** The application shall set the environment variable `GRAFTTY_SOCK` in each terminal surface's environment, pointing to the socket path.

**ATTN-2.5** The CLI shall read the `GRAFTTY_SOCK` environment variable to locate the socket. If the variable is unset or set to an empty string, the CLI shall fall back to the default path `<Application Support>/Graftty/graftty.sock`. Treating empty as unset prevents a blank `GRAFTTY_SOCK=` line (e.g. from a sourced `.env` file) from redirecting the CLI to a nonexistent socket at the empty path.

**ATTN-2.6** When the application receives a `notify` message over the socket whose text is empty or contains only whitespace characters, the application shall silently drop the message rather than render an invisible attention overlay. This backs up the CLI's ATTN-1.7 validation for non-CLI socket clients.

**ATTN-2.7** When `SocketServer.start()` fails during application startup, the application shall (a) log the error via `NSLog` (surfacing it in Console.app), (b) retain the error in `SocketServer.lastStartError` for in-process introspection, and (c) present a one-time `NotifySocketBanner` alert describing what broke and suggesting recovery steps (quit+relaunch, clear `GRAFTTY_SOCK`). The banner mirrors the `ZmxFallbackBanner` pattern from `ZMX-5.2`. The app shell historically wrapped `start()` in `try?`, producing a running Graftty with a dead control socket and no diagnostic trail — ATTN-3.4 recovers this case at the CLI side, ATTN-2.7 surfaces the root cause at the app side upfront rather than waiting for the user to trip over the CLI.

**ATTN-2.8** The application's Unix-domain socket server shall call `listen(2)` with a backlog of 64, not the historical default of 5. A user scripting parallel `graftty notify` invocations (e.g. from a hook that fans out across a monorepo) can easily exceed 5 pending connections, and the extra backlog entries cost negligible kernel resources while preventing spurious `ECONNREFUSED` for the later clients.

**ATTN-2.9** When the application accepts a client connection, it shall set `SO_RCVTIMEO` to 2 seconds before reading so a silent peer releases its connection worker and fd within a bounded interval. The deadline shall remain per-client so one silent peer does not delay independent connections.

**ATTN-2.10** When a socket handler exceeds its deadline, the application shall close the connection and discard late responses and remaining request lines, allowing five seconds for ordinary requests, 35 seconds for file transfer data and completion, and 75 seconds for requests that may require Mac host confirmation.

**ATTN-2.11** Each accepted client connection's read loop shall cap total accumulated bytes at `SocketServer.maxPerClientBytes` (1 MB in production) before giving up and closing the fd. Without this, a local writer that keeps the pipe continuously full (`cat /dev/urandom | nc -U graftty.sock`) never trips `SO_RCVTIMEO` (which fires only when data STOPS flowing) — the historical unbounded read loop would grow the per-connection buffer until process memory was exhausted. 1 MB is 1000× the ≤~1 KB typical JSON notify/pane message size, so well-behaved clients never hit it. Tests can shrink the cap to bound per-test runtime.

**ATTN-2.12** While one control-socket client request handler is suspended, the application shall accept and handle independent client connections concurrently so a fast request is not delayed behind the slow request.

**ATTN-2.13** When one client connection sends multiple request lines, the application shall write their responses in request order even when an earlier handler suspends.

**ATTN-2.14** When the control-socket server stops, the application shall stop accepting connections, interrupt every active client's socket I/O and request wait, and release its connection workers without waiting for handler timeouts.

**ATTN-2.15** While 64 control-socket clients are active, the application shall reject additional request clients promptly with a structured busy response rather than misreport the immediate close as a receive timeout, and it shall admit new clients again after capacity is released.

**ATTN-2.16** When a stopped control-socket server is stopped or deinitialized again after a successor has bound the same path, the application shall preserve the successor's live socket path.

**ATTN-2.17** When a stopped control-socket server restarts, the application shall keep every prior-generation connection cancelled so its buffered messages and late handler results cannot enter the new server generation.

**ATTN-2.18** When control-socket shutdown begins during a message callback, the application shall return from `stop()` without waiting for arbitrary callback code and shall suppress request handlers still queued for the stopped generation.

**ATTN-2.19** When a control-socket request requires team inbox file I/O, the application shall execute that work off the main thread so the main actor stays free to serve concurrent control-socket requests and UI events.

**ATTN-2.20** When the application receives a one-way `notify` or `clear` socket message, it shall dispatch the notification without registering or waiting on a response handler, so notification bursts cannot consume request-client capacity.

**ATTN-2.21** When the application accepts a control-socket client, it shall bound both receive and send I/O so a silent or non-reading peer cannot retain client capacity indefinitely.

**ATTN-2.22** When the application starts the control-socket listener, it shall install its notification and request handlers before accepting connections so a startup request cannot close without a response.

**ATTN-2.23** When a timed-out control-socket request's descriptor number is reused by a new client, the application shall reject the stale handler task unless its unique client lease still owns that descriptor.

**ATTN-2.24** While admitted control-socket request handlers are suspended, the application shall start each additional admitted client's receive and handler deadline independently of those blocked workers so a fast request cannot expire while waiting to begin processing.

**ATTN-2.25** When control-socket peers run different releases, the protocol shall preserve every request and response type tag and field key, decode omitted optional fields with historical defaults, and treat unknown team-hook attention and sleep-activity strings as absent.

**ATTN-2.26** When the application receives a legacy `team_message` request, it shall handle it as a normal-priority `team_send` with no caller agent ID.

**ATTN-2.27** When the CLI sends `capabilities`, the application shall answer with the name of every control capability its dispatcher supports, and shall answer each older single-capability probe from that same set: `ok` when supported, an error otherwise.

**ATTN-2.28** When a control-socket request lists team members or teams, the application shall read and decode presence files off the main thread while preserving member responses and request errors.

**ATTN-2.29** When the control socket starts, the application shall require a private user-owned parent directory, publish the socket with mode 0600, and accept only peers with its effective user ID.

**ATTN-2.30** While no matching remembered approval is active, when a local socket client changes a host MCP connection, opens a remote file for copying, enrolls a runner, creates a remote worktree, or requests a launch or pane input outside its verified local scope, the Mac shall require host-user confirmation before dispatch.

**ATTN-2.31** While a remembered file approval is active, the Mac shall reuse it across paths and both transfer directions only for the same verified source worktree and paired host identity.

**ATTN-2.32** When a verified worktree repeats an approved remote launch during the session, the Mac shall require fresh approval if the connection, project selector or Git origin, launch mode, command, requested runtime or prompt changes.

**ATTN-2.33** When a user declines a remote request, forgets approvals, turns off remembering by default or quits the Mac app, the application shall require fresh approval for the affected operation.

**ATTN-2.34** When a verified remote request needs approval and a window can present the sheet, the Mac shall offer to remember that operation until quit and honor the authenticated choice independently of the default setting.

**ATTN-2.35** While a remembered launch approval is active, the Mac shall let the same verified source worktree launch agents in the same local project with any prompt, and shall still require confirmation for other projects, shell commands and pane input.

**ATTN-2.36** While the user has not chosen whether to remember approvals by default, the Mac shall preselect remembering until quit, and it shall keep an explicit choice across restarts.

**ATTN-2.40** When a control-socket request starts waiting for host-user confirmation, the application shall send a blank line ahead of the response, which every CLI release skips when it decodes the response.

**ATTN-2.41** When the application signals that a request waits for approval on the Mac, the CLI shall say so on standard error at once, before the response arrives, and shall print nothing extra for a request that needs no approval.

**ATTN-2.42** When a request that needs host-user confirmation is refused, the response shall say to run the command again and approve the prompt on this Mac, and shall say that a command run in a Graftty pane needs no approval for that pane's own worktree only when the refused command would have been exempt there.

**ATTN-2.43** If macOS does not wake the application when a control-socket client finishes sending, then the application shall notice on its next check, within 50 milliseconds, rather than wait out the two-second read timeout.

### ATTN-3.x — Error Handling

**ATTN-3.1** If the application is not running, then the CLI shall print "Graftty is not running" and exit with code 1.

**ATTN-3.2** If the current working directory is not inside a tracked worktree, then the CLI shall print "Not inside a tracked worktree" and exit with code 1.

**ATTN-3.3** If the host does not respond before the request deadline plus one second, then the CLI shall report the receive timeout duration and exit with code 1.

**ATTN-3.4** If the control socket file exists on disk but `connect()` fails with `ECONNREFUSED`, then the CLI shall print "Graftty is running but not listening on `<path>`. Quit and relaunch Graftty to reset the control socket." and exit with code 1, rather than conflating this stale-listener case with `ATTN-3.1`'s "not running" message. The conditions differ: `ENOENT` (file missing) means the app never created the socket, whereas `ECONNREFUSED` on an existing file means a prior Graftty instance crashed without unlinking, or its `SocketServer.start()` failed after the file was created but before listening began.

**ATTN-3.5** When a `pane list`, `pane add`, or `pane close` request targets a tracked worktree that is not in the `.running` state (i.e., no terminals currently alive in it), the server shall respond with `.error("worktree not running")`. `list` in particular shall NOT return an empty `.paneList` — that reads as a silent success to callers scripting `pane list | wc -l` or similar, when in fact the worktree needs to be clicked to start its terminals.

**ATTN-3.6** The CLI's response-read path shall cap total accumulated bytes at 16 MiB and report when the peer sent more than that limit, so an oversized response is not misreported as malformed JSON. This response cap is independent of the server's incoming-request cap; normal bulk commands shall paginate below it.

**ATTN-3.7** When the application rejects a control-socket request with its structured busy response before dispatching the request, the CLI shall retry the request with bounded backoff before reporting the saturation error.

**ATTN-3.8** When the application closes a control-socket request without a response before the receive deadline, the CLI shall report the premature close rather than claim that the full receive deadline elapsed, and shall say that the request may still finish.

**ATTN-3.9** When a control-socket connect attempt is rejected before dispatch with a transient capacity error, the CLI shall apply the same bounded busy retry used for a structured server rejection, and it shall preserve unexpected connect errno values instead of reporting a receive timeout that did not occur.

**ATTN-3.10** If a control-socket connection fails with EPERM or EACCES, then the CLI shall preserve the denied path and errno, explain that sandbox policy or filesystem permissions may deny access, and avoid retrying or recommending a socket reset.

### ATTN-4.x — CLI Distribution

**ATTN-4.1** The application shall provide a menu item (Graftty -> Install CLI Tool...) to create or update a symlink at `/usr/local/bin/graftty` pointing to the CLI binary in the app bundle. CLI installation is opt-in via this menu item; the application shall not auto-prompt for installation on launch.

**ATTN-4.2** When the application creates a terminal pane surface, the application shall override the spawned shell's `PATH` to a sanitized form that removes any entry equal to the bundle's `Contents/MacOS` directory and prepends the bundle's `Contents/Helpers` directory. Without this, the embedded libghostty's bundle-self-locating logic puts `Graftty.app/Contents/MacOS` on PATH, and on macOS's case-insensitive APFS volume `which graftty` resolves the lowercase lookup to the GUI binary `Graftty` (which silently exits `0` on unknown args, so `graftty --help` prints nothing). The override is exact-path equality — unrelated `Contents/MacOS` directories from other apps in the user's PATH are left alone.

## PERSIST — Persistence

### PERSIST-1.x — Storage

**PERSIST-1.1** The application shall store all persistent state in `~/Library/Application Support/Graftty/`.

**PERSIST-1.2** The application shall persist state to a `state.json` file containing: the ordered list of repositories and their worktrees, per-worktree split tree topology and `state` enum (`.closed`, `.running`, `.stale`), selected worktree, window frame, and sidebar width.

**PERSIST-1.3** When saving state that contains inline worktree history, the application shall move the history out of state.json, preserve it across relaunch and paired snapshots, and reuse it on unrelated saves.

### PERSIST-2.x — Save Triggers

**PERSIST-2.1** The application shall save state when any of the following occur: split tree changes, worktree state changes, repository added or removed, selection changes, window resize or move (debounced), app moving to background, or app quit.

**PERSIST-2.2** When a state save fails (full disk, read-only `$HOME`, permissions clash, or any other `FileManager` / `Data.write` throw), the application shall log the error via `NSLog` so it surfaces in Console.app, rather than silently discarding every subsequent persisted mutation. Analogue of `ATTN-2.7` for the `AppState.save(to:)` path. `AppState.save(to:)` shall continue to throw so the caller can surface or recover; the spec pins only that the app-level caller stops using `try?` to mask it.

**PERSIST-2.3** When `AppState` changes, the application shall coalesce the changes into one `state.json` write that runs off the main thread no later than the save delay after the first unsaved change.

**PERSIST-2.4** The application shall write `state.json` snapshots in the order they were taken, so a write already in flight can never land after a newer snapshot.

**PERSIST-2.5** When a request launches an agent whose CLI hooks read `state.json`, the application shall write every marked state change to disk before replying.

**PERSIST-2.6** When the application terminates, it shall synchronously write the newest state after any in-flight write completes, so quitting never loses the last change.

**PERSIST-2.7** While no window is open, when a control-socket request changes `AppState`, the application shall still save the change within the save delay.

**PERSIST-2.8** When `AppState` is marked for saving, the application shall notify the registered change observer on every mark, whether or not a window is open.

**PERSIST-2.9** When a pane command changes `AppState` (start, split, close, resize, equalize, zoom, navigate, reassign or pane attention), the application shall save the change within the save delay even while no window is open.

**PERSIST-2.10** When a worktree is created or removed through the control socket, a paired device or the web server, the application shall save the result within the save delay even while no window is open.

**PERSIST-2.11** When a paired device reorders projects or worktrees or acknowledges attention, the application shall save the change within the save delay even while no window is open.

**PERSIST-2.12** When a background source (an attention auto-clear timer or a branch change found by the filesystem monitor) changes `AppState`, the application shall save the change within the save delay even while no window is open.

**PERSIST-2.13** While a state write is in flight, the application shall replace queued snapshots with the latest submitted snapshot before starting the next write.

**PERSIST-2.14** When a Mac window changes its shared application state binding, the application shall schedule the current state for saving without waiting for a scene update.

**PERSIST-2.15** When a caller waits for the next coalesced `AppState` save, the application shall preserve the armed debounce timer, resume once that snapshot or a newer one is durably written, and propagate any write failure.

**PERSIST-2.16** While referenced worktree history revisions are unchanged since the previous successful save, the application shall skip scanning and synchronizing `worktree-history` while still performing a full orphan sweep on the first save after launch or after a save failure.

### PERSIST-3.x — Restore on Launch

**PERSIST-3.1** When the application launches with an existing `state.json`, it shall restore the sidebar with all saved repositories and worktrees.

**PERSIST-3.2** When the application launches, it shall restore the saved split tree topology for each worktree.

**PERSIST-3.3** When the application launches, it shall automatically start fresh terminal surfaces for each worktree whose persisted `state` was `.running`.

**PERSIST-3.4** When the application launches, it shall restore the window frame position, size, and sidebar width.

**PERSIST-3.5** When the application launches, it shall re-select the previously selected worktree.

**PERSIST-3.6** When the application launches, it shall run worktree discovery for each repository to reconcile saved state against current disk state.

**PERSIST-3.7** If `state.json` exists but fails to decode at launch (corruption from a crashed mid-write, hand-edit typo, or schema mismatch across app versions), then the application shall move the file aside to a timestamped backup at `state.json.corrupt.<milliseconds-since-epoch>` and proceed with a fresh `AppState`. The corrupt file shall remain on disk so the user can recover the prior data manually; the application shall not silently overwrite it on the next save.

**PERSIST-3.8** When Graftty quits and reopens with running worktrees, the application shall restore each pane's last title or PWD label and preserve title-over-PWD precedence as fresh metadata arrives.

**PERSIST-3.9** When the application saves its state, it shall include each pane's current title and directory, so a crash or forced quit does not lose terminal tab names.

**PERSIST-3.10** When a saved split tree lists a pane slot more than once, the application shall load the worktree with the first occurrence of that slot and drop the others, preserving the rest of the layout.

### PERSIST-4.x — Non-Persisted State

**PERSIST-4.1** The application shall not persist shell scrollback, terminal screen buffer content, or the specific processes that were running.

### PERSIST-5.x — JSON File Stores

**PERSIST-5.1** When a JSONFileStore loads a file that does not exist, the application shall return nil without creating the file, its directory, or a corrupt-file backup.

**PERSIST-5.2** When a JSONFileStore saves a value, the application shall create missing parent directories unless the store opts out, replace the file atomically, and apply the store's configured POSIX permissions.

**PERSIST-5.3** When a JSONFileStore moves a corrupt file aside, the application shall rename it beside the original as either `<name>.corrupt.<milliseconds>` or `<name>.corrupt-<seconds>`, per the store's configured backup naming, leaving no file at the original path.

**PERSIST-5.4** The application shall encode a JSONFileStore's dates and output formatting exactly as the store is configured, so a migrated store keeps the byte format its earlier releases wrote.

**PERSIST-5.5** When an ObservableListStore is mutated before its asynchronous load completes, the application shall first load the persisted rows synchronously so the write builds on them instead of replacing them with an empty list.

**PERSIST-5.6** When an ObservableListStore reads malformed JSON, the application shall present an empty list and move the file aside only if the store's corrupt-file policy is moveAside.

**PERSIST-5.7** If a JSONFileStore's value rejects the file's contents with its own error while decoding, then the application shall report the contents as malformed with a DecodingError, so the store's corrupt-file recovery applies.

**PERSIST-5.8** If a remote device ID file cannot be read for a reason other than absence or malformed contents, then the application shall throw the read error and preserve the persisted identity.

**PERSIST-5.9** When a JSONFileStore writes with configured POSIX permissions, the application shall apply those permissions to the temporary file before atomically publishing it at the destination.

**PERSIST-5.10** When remote identity stores in one process refer to the same destination path, the application shall serialize their complete read-and-generate transactions so they return the same persisted identity.

**PERSIST-5.11** When an asynchronous list load finishes after a successful write, the application shall preserve the written file rather than archive it as corrupt.

**PERSIST-5.12** If a corrupt file cannot be moved aside, then the application shall preserve it and surface the failure before allowing a replacement write.

**PERSIST-5.13** When host identity stores use their default locations, the application shall look for the file-backed host key and device ID in the same state directory, including during Keychain migration.

**PERSIST-5.14** If corrupt pinned-host data cannot be moved aside during a connection metadata refresh, then the client shall surface the recovery error and preserve the original file.

**PERSIST-5.15** If AppState recovery encounters a non-decoding read error, then the application shall preserve the original file without a corrupt backup and reject saves of the fallback state until the original state is reloaded.

**PERSIST-5.16** If corrupt-file recovery encounters a non-decoding read error, then the application shall throw the read error and leave the original file and backup names unchanged.

**PERSIST-5.17** If a trusted-peer list cannot be read for a non-decoding reason, then the application shall reject reads and mutations with the read error and preserve all saved peers for a later retry.

**PERSIST-5.18** If a pinned-host list cannot be read for a non-decoding reason, then the application shall reject reads and mutations with the read error and preserve all saved pins for a later retry.

**PERSIST-5.19** If an observable list encounters a non-decoding read error, then the application shall leave it unloaded and block writes until a later load succeeds so mutations retain the persisted rows.

**PERSIST-5.20** When a JSONFileStore publishes a file, the application shall synchronize its contents and then fsync the containing directory once before returning success, propagating synchronization failures.

**PERSIST-5.21** When a JSONFileStore writes with a custom POSIX mode, the application shall apply that mode before publication and preserve it at the destination.

**PERSIST-5.22** When a store writes with default permissions, the application shall create missing directories at 0700 and stage and publish the file at 0600.

**PERSIST-5.23** When migrating a legacy SSH identity to Keychain, the application shall preserve the original key and delete its plaintext file only after reading back the same key.

**PERSIST-5.24** When persisting an SSH identity in the default location, the application shall use the device-only after-first-unlock Keychain on iOS and an owner-only identity file on macOS and Linux.

**PERSIST-5.25** When a new iOS installation has no legacy identity, the application shall generate a fresh SSH identity before pairing with a new device ID.

## PWD — Manual Pane Routing

### PWD-1.x — User-Initiated Move

**PWD-1.1** When the user opens the right-click context menu on a pane in the sidebar, the application shall offer a "Move to <worktree-name>" entry that targets the worktree whose filesystem path is the longest prefix of the pane's inner-shell working directory across all repos. The shell's working directory is resolved by reading the inner-shell PID from the zmx session log at `<ZMX_DIR>/logs/<session>.log` (falling back to the rotated sibling `<ZMX_DIR>/logs/<session>.log.old` when the spawn line is no longer in the current file) and querying its current working directory via `proc_pidinfo(PROC_PIDVNODEPATHINFO)`.

**PWD-1.2** If no worktree path is a prefix of the inner-shell working directory, or the matching worktree is the pane's current host, then the application shall render the entry from `PWD-1.1` as a disabled "Move to current worktree" item so the user can see *why* the action is unavailable rather than have it disappear.

**PWD-1.3** When the user opens the right-click context menu on a pane, the application shall additionally offer a "Move to worktree" submenu listing every other worktree in the same repository as the pane's current host. Selecting an entry shall move the pane to that worktree regardless of the pane's current shell working directory. Cross-repository moves are out of scope — the submenu shall not list worktrees from other repos.

### PWD-2.x — Reassignment

**PWD-2.1** When the destination worktree differs from the current worktree, the application shall remove the pane from the source worktree's split tree and insert it into the destination worktree's split tree.

**PWD-2.2** When a reassignment leaves the source worktree with no remaining panes, the application shall transition the source worktree to the closed state.

**PWD-2.3** When a reassignment completes, the application shall set the destination worktree as the selected worktree and focus the moved pane — but only when the reassigned pane was the focused pane of the currently-selected worktree at the moment of the move. For any reassignment of a non-focused pane (a background shell's `cd`, e.g. an autonomous claude-code session in a worktree the user isn't looking at), the sidebar shall reflect the move via `PWD-2.1` / `PWD-2.2` but the user's current selection shall not change. This guards against multiple concurrent agent sessions autonomously yanking the user's view around; without the gate a single background `cd` hijacks the UI mid-typing.

**PWD-2.4** When the destination worktree was previously in the closed state, the application shall transition it to the running state as part of the reassignment.

### PWD-3.x — Position Memory

**PWD-3.1** Before removing a pane from a source worktree, the application shall record its split-tree position — an anchor leaf, split direction, and before/after placement — keyed by `(terminalID, worktreePath)`.

**PWD-3.2** When reinserting a pane into a worktree for which a remembered position exists and whose anchor leaf is still present, the application shall restore the pane adjacent to that anchor with the recorded direction and placement.

**PWD-3.3** If no usable remembered position exists for the destination worktree, the application shall insert the pane at the first available leaf with a horizontal split as a fallback.

**PWD-3.4** Position memory shall be maintained in-process only and not persisted across app restarts.

## KEY — Keyboard, Clipboard, and Mouse Integration

### KEY-1.x — Keyboard Forwarding

**KEY-1.1** When a terminal receives ordinary text or Command-modified keyboard input outside text composition, the application shall forward the event to libghostty without duplicating text so terminal keybindings remain available.

**KEY-1.2** When libghostty reports that a key was not handled, the application shall allow the event to continue up the responder chain.

**KEY-1.3** Application-level menu keyboard shortcuts (Cmd+D split, Cmd+W close pane, Shift+Cmd+W close window, Shift+Cmd+O add project, and pane navigation shortcuts) shall be matched by AppKit's menu `keyEquivalent` interception before the keyDown event reaches the terminal, so menu shortcuts override any conflicting libghostty keybinding. Close Pane and Close Window shall use the chords that Ghostty's configuration gives to `close_surface` and `close_window`.

**KEY-1.4** When a modifier key is pressed or released over a terminal pane (AppKit `flagsChanged`), the application shall forward the modifier transition to libghostty as a modifier-only key event, so link hover state refreshes and a cmd+click on an already-hovered file path opens the editor without requiring mouse movement.

**KEY-1.5** When a modifier key is pressed while the pointer hovers a terminal pane that is not first responder, the application shall refresh that pane's link hover state, so cmd+click on a file path in an unfocused pane opens the editor without first moving the mouse. (AppKit delivers `flagsChanged` only to the first responder, so KEY-1.4's forwarding does not reach the hovered pane, and the click's own mouse-pos event is cell-deduped inside libghostty.)

**KEY-1.6** When macOS supplies provisional text to a terminal, the application shall expose an AppKit text input client that retains composition separately from terminal input.

**KEY-1.7** When macOS commits text to the focused terminal, the application shall deliver it once as single-line text without appending Return or forwarding terminal control characters.

**KEY-1.8** When a composing terminal loses focus, closes, or becomes read-only, the application shall discard provisional text and reject subsequent text callbacks while that pane is unavailable for input.

**KEY-1.9** When a key edits terminal text composition, the application shall keep that press, its repeats, and its release out of the terminal input stream, including after composition ends.

**KEY-1.10** When a host-managed terminal receives Shift-modified editing or navigation keys, the application shall forward their presses, repeats, and releases to libghostty with Shift preserved instead of writing unmodified escape sequences.

**KEY-1.11** When the focused terminal receives Control+Return or Control+keypad Enter as a key equivalent, the application shall dispatch the press and repeats through terminal input with modifiers preserved and consume the equivalent before AppKit opens a context menu.

### KEY-2.x — Clipboard

**KEY-2.1** When libghostty requests a clipboard write (e.g., from `Cmd+C` or the context menu Copy), the application shall write the provided content to `NSPasteboard.general`.

**KEY-2.2** When libghostty requests a clipboard read (e.g., from `Cmd+V` or the context menu Paste), the application shall read from `NSPasteboard.general` and return the text via `ghostty_surface_complete_clipboard_request`.

**KEY-2.3** When libghostty requests a selection clipboard write or read (GHOSTTY_CLIPBOARD_SELECTION), the application shall not route it to NSPasteboard.general, so Ghostty's default macOS primary copy-on-select cannot overwrite the user's system clipboard.

**KEY-2.4** OSC 52 read-confirmation prompts shall be declined by default for security; terminal programs requesting OSC 52 reads shall fail silently rather than succeeding without user consent.

### KEY-3.x

**KEY-3.1** When the user presses `⌘T` while `appState.selectedWorktreePath`

**KEY-3.2** While presenting the Add Worktree sheet via `⌘T`, if the

### KEY-4.x — Voice dictation

**KEY-4.1** While Graftty dictation is listening, the application shall preview revised speech without writing provisional text to the terminal.

**KEY-4.2** When a finalized dictation utterance consists of Send prompt, the application shall submit once and stop listening without inserting the command words.

**KEY-4.3** When ordinary dictation finalizes at a pause, the application shall insert single-line text once, separate successive utterances with a space, and keep listening without submitting.

**KEY-4.4** When dictation stops or its terminal becomes unavailable, the application shall reject later recognition callbacks and shall not submit the terminal input.

**KEY-4.5** While voice dictation is listening, the application shall pulse the sidebar microphone and display a Send prompt hint inline in the expanded sidebar or beside the collapsed rail.

**KEY-4.6** While the collapsed sidebar displays a dictation hint, the application shall keep the microphone control and its callout from taking terminal keyboard focus.

**KEY-4.7** When Graftty requests dictation access, the packaged application shall explain microphone and speech recognition use to macOS.

**KEY-4.8** While recognition finalizes an utterance, the application shall retain subsequent microphone audio for the next utterance or stop with an error if buffering capacity is exceeded.

**KEY-4.9** When on-device speech recognition completes an utterance before its task ends, the application shall commit that utterance once, preserve it across later previews, and recognize a standalone Send prompt command.

**KEY-4.10** While provisional dictation exceeds the terminal pane width, the application shall wrap its preview within the pane, reflow it on resize, and keep terminal keyboard focus.

**KEY-4.11** When voice dictation shows an error, the application shall hide it after a few seconds.

**KEY-4.12** When the person clicks anywhere while a voice dictation error is showing, the application shall hide the error.

## MOUSE — Keyboard, Clipboard, and Mouse Integration

### MOUSE-1.x — Mouse

**MOUSE-1.1** When libghostty requests a new mouse cursor shape via `MOUSE_SHAPE`, the application shall map the shape to the closest `NSCursor` and apply it to the targeted surface view.

**MOUSE-1.2** When libghostty requests cursor visibility change via `MOUSE_VISIBILITY`, the application shall hide or show the system cursor, using a reference-counted pair of `NSCursor.hide()` / `NSCursor.unhide()` so repeated HIDDEN events do not leak into permanent invisibility.

**MOUSE-1.3** When a terminal pane is destroyed while its cursor is hidden, the application shall unhide the cursor as part of teardown so the destroyed pane cannot leave the cursor invisible.

**MOUSE-1.4** When libghostty fires `OPEN_URL` in response to a user gesture on a detected URL (e.g., Cmd-click), the application shall open the URL using `NSWorkspace.shared.open`.

## BELL — Keyboard, Clipboard, and Mouse Integration

### BELL-1.x — Bell

**BELL-1.1** When libghostty fires `RING_BELL`, the application shall play the system beep sound.

## NOTIF — Desktop Notifications and Shell Integration Signals

### NOTIF-1.x — Desktop Notifications

**NOTIF-1.1** When libghostty fires `DESKTOP_NOTIFICATION` (OSC 9), the application shall post a banner notification via `UNUserNotificationCenter` using the title and body provided.

**NOTIF-1.2** If notification authorization has not yet been determined, the application shall request authorization on the first notification and post once authorization is granted.

**NOTIF-1.3** If the user has denied notification authorization, the application shall silently skip the notification rather than surfacing an error.

**NOTIF-1.4** When a stopped turn includes a nonblank request for the user, the application shall send a native notification with the request, stable purpose title, and worktree identity. If the turn has no such request, then the application shall suppress the notification.

**NOTIF-1.5** When another agent Attention notification is sent for the same worktree, the application shall replace its existing macOS notification while keeping other worktrees' notifications distinct.

**NOTIF-1.6** While Graftty is active, agent Attention notifications shall display native banners and sounds using the user's macOS notification settings.

**NOTIF-1.7** When a stopped turn reaches Graftty through the hook or file handoff, the application shall retain its completion and post a desktop notification once for an ask or explicit notice, ignore duplicate deliveries, and ignore ordinary stops older than recorded activity or provider progress.

**NOTIF-1.8** When a connected Remote Mac records a stopped turn that requests input, the application shall send one macOS notification with its stable purpose title and worktree identity. The application shall keep routine completions, repeated snapshots, initial snapshots, and superseded prompts at the same target silent.

**NOTIF-1.9** When a native Attention notification represents the home checkout, the application shall use the current project icon and fallback instead of its stored worktree emoji while preserving linked worktree identities and notification activation routes.

**NOTIF-1.10** When identity lookup or notification authorization overlaps a newer Attention notification for the same worktree, the application shall deliver only the latest pending notification while preserving independent worktree deliveries and cleaning its original attachment source file.

**NOTIF-1.11** When the user activates a local agent notification, the application shall retain the request until a window can open its worktree through the normal selection path, restoring terminal surfaces and the originating pane without changing selection or acknowledging attention if the worktree cannot wake.

**NOTIF-1.12** When a mobile client receives a new, unacknowledged stopped turn that requests input, the application shall notify once with the request, deduplicate repeated and older snapshots across reconnects and relaunches, and keep hosts distinct. Routine and acknowledged stops shall remain silent.

**NOTIF-1.13** When an agent requests input while GrafttyMobile is suspended or terminated, the application shall send an encrypted APNs alert through Graftty-server to the paired device and route activation to its authenticated host, worktree, and pane.

**NOTIF-1.14** When an agent requests permission or input on mobile, the application shall deliver a native notification once per new request, suppress command-finished markers, and suppress an older prompt superseded by a stop at the same pane.

**NOTIF-1.15** When preparing a Graftty-server push, the application shall encrypt notification content and routing identity for each phone using HPKE, and reject tampered or oversized ciphertext.

**NOTIF-1.16** When encoding a Graftty-server push request, the application shall use the relay's protojson field names, enum names, base64 bytes, and a stable event identifier for retries.

**NOTIF-1.17** When enrolling a phone with Graftty-server, the application shall send its APNs token and encryption public key over authenticated HTTPS using the server's registration contract.

**NOTIF-1.18** When Graftty-server batches or rejects a push, the application shall preserve that delivery result instead of reporting that APNs delivered it.

**NOTIF-1.19** When preparing a Graftty-server push request, the application shall reject targets whose projected APNs JSON exceeds 4096 bytes including base64 content and relay metadata.

**NOTIF-1.20** When a mobile notification opens a closed worktree, the application shall reopen it and wait for a running pane, restore the stable pane target, and cancel activation if newer navigation supersedes it.

**NOTIF-1.21** While the mobile application has not installed its notification delegate, creating notification state and receiving snapshots shall not access the system notification service.

**NOTIF-1.22** When the mobile application initializes, the application shall install its notification delegate before constructing the root view so launch notification responses can be received.

**NOTIF-1.23** When mobile receives the same originating stopped-turn question through direct and relayed connections, the application shall notify once across reconnects and relaunches while preserving distinct origins and later occurrences.

**NOTIF-1.24** If a mobile notification lacks a pane identity and its worktree has multiple panes, then the application shall report that the pane cannot be identified instead of opening an unrelated pane.

**NOTIF-1.25** When mobile receives the same input request through direct and relayed connections, the application shall notify once across ledger reloads while preserving later requests and distinct pane slots.

**NOTIF-1.26** While the mobile notification view remains active after a reported reconnect failure, a later same-target notification response shall trigger a fresh activation attempt and display its live session without requiring a scene transition or view remount.

**NOTIF-1.27** When a notification reopens a retained mobile pane whose pending history has expired, the application shall refresh its checkpoint and load older history on scroll demand while preserving the retained client and usable live output and input.

**NOTIF-1.28** When a resolved notification attaches its mobile pane, the application shall consume recovery intent once within that window for the matching host and pane, preserve its in-flight recovery task identity, and discard intent superseded by newer navigation.

**NOTIF-1.29** When an agent request is dismissed or superseded while native notification authorization or identity lookup is pending, the application shall suppress its obsolete notification before submission.

**NOTIF-1.30** When the user navigates elsewhere or a connection for a remote notification fails, the Mac application shall discard that pending activation.

**NOTIF-1.31** When receiving an encrypted mobile push, the application shall reveal its content and route only after verifying the current paired host key and device identity.

**NOTIF-1.32** When mobile push authorization changes or Apple issues a new token, the application shall synchronize the latest authorized token, ignore late callbacks after authorization is withdrawn, and disable its relay registration.

**NOTIF-1.33** When an enrolled mobile device receives an agent event through its authenticated connection, the application shall use a single system alert path for that occurrence and keep local alerts for events outside the active push enrollment.

**NOTIF-1.34** When relay sign-in fails, the application shall distinguish a canceled sign-in, an unavailable sign-in window, an unverifiable callback, and a relay connection failure without showing credentials.

**NOTIF-1.35** When a notification's authenticated worktree snapshot fails during reconnect, the application shall retry a transient read once while the tap remains current.

**NOTIF-1.36** When a Mac prepares an encrypted push, the application shall accept recipient keys signed by a currently paired mobile device and reject unsigned or substituted keys.

**NOTIF-1.37** When the mobile application is unlocked with a paired host, it shall ask for notification permission, and shall not ask before the first pairing succeeds.

**NOTIF-1.38** When a notification on GrafttyMobile or a paired Mac announces a permission request that names its action, the application shall name only the agent and say that it needs permission.

### NOTIF-2.x — Attention Badge Auto-Population

**NOTIF-2.1** When libghostty fires `COMMAND_FINISHED` with a zero exit code on a pane, the application shall set *that pane's* pane-scoped attention overlay to a checkmark indicator that auto-clears after 3 seconds. Sibling panes in the same worktree are unaffected.

**NOTIF-2.2** When libghostty fires `COMMAND_FINISHED` with a non-zero exit code on a pane, the application shall set *that pane's* pane-scoped attention overlay to an error indicator that auto-clears after 8 seconds. Sibling panes in the same worktree are unaffected.

**NOTIF-2.3** Auto-populated attention overlays from shell-integration events shall share the clearing semantics defined in STATE-2.x; a subsequent event on the same pane replaces that pane's previous overlay without affecting sibling panes' overlays.

## CONFIG — Shell Integration Configuration

### CONFIG-1.x — Config Loading

**CONFIG-1.1** At startup, the application shall call `ghostty_config_load_default_files` to load the XDG-standard ghostty config paths.

**CONFIG-1.2** In addition to the XDG paths, the application shall load the Ghostty macOS app's config file at `~/Library/Application Support/com.mitchellh.ghostty/config` if the file exists. Values loaded later shall override earlier values.

**CONFIG-1.3** After loading config files, the application shall call `ghostty_config_load_recursive_files` to resolve any `config-file = …` include directives.

### CONFIG-2.x — Shell Integration Script Discovery

**CONFIG-2.1** Before calling `ghostty_init`, the application shall set the `GHOSTTY_RESOURCES_DIR` environment variable so libghostty can locate its per-shell integration scripts.

**CONFIG-2.2** If `GHOSTTY_RESOURCES_DIR` names an existing directory containing a `shell-integration` directory, then the application shall preserve that explicit override; otherwise it shall use the bundled resources or report them unavailable.

**CONFIG-2.3** Otherwise, the application shall set `GHOSTTY_RESOURCES_DIR` to the `ghostty` directory vendored in GrafttyKit's resource bundle (per CONFIG-2.5), so shell integration does not depend on a separately installed Ghostty.app.

**CONFIG-2.4** If the vendored ghostty resources are missing from the application bundle, the application shall log a warning identifying the problem and continue with shell-integration features (OSC 7 auto-reporting, OSC 133 prompt marks, `COMMAND_FINISHED`, and `PROGRESS_REPORT`) unavailable; spawned shells shall still function.

**CONFIG-2.5** The application bundle shall include ghostty's per-shell integration scripts and the `xterm-ghostty` terminfo entry as vendored resources, pinned to the ghostty version backing libghostty-spm, with upstream license headers preserved and a provenance record, so shell integration works without a separately installed Ghostty.app.

**CONFIG-2.6** The application shall resolve GrafttyKit's SwiftPM resource bundle, including the Linux host maintenance installer, from the packaged `.app` layout (`Contents/Resources/`), falling back to `Bundle.module` only for `swift test`/`swift run`, so a distributed app does not trap on SwiftPM's generated accessor (which probes only the `.app` root and the compiling machine's `.build` path — neither present once shipped).

**CONFIG-2.7** If GrafttyKit's resource bundle uses either SwiftPM's flat layout or the standard macOS `Contents/Resources` layout produced by Swift 6.4's build system, then the application shall locate the bundled web client assets, agent plugin payload, Codex wrapper template, and vendored ghostty runtime resources.

**CONFIG-2.8** When provider marks are loaded in a packaged application, the application shall resolve their shipped resource bundle without accessing the build machine's bundle path, and shall fall back to a terminal icon if that bundle is missing.

## DIVERGE — Worktree Divergence Indicator

### DIVERGE-1.x — Display

**DIVERGE-1.1** While a Mac sidebar row shows divergence, the application shall keep it on the status line or below the summary in Needs you and replace it with a heading removal button for a removable merged worktree.

**DIVERGE-1.2** The indicator shall display zero, one, or both of the following on a single line, separated by a single space when both are present:

**DIVERGE-1.3** On hover, the indicator shall surface a system tooltip containing the insertion/deletion line counts in the form `+<I> -<D> lines` (with zero sides omitted), optionally suffixed with `, uncommitted changes` when the worktree has uncommitted changes. When there are neither line changes nor uncommitted changes, no tooltip is shown.

**DIVERGE-1.4** When the worktree's ahead count, behind count, insertion count, and deletion count are all zero and there are no uncommitted changes, the indicator shall render no text.

**DIVERGE-1.5** When the repository has no `origin` remote or the default branch name cannot be resolved, the indicator shall render no text for any worktree in that repository.

**DIVERGE-1.6** While a worktree is in the stale state, the indicator shall render no text.

**DIVERGE-1.7** While an ordinary iPad sidebar row outside Needs you has Git divergence or uncommitted changes, the application shall show the ahead, behind and dirty indicators at the trailing edge of its status line unless the row offers to remove a merged worktree.

**DIVERGE-1.9** While a worktree has an unfinished merge, the Mac and mobile sidebar rows shall draw the ahead and behind counts in the merge-conflict color and outline of a PR/MR badge, show a zero ahead count when there is nothing else to draw, and explain in hover or accessibility text that the merge must be committed or aborted.

### DIVERGE-2.x — Origin Default Branch Resolution

**DIVERGE-2.1** The application shall resolve each repository's default branch name by running `git symbolic-ref --short refs/remotes/origin/HEAD` and stripping the `origin/` prefix from the result.

**DIVERGE-2.2** If `refs/remotes/origin/HEAD` is not set, the application shall probe the refs `origin/main`, `origin/master`, and `origin/develop` in that order via `git show-ref --verify` and use the matching branch name.

**DIVERGE-2.3** The application shall not perform any network operations to resolve the default branch name.

**DIVERGE-2.4** The application shall cache each repository's resolved origin default branch result (including a confirmed absence) for the duration of the session, invalidate that cache when origin configuration or default-branch refs change, and treat transient Git errors as retryable rather than caching absence.

### DIVERGE-3.x — Computation

**DIVERGE-3.0** Divergence shall be measured against the union of a worktree's upstream refs:

**DIVERGE-3.1** The application shall compute the ahead and behind counts against the upstream refs from `DIVERGE-3.0`. When there is a single ref, the application shall run one `git rev-list --left-right --count HEAD...<ref>` and read the left count as ahead and the right count as behind. When there are two refs, the application shall run `git rev-list --count <refs> ^HEAD` for behind and `git rev-list --count HEAD ^<refs>` for ahead; `rev-list` natively dedupes, so a commit reachable from both upstream refs is counted once.

**DIVERGE-3.2** When computing insertion and deletion line counts, the application shall run `git diff --shortstat <ref>...HEAD` where `<ref>` is `origin/<worktree-branch>` when that tracking ref exists, otherwise the local default branch for pinned agents with auto-tracking enabled or `origin/<defaultBranch>` for other worktrees. The diff shall use a single ref rather than the full union, and when the tracking ref exists the application shall separately diff the default ref the same way for the whole branch's line counts.

**DIVERGE-3.3** The application shall detect uncommitted changes in each worktree by running `git status --porcelain` and treating any non-empty output (including modified, staged, deleted, or untracked entries) as "has uncommitted changes".

**DIVERGE-3.4** All git computation for divergence indicators shall run off the main thread and shall not block the UI.

**DIVERGE-3.5** Divergence counts and the uncommitted-changes flag shall be held in memory only and shall not be written to `state.json`.

**DIVERGE-3.7** While MERGE_HEAD exists in a worktree's own Git directory, including a linked worktree's, the application shall report an unfinished merge, ignore the file for one minute after HEAD moves to the commit that completes the merge, spawn Git for this only within a minute of HEAD moving, and carry it to paired clients.

### DIVERGE-4.x — Refresh Triggers

**DIVERGE-4.1** When a repository is added to the sidebar, the application shall compute divergence counts for each of its worktrees.

**DIVERGE-4.2** When a worktree's HEAD reference changes, the application shall recompute that worktree's divergence counts immediately, without waiting for the polling fallback.

**DIVERGE-4.3** The application shall run `git fetch --no-tags --prune origin` (with no refspec, so the remote's configured fetch rules advance every tracked branch) and recompute divergence counts per repository on a 30-second base cadence, doubling the interval for each consecutive fetch failure (capped by `ExponentialBackoff`'s 32× max shift and a 30-minute hard cap, whichever binds first). A fast 5-second polling ticker drives the eligibility check; actual fetches are gated by the per-repo cadence so tracked repositories are not hammered.

**DIVERGE-4.4** While a divergence computation is in flight for a particular worktree, duplicate refresh requests for that worktree shall be coalesced into at most one trailing refresh carrying the latest repository and branch values. Each generation-valid computation shall publish its completed snapshot before the trailing refresh begins, so computations slower than the polling interval still make visible progress instead of perpetually suppressing one another. After 30 seconds (the in-flight abandonment threshold), a subsequent refresh shall supersede the prior Task immediately: the generation counter is bumped so the stuck Task's late `apply` is discarded, and the superseding request replaces any queued trailing request. `clear(worktreePath:)` shall discard both active and queued refresh state. Without trailing coalescing, an authoritative HEAD or post-fetch refresh that arrives behind an older computation is dropped and stale divergence can be published until the polling fallback.

**DIVERGE-4.5** When `WorktreeStatsStore.clear(worktreePath:)` is called — whether from a stale transition (GIT-3.13), a Dismiss (GIT-3.6), or a Delete (GIT-4.10) — a fetch that was already in flight at that moment shall not repopulate `stats` after the clear. Each `clear` bumps a per-path generation counter; `apply` captures the generation at refresh time and drops the write if the counter changed during the await. Without this, a `git worktree remove` that fires shortly after the 5s-polling refresh leaves the divergence indicator flashing back onto a cleared row for the duration of the git subprocess (~50–200ms). Mirrors `PRStatusStore`'s pattern (PR status gained this protection earlier; stats store was lagging).

**DIVERGE-4.6** When the divergence-stats polling tick fires, the application shall recompute at most four eligible worktrees, including running worktrees and closed pinned or main worktrees with auto-tracking enabled, and closed worktrees last seen with an unfinished merge, and advance a round-robin cursor so every eligible worktree is recomputed within `ceil(eligibleCount / 4)` ticks. If the same tick dispatches a per-repo `git fetch`, that repository's worktrees shall be skipped because the fetch handler itself recomputes them on success; fetch-due repositories outside the network batch shall remain eligible for the local recompute batch.

**DIVERGE-4.7** When a remote-tracking-ref change event fires (GIT-2.5), the application shall immediately refresh divergence stats for every running worktree in the affected repository, without waiting for the polling fallback.

**DIVERGE-4.8** While the Mac is inactive and memory pressure is below critical, the application shall continue polling divergence stats.

**DIVERGE-4.9** When a compute attempt fails transiently (the default branch was resolvable but `git rev-list`/`diff-tree`/etc. threw), the application shall preserve the worktree's last-known `WorktreeStats` rather than clearing the sidebar gutter. Only when the repo has no resolvable default branch at all (origin removed, clone converted to non-origin setup) shall the stats be wiped. Without this, the ↑N ↓M badge flickers off for the polling window whenever git is briefly unhealthy — same UX concern as `PR-7.10`.

**DIVERGE-4.10** When the divergence-stats polling tick visits a repository whose `git fetch` cooldown has elapsed but which currently has no running worktrees, the application shall not mark that repository as having an in-flight fetch. Without this, claiming a fetch slot before checking for running worktrees leaves the repo path latched in its in-flight fetch slot: every subsequent poll classifies it as active, skips the local-compute gate, and never re-invokes `WorktreeStatsStore.refresh`. The user-visible shape is a sidebar gutter whose ↓N count remains frozen until the app is relaunched.

**DIVERGE-4.11** If a per-repo `git fetch` dispatched by the divergence-stats polling tick remains in flight past the abandonment threshold despite its subprocess deadline, then the application shall treat the repo slot as abandoned and let a later tick dispatch a fresh fetch rather than latch the repo path for the lifetime of the session.

**DIVERGE-4.12** When recurring divergence computation invokes local Git commands, the application shall enforce one end-to-end subprocess budget below the 30-second in-flight abandonment threshold so a filesystem-blocked command is terminated and fallback probes stop before a replacement can be dispatched, preventing child-process and pipe-descriptor accumulation.

**DIVERGE-4.13** When polling linked worktrees together, the application shall share shallow state and upstream tips across the batch and read each worktree’s HEAD and dirty state in one status command.

**DIVERGE-4.14** When a fetch or an origin-ref notification schedules a repository's worktrees together, the application shall submit their refreshes to the shared process limiter with at most four workers.

**DIVERGE-4.15** When an origin-ref notification arrives after a completed repository fetch without any subsequent on-disk origin-ref change, the application shall reuse the fetch's refresh instead of starting a duplicate stats pass; if origin refs change after the fetch (including while Git is running), the application shall preserve the trailing refresh.

**DIVERGE-4.16** When RemoteBranchStore already holds a fresh ref snapshot captured at or after the repository's last invalidation, WorktreeStatsStore and GitAutoTracking shall reuse it without spawning a duplicate ref scan; when refs are invalidated or a shared scan fails transiently, WorktreeStatsStore shall run a fresh scan or preserve last-known stats without resurrecting a cleared repository.

**DIVERGE-4.17** When determining whether a normal, linked, or bare repository is shallow, the application shall inspect its common Git directory's shallow file without spawning Git and shall immediately reflect shallow, deepen, and unshallow transitions.

**DIVERGE-4.18** When polling worktree status and uncommitted line counts, the application shall leave the Git index unchanged so polling does not compete with a merge for its lock.

## TECH — Technology Constraints

### TECH-1.x

**TECH-1** The application shall be built in Swift using SwiftUI for app chrome and AppKit for terminal view hosting.

### TECH-2.x

**TECH-2** The application shall use libghostty, built from the pinned Ghostty commit and patch series in `deps/ghostty`, as its terminal engine.

### TECH-3.x

**TECH-3** The application shall target macOS 14 Sonoma as its minimum supported version.

### TECH-4.x

**TECH-4** The application shall reuse the following components from the Ghostty project (MIT-licensed): `SplitTree`, `SplitView`, `Ghostty.Surface`, `Ghostty.App`, `Ghostty.Config`, and `SurfaceView_AppKit`.

### TECH-5.x

**TECH-5** The application shall invoke every external tool (`git`, `gh`, `glab`, `zmx`) with `LC_ALL=C` in the child environment so output parsers written against English strings (e.g. `git diff --shortstat` "insertion"/"deletion" markers, `gh pr checks` bucket names) keep working when the user's shell locale is non-English. This is a forcing function — the alternative (locale-robust parsers across multiple tools) is fragile and brittle.

### TECH-6.x

**TECH-6.1** If an iOS CI test shard loses access to its selected simulator or `xcodebuild` produces no output before its five-minute startup deadline, then the workflow shall create and boot a replacement simulator and retry `xcodebuild` exactly once. The workflow shall not retry ordinary build or test failures.

**TECH-6.2** While an iOS CI shard discovers its simulator destination, the workflow shall allow 60 seconds for discovery on both the first attempt and its bounded recovery attempt.

**TECH-6.3** When CI partitions Swift tests, the workflow shall select every discovered non-ownership test exactly once, preserve the separate ownership corpus gate, and reject an empty discovery result.

**TECH-6.4** When an iOS CI runner executes multiple test batches, the workflow shall preserve separate test processes and result bundles, reuse its simulator, execute later batches after a test failure, and retain the failure status.

**TECH-6.5** When the macOS dispatch diagnostic samples a completed suite, the tool shall report blocked dispatch workers separately from idle workers, unclassified workers, and dedicated threads, retain raw stacks and suite order, and reject missing suite samples.

**TECH-6.6** When the macOS dispatch diagnostic runs a CI capture, the tool shall require the paging renderer configuration, apply CI skip conditions, and preserve CI process order through the final parallel ownership gate.

**TECH-6.7** When the native sidebar test fixture creates a window, the fixture shall disable native window animations before displaying the window.

**TECH-6.8** When an iOS CI shard runs in a results directory containing earlier bundles, the workflow shall use distinct result paths for the new invocation, execute every selected batch, and preserve the earlier evidence.

**TECH-6.9** When CI creates an iOS test simulator, the workflow shall choose the newest available runtime supporting its device type within the selected SDK's major and minor version ceiling.

**TECH-6.10** When the native image preview test fixture creates a window, the fixture shall disable native window animations before displaying the window.

**TECH-6.11** When the file preview test fixture opens a native preview window, the fixture shall disable native window animations before displaying the window.

**TECH-6.12** If simulator shutdown or deletion stalls during iOS CI cleanup, the runner shall bound each operation, attempt deletion even after a shutdown timeout, and preserve the test result.

**TECH-6.13** When an iOS test batch runs or retries, the runner shall stream its console output to a separate log beside each result bundle so that interrupted runs retain diagnostics.

**TECH-6.14** If xcodebuild prints its launch banner but no tests start within ten more minutes, the iOS runner shall retry once on a fresh simulator and shall never apply that deadline to running tests.

**TECH-6.15** While a macOS test process runs without GRAFTTY_SHOW_TEST_WINDOWS set, the test support shall keep every window transparent and closed to mouse events, so that tests do not cover or interrupt the desktop.

**TECH-6.16** When a macOS test launcher receives a termination signal while its helper is silent, the launcher shall kill the helper process group and reap the helper without waiting for the batch deadline.

## ZMX — zmx Session Backing

### ZMX-1.x — Bundling

**ZMX-1.1** The application shall include a `zmx` binary in the app bundle at `Graftty.app/Contents/Helpers/zmx`, mirroring the placement of the `graftty` CLI.

**ZMX-1.2** The bundled `zmx` binary shall be a universal Mach-O containing both `arm64` and `x86_64` slices, built from the pins in `scripts/zmx` by `scripts/zmx/build.sh`.

**ZMX-1.3** When `scripts/deps prepare` builds `zmx`, it shall record the built version in `.deps/zmx/VERSION` and its SHA256 values in `.deps/zmx/CHECKSUMS`.

### ZMX-2.x — Session Naming

**ZMX-2.1** The application shall derive the zmx session name for each pane as the literal string `"graftty-"` followed by the first 8 lowercase hex characters (i.e., the leading 4 bytes, yielding 32 bits of namespace uniqueness) of the pane's UUID with dashes stripped.

**ZMX-2.2** The session-naming function shall be deterministic and shall not change across releases without an explicit migration step, since changing it orphans every existing user's daemons.

### ZMX-3.x — Sandboxing

**ZMX-3.1** The application shall pass `ZMX_DIR=~/Library/Application Support/Graftty/zmx/` in the environment of every spawned `zmx` invocation, so Graftty-owned daemons live in a private socket directory distinct from any user-personal `zmx` usage.

**ZMX-3.2** The application shall create the `ZMX_DIR` path if it does not exist at launch.

### ZMX-4.x — Lifecycle Mapping

**ZMX-4.1** When the application creates a zmx-backed native terminal pane, it shall create a libghostty surface with `GHOSTTY_SURFACE_IO_BACKEND_HOST_MANAGED`, leave both `command` and `initial_input` unset, and start a host-owned attachment only after `ghostty_surface_new` succeeds and, except for the explicit background-launch escape hatch in TERM-11.10, the view's first layout settles. Existing paging-capable sessions use native snapshot restoration; new sessions and older daemons use a `zmx attach` PTY. Shell exit remains wired to `close_surface_cb` through `ghostty_surface_process_exit`.

**ZMX-4.2** When the application restores a worktree's split tree on launch (per `PERSIST-3.x`), each restored pane's surface shall be created with the same session name derived from the persisted pane UUID, so reattach to a surviving daemon is automatic.

**ZMX-4.3** When the application destroys a terminal surface (user-initiated close, automatic close on shell exit, or worktree stop), it shall asynchronously invoke `zmx kill --force <session>` for the matching session.

**ZMX-4.4** When the application quits, it shall close each native host-managed `zmx attach` client and shall not invoke `zmx kill` — detaching the short-lived client while leaving zmx daemons and their shells alive is the desired survival behavior.

**ZMX-4.5** When the application invokes synchronous zmx maintenance commands such as `zmx list` or `zmx kill --force <session>`, the subprocess wrapper shall apply a bounded timeout and terminate the command if it does not exit promptly. Cleanup paths, including test teardown, shall not block indefinitely on a degraded zmx daemon, because a wedged cleanup can leave `zmx attach` clients and their PTYs orphaned.

**ZMX-4.6** When a synchronous zmx subprocess emits more than a pipe buffer on stdout or stderr, the application shall drain both streams while the child is running so `pane show` and maintenance commands complete instead of deadlocking while waiting for the child to exit.

**ZMX-4.7** When a synchronous zmx subprocess times out, the application shall deliver SIGTERM to the timed-out child before the SIGKILL escalation, whichever thread launched it.

### ZMX-5.x — Fallback

**ZMX-5.1** If the bundled `zmx` binary is missing or not executable, the application shall fall back to libghostty's default `$SHELL` spawn behavior on a per-pane basis.

**ZMX-5.2** If the bundled `zmx` binary is unavailable at launch, the application shall present a single non-blocking informational alert explaining that terminals will not survive app quit. The alert shall not be re-presented within the same process lifetime.

**ZMX-5.3** Before creating a new terminal surface, the application shall probe whether the OS can allocate, grant, and unlock a PTY. If that probe fails, the application shall skip surface creation for that pane and log the failure rather than calling into libghostty and relying on a lower-level resource-exhaustion failure. This guard is best-effort and race-prone by nature, but it gives Graftty a controlled failure path when the system PTY pool is exhausted.

### ZMX-6.x — Pass-through Guarantees

**ZMX-6.1** Shell-integration OSC sequences (OSC 7 working directory, OSC 9 desktop notification, OSC 133 prompt marks, OSC 9;4 progress reports) shall continue to flow from the inner shell through `zmx` to libghostty unchanged. The `PWD-x.x`, `NOTIF-x.x`, and `KEY-x.x` requirements remain in force regardless of whether `zmx` is mediating the PTY.

**ZMX-6.2** The `GRAFTTY_SOCK` environment variable shall continue to be set in the spawned shell's environment per `ATTN-2.4`. For zmx-backed native panes, this shall be passed in the host-managed `zmx attach` process environment rather than relying on libghostty surface-spawn env.

**ZMX-6.3** If `GHOSTTY_RESOURCES_DIR` is set (per `CONFIG-2.1`) and the user's shell basename is `zsh`, the host-managed `zmx attach` environment shall set `ZDOTDIR=<ghostty-resources>/shell-integration/zsh` so the inner shell zmx spawns sources Ghostty's zsh integration directly. Without this env construction, precmd hooks do not run, no OSC 7 / OSC 133 sequences are emitted, and `PWD-x.x`, the queued-launch first-PWD trigger, and shell-integration-driven attention badges go silent.

**ZMX-6.4** When agent hooks are enabled for a zsh shell, the host-managed `zmx attach` environment shall set `GHOSTTY_ZSH_ZDOTDIR` to Graftty's agent-hook zsh init directory so Ghostty's zsh integration can restore that directory after loading. If hooks are disabled and no initial command is supplied, then `GHOSTTY_ZSH_ZDOTDIR` shall be omitted; a shell-owned initial command shall still load the init shim without enabling agent hooks.

**ZMX-6.5** Host-managed native panes shall synthesize terminal capability environment for the `zmx attach` child when launched from a macOS GUI process that lacks terminal env vars. If Ghostty terminfo is available next to `GHOSTTY_RESOURCES_DIR`, the env shall match Ghostty's local-shell defaults closely enough for color-aware tools such as Claude Code to enable color output.

**ZMX-6.6** When the host-managed `zmx attach` spawn invokes the user's shell, the spawn shall recover login-shell behavior. For non-bash shells (and bash with agent hooks disabled and no initial command), the argv shall omit the positional shell argument so zmx applies its documented default of spawning `$SHELL` as a login shell, with `env["SHELL"]` set to the resolved user-shell path. For bash with agent hooks enabled (per ZMX-6.7) or an initial command supplied, the spawn shall keep the positional pointing at the bash launcher script because login bash discards `--rcfile`. This restores `~/.zprofile` (via the ZMX-6.3 ZDOTDIR shim for zsh) processing — without it, `eval "$(brew shellenv)"` is skipped and `~/.zshrc` references to Homebrew-installed binaries (rbenv, nvm, etc.) resolve to "command not found", cascading into broken keybindings, missing colors, and shell-init errors.

**ZMX-6.7** When the user's shell is bash and agent hooks are enabled, the launcher script continues to invoke `bash --rcfile <shim>` (non-login, so `--rcfile` is honored), and the shim shall source the system + user profile chain (`/etc/profile`; first existing of `~/.bash_profile`, `~/.bash_login`, `~/.profile`) once per environment via an idempotency guard env variable (`__GRAFTTY_BASH_PROFILE_SOURCED`), before sourcing `~/.bashrc` and re-prepending the agent-hooks bin to PATH. This recovers login-time PATH setup (Homebrew shellenv, etc.) for bash users without losing the agent-hooks injection that depends on `--rcfile`.

**ZMX-6.8** When the host-managed `zmx attach` spawn invokes zsh as a login shell with agent hooks enabled, the application shall install a `_graftty_prepend_wrapper_path` precmd hook that strips any existing `$GRAFTTY_AGENT_HOOKS_BIN` occurrence from `$PATH` and re-prepends a fresh one before every prompt. The hook shall be registered first from the `.zshrc` shim (after sourcing `~/.zshrc`) and re-registered from the `.zlogin` shim (after sourcing `~/.zlogin`) using a strip-then-append pattern, so the hook appears exactly once in `precmd_functions` and runs after any hooks the user's shell init registered. Without this, sourcing the user's `~/.zlogin` (which conventionally loads tools like RVM that prepend gem/ruby paths to `$PATH` at source-time) pushes graftty's wrapper bin off position 1, allowing user-installed `claude` / `codex` binaries in `~/.local/bin` / `~/.bun/bin` / etc. to shadow the wrapper if any user-prepended directory ever contained those names. The before-every-prompt re-prepend also defends against any chpwd / precmd-driven PATH-management tool (asdf, mise, nvm-on-cd, etc.) the user's shell init registers — those would otherwise override a one-shot `.zshrc` prepend.

**ZMX-6.9** If agent hooks are enabled for a zsh shell and `GHOSTTY_RESOURCES_DIR` is unavailable, the host-managed `zmx attach` environment shall set `ZDOTDIR` directly to Graftty's agent-hook zsh init directory (with `GHOSTTY_ZSH_ZDOTDIR` omitted) so the ZMX-6.8 wrapper-bin PATH shim still runs without Ghostty's shell integration. Without this fallback, the spawn-time PATH prepend is the only defense and `/etc/zprofile`'s `path_helper` demotes the wrapper bin to the PATH tail in the login shell zmx spawns, so `claude` / `codex` resolve to the user's unwrapped installs.

**ZMX-6.10** When Graftty spawns an interactive terminal for Mac or GrafttyMobile, the application shall remove NO_COLOR inherited from the host process before starting the user's shell, while allowing the shell's startup files to set their own color preference.

**ZMX-6.11** When a fresh zsh session runs its initial command from the first prompt, the application shall mark the start of the command's output for the terminal, so that a later resize keeps the text already drawn, including when a background agent's terminal is first opened on Mac or mobile.

**ZMX-6.12** When the initial command of a fresh zsh session ends and Ghostty's shell integration is loaded, the application shall mark the command's end with its exit status and mark the prompt that follows for the terminal, so that the idle shell is not taken for a running command.

### ZMX-7.x — Session-Loss Recovery

**ZMX-7.1** When the application restores a worktree's split tree on launch (per `PERSIST-3.x` and `ZMX-4.2`), it shall, before creating each pane's surface, query the live zmx session set and clear the pane's rehydration label if the expected session name is absent. This ensures a freshly-created daemon is not mistaken for a surviving session during startup.

**ZMX-7.2** If `zmx list` fails for any reason at the cold-start query site (per `ZMX-7.1`), the application shall treat the result as "session not missing" and take no recovery action — preferring a missed recovery over a spurious rehydration clear.

**ZMX-7.3** When `close_surface_cb` fires for a pane whose process has exited, the application shall always route to the close-pane path (remove from the split tree, free the surface) regardless of the zmx session's liveness. If the process is still running, a Ghostty close key raised the callback, and `TERM-5.21` applies. The mid-flight "rebuild surface in place" recovery explored in an earlier design was withdrawn because the available signals (session-missing + no Graftty-initiated close) cannot distinguish a clean user `exit` from an external daemon kill, and the rebuild path regressed `TERM-5.3`. Recovery from daemon loss while Graftty is running is deferred until a zmx-side signal disambiguates the two cases.

**ZMX-7.4** At application launch, before any terminal surface is spawned, the application shall `unsetenv(...)` inherited process environment variables whose values would hijack downstream spawns into the parent shell's scope. The list shall include at minimum: `ZMX_SESSION`, `GIT_DIR`, and `GIT_WORK_TREE`.

**ZMX-7.5** When the application prepares a persisted running multi-pane worktree for restoration, it shall mark every leaf as rehydrated and its remembered primary leaf as the sole first-pane-eligible pane, independent of the retained focus, so later missing-session recovery can recreate missing shells without touching surviving sessions.

**ZMX-7.6** When a worktree needs rehydrated terminal surfaces, the Mac shall probe zmx once for the batch without blocking the main thread and recover only panes whose sessions are confirmed missing.

**ZMX-7.7** While a control request waits for the zmx session list, the host shall continue serving team inbox file I/O.

**ZMX-7.8** When a zmx daemon does not answer the list probe in time, the application shall keep its session among the live sessions, and shall treat a session as gone only when it is not listed or its socket refused the connection.

### ZMX-8.x — Manual Restart

**ZMX-8.1** The Settings → Advanced pane shall expose a "Restart ZMX…" button that, after user confirmation, tears down every running pane across every worktree — invoking the same `destroySurface` / `zmx kill --force` path as per-worktree Stop (`TERM-1.2` / `ZMX-4.3`) — and then marks each affected worktree `.closed` via `prepareForStop` (`STATE-2.11`), preserving each worktree's `splitTree`, `focusedPaneSlotID`, and `primaryPaneSlotID` so re-opening recreates the same layout and startup ownership at the same leaf IDs under freshly-spawned zmx daemons. The confirmation alert (`NSAlert` with `.warning` style) shall name the destructive consequence explicitly — how many sessions across how many worktrees will end, with a "Any unsaved work in those sessions will be lost" warning (pluralization per `ZmxRestartConfirmation.informativeText`) — and shall offer "Restart ZMX" and "Cancel" buttons with Cancel as the default dismissal. If no worktrees are running at click time, the alert shall state that the action will have no effect rather than silently no-op.

**ZMX-8.2** When repositories or worktrees change during Restart ZMX confirmation, the application shall stop only still-running worktrees with the original repository and worktree identities, using their current panes and skipping removed entries.

### ZMX-9.x — Resize Protocol

**ZMX-9.1** When the bundled `zmx attach` client receives a PTY resize event while idle, it shall forward the new grid without requiring a later keystroke or daemon output to wake its poll loop. This protects restored or lazily reattached panes: when Graftty resizes the outer PTY as a pane comes into view, the daemon's inner PTY must receive the new grid immediately so full-screen programs such as Claude Code, vim, and htop repaint at the visible pane size before user input.

**ZMX-9.2** When the bundled Graftty `zmx` client and daemon negotiate pixel-size support, the client shall send pixel metadata immediately before the unchanged legacy 4-byte row/column Resize message. When only the outer PTY's pixel dimensions change, the new pixels shall reach the daemon's inner PTY without requiring a grid change, while the vendoring compatibility gate shall continue to accept old-daemon/new-client and new-daemon/old-client attachments.

**ZMX-9.3** When native libghostty reports a resize, Graftty shall forward both the cell grid and pixel dimensions to the outer `zmx attach` PTY. When only the pixel dimensions change, Graftty shall not deduplicate the update, including across the trailing-edge resize coalescer.

**ZMX-9.4** When a `zmx attach` client attaches to an existing session whose winsize (cells and pixels) matches the outer PTY's, the daemon shall deliver no SIGWINCH to the session's foreground process: until that client sends a PixelSize message, the daemon's winsize writes shall preserve the session PTY's current pixel dimensions rather than substitute the client's unset zeros, so an unchanged-size re-attach is a kernel no-op and the shell does not repaint its prompt over the replayed screen.

**ZMX-9.5** When a snapshot-capable bundled `zmx` client attaches to a current daemon, the daemon shall send a `GHOSTSNP` binary snapshot before subsequent live PTY output. If stdout is a PTY, then the client shall disable output processing so the line discipline cannot rewrite snapshot bytes.

**ZMX-9.6** When a bundled `zmx` daemon retains a 10,000-row session and a client reattaches, the daemon shall replay each retained row exactly once and preserve both the oldest and newest rows.

**ZMX-9.7** When a terminal session is reattached, the application shall preserve soft wraps in replayed text so copied selections omit display-only line breaks while retaining explicit newlines.

**ZMX-9.8** When the legacy attach client decodes a snapshot, the application shall report its source grid before delivering replay bytes, preserve those bytes, and never substitute the outer PTY's requested grid.

**ZMX-9.9** When a bundled `zmx attach` client receives SIGTERM, SIGHUP, or SIGINT, it shall restore the outer terminal's termios and reset its modes, then terminate by that same signal, leaving the session running.

**ZMX-9.10** When a bundled `zmx attach` client reattaches to a session, it shall reset text attributes before clearing the screen and the replay shall restore the session's cursor style.

**ZMX-9.11** When a terminal attachment starts a new zmx session with a known controlling-client size, the application shall apply that size before executing zmx so the session's first terminal-size read sees the client's rows and columns.

**ZMX-9.12** When the CLI requests a new pane or worktree from a zmx terminal, the application shall carry the source pane's session identity through request encoding so startup can inherit its controlling client's dimensions.

**ZMX-9.13** When the headless host starts a new pane from a session with an attached display owner, the application shall give the new zmx shell that owner's grid before startup.

**ZMX-9.14** While the outer terminal reads slower than a session produces output, the bundled `zmx attach` client shall keep a bounded backlog, keep forwarding input, and deliver every output byte in order once the terminal catches up.

## DIST — Distribution

### DIST-1.x — Build Bundle

**DIST-1.1** The build script (`scripts/bundle.sh`) shall produce a self-contained `Graftty.app` bundle in `.build/` containing the SwiftUI application binary at `Contents/MacOS/Graftty`, the CLI helper at `Contents/Helpers/graftty`, and the bundled `zmx` binary at `Contents/Helpers/zmx`.

**DIST-1.2** While the `GRAFTTY_VERSION` and `GRAFTTY_BUILD_VERSION` environment variables are set, the build script shall write the release version into `CFBundleShortVersionString` and the numeric build version into `CFBundleVersion` in `Info.plist`.

**DIST-1.3** If the `GRAFTTY_VERSION` environment variable is not set, then the build script shall use `0.0.0-dev` as the default version.

**DIST-1.4** The build script shall codesign every Mach-O in the bundle in inner-to-outer order: `Contents/Helpers/zmx`, `Contents/Helpers/graftty`, `Contents/MacOS/Graftty`, then the bundle itself, and shall verify the resulting signature with `codesign --verify --strict`. The signing identity is chosen by the `CODESIGN_IDENTITY` environment variable (defaulting to `-` for ad-hoc); when set to a Developer ID Application identity, the script shall additionally enable hardened runtime (`--options runtime`), secure timestamping (`--timestamp`), and apply `scripts/entitlements/Graftty.entitlements` to the main executable.

**DIST-1.5** When a terminal child requests microphone access, the packaged macOS application shall declare why it uses the microphone and carry the audio-input entitlement so macOS can authorize the request for Graftty.

**DIST-1.6** When Graftty builds its terminal dependency, development, CI, and release builds shall build libghostty from the pinned Ghostty commit and the patch series in deps/ghostty, reuse a cached build only when every input matches its key, and report the first patch that no longer applies.

**DIST-1.7** When the shared wrapper, bundle script, or CI builds with a changed renderer or headers, the build shall apply a distinct Clang module signature to application and dependency targets.

**DIST-1.8** When the Mac terminal tests run with the committed dependency, the renderer shall support paging so native checkpoint and history tests execute.

**DIST-1.9** When the mobile terminal tests run with the committed dependency, the renderer shall support paging so native checkpoint and history tests execute.

**DIST-1.10** When Xcode Cloud clones the repository for GrafttyMobile, its post-clone script shall install Go if needed and prepare SwiftNIO SSH, libghostty, and Tailcat for iOS before Xcode resolves the package.

**DIST-1.11** When packaging the macOS app icon, the build shall supply PNG-backed small icon representations so macOS can display 16-point and 32-point icons without a gray frame around the artwork.

**DIST-1.12** When a same-repository pull request misses the native archive during a matching main build, CI shall wait on Linux for a bounded time, recheck the exact cache key before building, and run both native gates on a persistent miss.

**DIST-1.13** When reporting CI timings, the report shall count each run once, separate workflow variants and canceled runs, and distinguish queue, dependency, build and test time.

**DIST-1.14** When CI restores compiled dependencies without a verified archive, the native job shall check the build inputs and run the Ghostty and zmx gates before saving a verified archive.

**DIST-1.15** When a zmx compatibility test starts a daemon, the harness shall wait for the first attach to acknowledge readiness before listing the session.

### DIST-2.x — Release Automation

**DIST-2.1** When a git tag containing valid SemVer after its leading `v` is pushed to origin, the GitHub Actions workflow `.github/workflows/release.yml` shall build the app bundle in release configuration, verify codesigning, zip the bundle as `Graftty-<version>.zip`, rebuild libghostty and zmx from the tag's pins and patches rather than a cached build, ensure a GitHub release tagged `v<version>` has the zip and the native dependency build record `native-deps-record.json` attached, and, for stable versions, ensure the `btucker/homebrew-graftty` cask reflects the new version and sha256.

**DIST-2.2** If a pushed release tag does not contain valid SemVer after its leading `v`, then the release workflow shall fail before building.

**DIST-2.3** If a release for the pushed tag already exists, then the workflow shall re-upload the zip and build record with `--clobber` and continue to the cask update step for stable versions rather than failing.

**DIST-2.4** The release zip shall be produced with `ditto -c -k --keepParent` (not `zip`) so that codesign-relevant extended attributes survive — `zip` strips them and installs fail with opaque "damaged" errors after reboot.

### DIST-3.x — Homebrew Cask

**DIST-3.1** The Homebrew tap `btucker/homebrew-graftty` shall expose a cask `graftty` that downloads the release zip, installs `Graftty.app` to `/Applications`, and symlinks `Graftty.app/Contents/Helpers/graftty` onto the user's PATH as `graftty`.

**DIST-3.3** When the user runs `brew uninstall --cask --zap graftty`, the cask shall remove `~/Library/Application Support/Graftty`, `~/Library/Preferences/com.graftty.app.plist`, and `~/Library/Caches/com.graftty.app`.

**DIST-3.4** When a tagged release is built in CI, the release workflow shall sign the bundle with the `Developer ID Application: Quotably, LLC (67APXH3J92)` identity, submit it to `xcrun notarytool` using App Store Connect API key credentials, and on success staple the notarization ticket into the bundle with `xcrun stapler staple` before zipping for distribution.

### DIST-4.x — Linux host distribution

**DIST-4.1** When a Linux runner archive is built, the release scripts shall include the runner, a graftty-host compatibility launcher, the CLI, pinned zmx, resources, shared runtime libraries, and a root installer for its architecture.

**DIST-4.2** When a Linux archive is installed, the installer shall use the invoking user's directories and systemd service with explicit ports and KillMode=process so zmx sessions survive host restarts.

**DIST-4.3** When CI or a release builds Linux artifacts, the workflows shall build and verify x86_64 and aarch64 archives on Ubuntu 24.04 before release upload.

**DIST-4.4** If an installed Linux host does not become ready on the requested SSH port, then the installer shall stop the replacement and restore the previously running host before reporting failure.

**DIST-4.5** When a local Linux archive uses the shared SwiftPM build directory, the packaging script shall hold its lock until both executables and their resources have been copied into the archive staging directory.

**DIST-4.6** When Linux installers run concurrently for the same user, the installer shall serialize release and service changes through completion or rollback so a failed install cannot remove a successful replacement.

**DIST-4.7** If Linux zmx builds encounter a transient dependency download failure, then the release scripts shall retry at most three times, preserve exhausted failures, and stop immediately for compiler or test failures.

**DIST-4.8** When a Linux zmx build restores compiled artifacts, the release scripts shall execute the unit tests again, retain format validation and ReleaseSafe compilation, and isolate cache entries by architecture and build inputs.

**DIST-4.9** When the Linux smoke test installs Git inside the fresh container, the script shall run every apt-get command under a kill-backed timeout with apt retries and a per-connection timeout shorter than that bound, and shall print the apt output with the exit status on failure, so a mirror stall fails fast with a diagnostic instead of consuming the job timeout in silence.

**DIST-4.10** When building Linux zmx, the release scripts shall run its complete test suite in the same ReleaseSafe mode as the shipped executable, retaining runtime safety checks for large-history tests.

**DIST-4.11** When packaging graftty-runner from a Linux archive, the build script shall select the archive architecture and send only the archive, supervisor and image recipe to Docker, excluding checkout files and credentials.

**DIST-4.12** When graftty-runner starts with a persistent home volume, the image shall serve as a non-root user without systemd, support terminal input and output, and retain its identity and repositories after container replacement.

**DIST-4.13** When publishing graftty-runner, release automation shall preserve the full release version by mapping build metadata's plus sign to an underscore and shall assign latest only to stable releases.

**DIST-4.14** The Linux runner executable shall name itself graftty-runner in its usage text.

**DIST-4.15** When a Linux archive is installed over a graftty-host.service unit from before the runner rename, the installer shall move its options, drop-ins and autostart setting to graftty-runner.service and remove the legacy unit so only one service runs; if installation fails, the installer shall restore the legacy unit with its autostart and running state.

**DIST-4.16** If a Linux smoke test package download times out, then the script shall retry the download once and install from the cache only after a successful download.

**DIST-4.17** When the runner bootstrap script runs without a version, it shall install the latest published release for the host CPU after verifying its checksum, enable lingering, bind the runner to loopback, and print a one-time invite once the runner is online.

**DIST-4.18** If the runner bootstrap script cannot verify a published archive, or the archive cannot issue invites, then it shall stop before changing lingering or installing, and name the cause.

**DIST-4.19** If the runner bootstrap script cannot enable lingering for the user, then it shall stop before installing and print the administrator command that enables it.

**DIST-4.20** When the runner bootstrap script runs with --no-invite, it shall install the runner without issuing an invite and print the command that issues one, so unattended setup leaves no unused secret.

**DIST-4.21** If the runner bootstrap script runs as root, then it shall stop before downloading and name the command that runs it as the user who will own the runner.

**DIST-4.22** If the runner bootstrap script runs on a host where systemd is not the running init system, then it shall stop before downloading or changing lingering and name the Docker image alternative.

**DIST-4.23** If the runner does not come online before the invite timeout, then the runner bootstrap script shall stop within that timeout even when an invite request never returns, and print the last runner error with the command that issues an invite later.

**DIST-4.24** When a Linux installer unpacks a release, it shall reject absolute or parent paths, hardlinks, special files, setuid and setgid modes, and symlinks that resolve outside the unpack directory before running archive code.

**DIST-4.25** When a container runner checks for updates, it shall install only a newer checksum-verified stable Linux bundle while idle and roll back if the replacement fails readiness checks.

**DIST-4.26** When an idle container runner checks for updates manually or on its automatic schedule, it shall update an existing native Claude Code installation on its configured channel even when Graftty is current, respect update opt-outs, and leave custom installations alone.

**DIST-4.27** When publishing graftty-runner, the image shall keep system packages, bundled libraries and Graftty's executables in separate layers and reuse unchanged layers from the previous release, refreshing system packages at least once per calendar week in which a release is published.

## WEB — Web Access

### WEB-1.x — Binding

**WEB-1.1** When private Web Access is enabled, the application shall bind its private HTTPS server to each Tailscale IPv4 and IPv6 address reported by the Tailscale LocalAPI, on the user-configured port (default 8799). The private listener shall not bind to `127.0.0.1`.

**WEB-1.2** The application shall not bind to `0.0.0.0`.

**WEB-1.3** If no Tailscale addresses are available, the application shall not bind the server and shall surface a "Tailscale unavailable" status in the Settings pane.

**WEB-1.4** The feature shall be off by default.

**WEB-1.5** If the user-configured port is outside the 0–65535 range NIO will accept (e.g., the Settings TextField lets the user type any integer, including "99999" or a negative number), the application shall surface a readable "Port must be 0–65535 (got N)" error in the Settings status row rather than attempting to bind and surfacing an opaque `NIOBindError`, and shall not start the server until the value is corrected.

**WEB-1.6** When resolving the Tailscale LocalAPI, the application shall try Unix domain socket endpoints first (OSS / sandboxed App Store installs) and, if none are reachable, shall fall back to the macsys DMG's TCP endpoint by reading the port from `/Library/Tailscale/ipnport` (file or symlink) and the auth token from `/Library/Tailscale/sameuserproof-<port>`.

**WEB-1.7** Every UI surface that renders a TCP port — the Settings pane's Port input `TextField`, the status row, any future port label — shall suppress the locale grouping separator (e.g., `Listening on 100.64.0.5:49161`, never `49,161`; Port field value `8799`, never `8,799`). Input and display formatters go through `WebPortFormat.noGrouping` (an `IntegerFormatStyle<Int>` with `.grouping(.never)`) so every surface is identical.

**WEB-1.8** The diagnostic "Listening on …" row in the Settings pane shall bracket IPv6 hosts per RFC 3986 authority syntax (e.g., `[fd7a:115c::5]:8799`). Copyable URLs (Settings Base URL, sidebar "Copy web URL") no longer contain IP literals — they use the MagicDNS FQDN (WEB-8.1) — so this bracketing rule applies only to the diagnostic list. `WebURLComposer.authority(host:port:)` owns the bracket logic.

**WEB-1.9** When `WebURLComposer.url(session:host:port:)` percent-encodes the session name for interpolation into the URL path, it shall use `CharacterSet.urlPathAllowed` rather than `urlQueryAllowed`. The latter leaves reserved path/query/fragment separators (`?`, `#`) unescaped, so a session name containing `?` would cause the browser to parse the URL as path-and-query and the client router would see only the prefix. Graftty's own session names per `ZMX-2.1` never include such characters, but socket clients producing custom session names would otherwise silently break.

**WEB-1.10** The Settings pane status row ("Listening on …") shall render each listening address with its port individually (via `WebURLComposer.authority(host:port:)`), bracketing IPv6 hosts. Example: `Listening on [fd7a:115c::5]:49161, 100.64.0.5:49161`. (127.0.0.1 is no longer bound per WEB-1.1.)

**WEB-1.11** When the server fails to bind because the configured port is already in use (EADDRINUSE), the application shall surface the status as `.portUnavailable` — rendered as "Port in use" in the Settings pane — rather than the raw NIO error string (`"bind(descriptor:ptr:bytes:): Address already in use) (errno: 48)"`). Recognition is locale-stable: classify by the bridged `NSPOSIXErrorDomain` + `EADDRINUSE` errno code, with the NIO string-match kept as a secondary path. Both `WebServer.start` and `WebServerController` use a single shared `WebServer.isAddressInUse(_:)` classifier so they cannot drift on recognising the same error.

**WEB-1.12** While the server is listening, the Settings pane shall render a **Base URL** row distinct from the diagnostic "Listening on" row. The Base URL is the HTTPS URL composed from the machine's MagicDNS FQDN (WEB-8.1) and the listening port — the URL a user copies to open the web client. It renders as a clickable `Link` opening the default browser, plus a copy button (`doc.on.doc`, accessible label "Copy URL") that writes to `NSPasteboard.general`. The "Listening on" row below is informational (which sockets are actually up) and must not be conflated with the Base URL. Plain selectable text is not sufficient for the Base URL — users were expected to triple-click, copy, then switch apps and paste (four steps for one ask).

**WEB-1.14** While web access is enabled and the latest server bring-up attempt failed with a transient dependency error (Tailscale daemon unreachable or not answering status, MagicDNS name not yet published, or certificate not yet mintable), the application shall automatically retry bring-up with capped exponential backoff until it succeeds or web access is disabled.

**WEB-1.15** While web access is enabled, the application shall query the Tailscale daemon off the main actor, so constructing the web server controller or applying a Web Access settings change returns without waiting for the daemon to respond.

**WEB-1.16** When a LocalAPI request is cancelled, the application shall close its transport and finish with cancellation without waiting for the daemon's status, whois, or certificate receive timeout, while keeping socket I/O off the main actor and cooperative executor.

**WEB-1.17** When a Tailscale status query fails with an unreachable socket, malformed response or invalid JSON, or HTTP 5xx, the application shall classify that attempt as transient; other HTTP errors and unrelated errors shall remain terminal.

**WEB-1.18** When Web Access starts or stops a listener, the application shall await NIO lifecycle completion without blocking the main actor, close every partial bind on failure or cancellation, and allow the released port to be bound again.

**WEB-1.19** When Web Access is disabled or reconfigured during bring-up or shutdown, the application shall cancel obsolete work, await its listener cleanup before replacement startup, and publish only the latest settings generation.

**WEB-1.20** If a LocalAPI transport fails before its channel is initialized, then the application shall complete the request with a recoverable socket error and release all request resources.

**WEB-1.21** While a LocalAPI request is pending, the application shall bound sending to two seconds and receive inactivity to two seconds for status and whois or ninety seconds for certificates, refreshing the receive deadline as bytes arrive.

**WEB-1.22** When a LocalAPI request write completes, the application shall start the endpoint receive deadline on its event loop before resuming the caller's task, so executor delays cannot shorten certificate provisioning time.

### WEB-2.x — Authorization

**WEB-2.1** While serving private Web Access, the application shall resolve each incoming peer IP via Tailscale LocalAPI `whois` before serving any content at any path.

**WEB-2.2** While serving private Web Access, the application shall accept a connection only when the resolved `UserProfile.LoginName` equals the current Mac's Tailscale `LoginName`.

**WEB-2.3** When `whois` fails or the resolved LoginName differs, the application shall respond with HTTP `403 Forbidden`.

**WEB-2.4** When Tailscale is not running, the application shall refuse all incoming connections (the server is not bound; connections are refused at TCP).

**WEB-2.5** _(Removed; superseded by WEB-1.1.)_ The prior loopback-bypass carve-out existed because `WEB-1.1` bound `127.0.0.1`; with that bind gone, local connections now arrive as Tailscale peers via the MagicDNS hostname (WEB-8.1) and are accepted under the normal `WEB-2.2` same-user check.

**WEB-2.6** When a client sends a POST request, the application shall require the configured Host and HTTPS Origin, same-origin fetch metadata, the Graftty request header, and an application/json content type before invoking a route.

**WEB-2.7** When the application sends an HTTP response, it shall set a Content-Security-Policy, deny framing, and disable MIME sniffing. Non-static responses shall use Cache-Control: no-store.

**WEB-2.8** While the web server is listening, the application shall cap total connections and pending connections per peer IP, and shall close pending connections that exceed the idle timeout or deadline.

**WEB-2.9** When the head of a request arrives, the application shall authorize its peer, shall stop reading a body larger than 64 KiB until the peer is allowed, and shall let an allowed peer that keeps sending finish after the deadline for pending connections.

**WEB-2.10** When the Mac preauthorizes a browser, the application shall throttle redemption attempts, accept the code once for eight hours from issue, and expire access at that same deadline or on revocation or stop.

**WEB-2.11** While a temporary gateway is listening, the application shall bind only loopback TLS, use the selected external HTTPS authority, and require browser approval before any host data, command or socket credential.

**WEB-2.12** When a private Web Access connection comes from the Mac itself, the application shall require both Tailscale owner authorization and a separate Mac browser approval.

**WEB-2.13** When browser approval expires or is revoked, the application shall close its WebSockets and refuse the old credentials.

**WEB-2.14** When private Web Access stops or is reconfigured, the application shall revoke local approval and retire the temporary listener.

**WEB-2.15** While authenticated WebSockets are connected, the Mac shall show private or temporary Web activity in the window header until the last corresponding socket closes.

### WEB-3.x — Protocol

**WEB-3.1** The application shall serve a single static page at `/` (and `/index.html`) that bootstraps the bundled web client.

**WEB-3.2** When a client requests a path outside the API and bundled asset routes, the application shall serve `index.html` with `Content-Type: text/html; charset=utf-8` so the web client can resolve routes such as `/session/<name>`.

**WEB-3.3** When a private client requests a WebSocket upgrade to /ws, the application shall require the configured Host and HTTPS Origin, a valid WebSocket credential, Tailscale peer authorization, and a registered pane before starting its terminal attachment.

**WEB-3.4** WebSocket binary frames shall carry raw PTY bytes in both directions.

**WEB-3.5** WebSocket text frames shall carry JSON control envelopes. Legacy `{"type":"resize","cols":<uint16>,"rows":<uint16>}` frames may update the PTY only for a socket that is already the confirmed display owner; ownership-aware clients shall use `hello`, `ownership`, `grid`, `takeControl`, and `ownerResize` envelopes from `WebControlEnvelope`, and a visible interactive `hello` shall acquire leadership on opening a worktree with no explicit controller. Clients may send `takeControl` from an explicit Take Control button or from an intentional terminal-input event, but preview attachments, focus, and resize events shall not claim ownership.

**WEB-3.6** When the application responds to an HTTP request with `Connection: close`, it shall transmit exactly the number of body bytes declared in its `Content-Length` header to the client before closing the TCP connection, so clients never observe a truncated response (`ERR_CONTENT_LENGTH_MISMATCH`). This requirement applies even on links (e.g., Tailscale `utun`, MTU ~1280) whose kernel TCP send buffer cannot absorb the full response in a single non-blocking write.

**WEB-3.7** The web/iOS bridge shall propagate ownership mutations that originate from any transport — including the Mac host mutating the shared SessionDisplayOwnershipStore directly — to every connected WebSocket client, so a follower learns when the Mac takes or releases the display.

**WEB-3.8** While a client uses the browser WebSocket transport, the application shall assign it the web display client kind regardless of client declarations.

### WEB-4.x — Lifecycle

**WEB-4.1** When the user enables web access in Settings, the application shall probe Tailscale, bind, and transition status to `.listening(...)` or an error status.

**WEB-4.2** When the user disables web access, the application shall close all listening sockets and terminate all in-flight `zmx attach` children spawned for the web.

**WEB-4.3** When the application quits, the application shall await Web Access listener and session teardown before completing normal termination, while keeping the main actor responsive.

**WEB-4.4** When a WebSocket connects, the application shall spawn one child `zmx attach --replay-grid <session>` whose PTY it owns, using the session naming and ZMX_DIR rules.

**WEB-4.5** When a WebSocket closes, the application shall send SIGTERM to the associated `zmx attach` child, leaving the zmx daemon alive.

**WEB-4.6** When the application forks a `zmx attach` child for a web WebSocket, the child shall close every inherited file descriptor above 2 before `execve`. Rationale: without this, parent-opened sockets (notably the `WebServer` listen socket) without `FD_CLOEXEC` leak into the zmx child and survive the parent. After Graftty quits, the listen port stays bound to an orphan zmx process and the next Graftty launch cannot rebind.

**WEB-4.7** When the application transitions the forked child into `zmx attach`, the final `execve` shall be performed via `posix_spawn` with `POSIX_SPAWN_SETEXEC | POSIX_SPAWN_SETSIGMASK` and an empty initial signal mask. `fork(2)` preserves the parent's sigmask and plain `execve(2)` carries it across — and the Swift runtime (GCD/Dispatch) blocks a family of signals on its service threads, so a child inheriting that mask starts with SIGWINCH blocked. `zmx attach` installs a SIGWINCH handler to forward PTY resize events to the daemon; if SIGWINCH is blocked the handler never fires, the kernel sets the signal pending, and WebSocket-sent resize events silently vanish until an unrelated signal or explicit unblock drains them. The spawn-level mask reset is the kernel-boundary fix that guarantees the exec'd image starts with every signal unblocked.

**WEB-4.10** When the WebSocket bridge spawns a `zmx attach` child to back a mobile-client session, the application shall propagate the same shell-integration env (`TERM`, `COLORTERM`, `TERM_PROGRAM`, `TERMINFO` when ghostty-terminfo is available, and `ZDOTDIR` pointing at Ghostty's zsh shell-integration when the user's shell is zsh) that host-managed native panes use (per `ZMX-6.3` / `ZMX-6.5`). Without this, the WS attach can win the create-session race against the Mac surface's attach (which is slow because it follows `git worktree add` + discovery) and spawn the daemon's user shell with no shell integration — silencing the first-PWD trigger (so the host pane never types the queued launch command) and leaving the shell without truecolor.

**WEB-4.11** If a WebSocket terminal client cannot drain output, then the application shall bound queued output to 8 MiB of payload and 1024 frames per connection, including work awaiting its event loop, and disconnect that client on overflow without silently dropping terminal bytes on an open connection.

**WEB-4.12** If a web client attaches to a pane whose worktree has gone stale, then the application shall start its zmx attach child without the missing worktree directory as its working directory.

**WEB-4.13** When a web client attaches to a pane, the application shall start its zmx attach child in the current directory of the running worktree that owns the pane, including after its repository is relocated, and in no worktree directory for a pane whose worktree is not running.

**WEB-4.14** When queued WebSocket writes complete, the application shall release their byte and frame reservations and preserve every payload byte, frame order, and opcode across subsequent batches.

### WEB-5.x — Client

**WEB-5.1** The bundled client shall render a single terminal (ghostty-web, a WASM build of libghostty — the same VT parser as the native app pane) that attaches to the session indicated by the `/session/<name>` URL path. If a client arrives at the root path `/` with a `?session=<name>` query parameter, the client shall redirect to `/session/<name>` (backward compatibility). Sharing a parser with the native pane is what keeps escape-sequence behavior (cursor movement, SGR state, OSC 8 hyperlinks, scrollback) identical across clients.

**WEB-5.2** The client shall send terminal data events as binary WebSocket frames.

**WEB-5.3** The client shall enter owner-aware WebSocket sessions by sending a `hello` control frame on open with a fresh display client ID, kind `.web`, role `.interactive`, visibility, and the current terminal grid. Terminal resize events shall be sent as `ownerResize(clientID, epoch, cols, rows)` only after an ownership snapshot confirms this client as display owner; follower resizes shall update local presentation without resizing the remote PTY.

**WEB-5.4** When a client requests `GET /sessions`, the application shall respond with a JSON array of the currently-running sessions, one entry per live pane across all running worktrees, with fields `name` (the zmx session name derived per `ZMX-2.1`), `worktreePath`, `repoDisplayName`, and `worktreeDisplayName`. The bundled client's root page (`/`) shall fetch this endpoint and render a clickable picker grouped by `repoDisplayName`, so a user who visits the server's root URL without a session query gets a functional entry point rather than a bare "no session" placeholder. Private access requires Tailscale owner authorization. The temporary gateway requires WEB-2.11.

**WEB-5.5** The client shall size the terminal grid to fill the host element using the renderer's font metrics (`cols = floor(host.clientWidth / metrics.width)`, `rows = floor(host.clientHeight / metrics.height)`) and shall not reserve any horizontal pixels for a native scrollbar, so the canvas occupies the full viewport width and the PTY column count matches the visible grid. Rationale: ghostty-web's bundled `FitAddon` unconditionally subtracts 15 px from available width for a DOM scrollbar (`proposeDimensions()` in `ghostty-web.js`), but Ghostty renders its scrollback scrollbar as a canvas overlay — using `FitAddon` leaves a ~15 px gap on the right edge and narrows wrapping (e.g., 148 cols instead of 150 on a 1200 px viewport with 8 px cells).

**WEB-5.6** When the client's WebSocket closes while the page is mounted and no explicit session-ended message has arrived, the client shall automatically attempt to reconnect to the same `/ws?session=<name>` URL with exponential backoff starting at 500 ms and capped at 8 s, with ±25 % jitter per attempt, keeping the `Terminal` instance and its scrollback alive across reconnects; on `visibilitychange` to `visible`, if the socket is not `OPEN` the client shall reset backoff and reconnect immediately rather than wait out any pending timeout. On each successful `open`, the client shall send a fresh `hello` control frame with its current grid. If the ownership snapshot confirms that client as display owner after reconnect, it shall then publish the current grid with `ownerResize`; reconnecting as a follower shall not resize the remote PTY. Rationale: without this, every transient drop required a full page refresh — a refresh loses the URL-bound session-picker state and visually blanks the terminal for the ~300 ms of wasm re-init. The daemon session surviving per `WEB-4.5` makes reconnection a safe retry rather than a "recreate from scratch" cost.

**WEB-5.7** On mobile browsers the client shall (a) translate a single-finger vertical drag on the terminal host into `term.scrollLines(-deltaLines)` so scrollback is reachable without a hardware wheel (ghostty-web's built-in scrolling is wheel-only and mobile browsers do not synthesize wheel events from single-finger drag); and (b) size the terminal host to `window.visualViewport.{width,height}` (fallback `window.innerWidth/Height`), updating on `visualViewport` `resize` and `scroll` events, so when the software keyboard opens the host shrinks to the remaining visible area and the existing ResizeObserver refits `(cols, rows)` — keeping the cursor row above the keyboard rather than occluded beneath it. Taps shorter than one character-cell of movement shall still reach the terminal's own focus handler (which shows the mobile keyboard); multi-touch gestures (pinch, two-finger pan) shall pass through untouched. The terminal host shall declare `touch-action: none` and `overscroll-behavior: none` so the browser doesn't interpret the drag as page-scroll/pan/zoom or rubber-band the viewport before our handler sees the event.

**WEB-5.8** While the user is viewing scrollback on the normal screen (i.e., `term.viewportY > 0`), incoming PTY output shall not move the viewport: the client shall capture `viewportY` and scrollback length immediately before each `term.write()` call and, after the write, re-apply `viewportY` shifted by the number of lines that scrolled into scrollback so the viewport stays pinned to the same absolute content rather than the same offset-from-bottom. While the alternate screen is active on either side of the write, the viewport shall be left at the library-default bottom position. Rationale: ghostty-web's `Terminal.writeInternal` unconditionally calls `scrollToBottom()` whenever `viewportY !== 0` at write time, so without this wrapper the viewport snaps to the newest output on every WebSocket data frame — making wheel/touch scrollback unusable on any session that is actively producing output. Pinning to absolute content (not offset) is what lets the user read older lines while the shell continues to print.

**WEB-5.9** The client shall ignore an ownership snapshot whose epoch is older than the latest applied snapshot, so a reordered broadcast cannot revert the owner/grid the client already advanced past.

**WEB-5.10** The client shall ignore a same-epoch ownership snapshot whose revision is lower than the latest applied, so a reordered same-epoch owner resize cannot roll the owner/grid back to a stale state. A same-epoch snapshot with an equal or higher revision is still applied.

**WEB-5.11** While the terminal initializes, the web client shall buffer incoming PTY output from the current socket within a fixed limit and replay it in order when the terminal is ready.

**WEB-5.12** When a WebSocket reconnects, the web client shall accept ownership snapshots relative to the new connection.

**WEB-5.13** When input arrives before the first ownership snapshot, the web client shall queue the input and await the snapshot before requesting a takeover, then allow a new attempt after a competing ownership change.

**WEB-5.14** When the server reports that a session ended, the web client shall retain the ended status and stop reconnecting to that session.

**WEB-5.15** When the web client opens a terminal, the application shall give it a Ghostty instance of its own, so that text from a terminal that closed earlier cannot appear in its unwritten cells.

**WEB-5.16** While a web terminal is open, the application shall draw its text at the screen's current pixel density with cells a whole number of screen pixels in size, including after the window moves to another display or the page zooms.

**WEB-5.17** While a web terminal's scrollbar shows or fades, the application shall draw it over the text and shall leave every column readable once it is gone.

### WEB-6.x — Security and non-goals

**WEB-6.1** The web server shall bind HTTPS only, using a cert+key pair fetched from Tailscale LocalAPI for the machine's MagicDNS name (WEB-8.2). The application shall not bind any HTTP listener; clients with old `http://` bookmarks will fail to connect until they update the URL.

**WEB-6.2** The web client shall not forward terminal mouse events or OSC 52 clipboard sync.

**WEB-6.3** When the bundled web client requests a WebSocket credential, the application shall issue it only to an authorized peer with any required browser approval using the configured host and the Graftty request header, and shall send the credential with Cache-Control: no-store.

### WEB-7.x — Adding worktrees from the web client

**WEB-7.1** When a client requests `GET /repos`, the application shall respond with a JSON array of the currently-tracked repositories (one entry per top-level `RepoEntry` in `AppState.repos`) with fields `path` (opaque absolute path round-tripped on `POST /worktrees`), `displayName` (matching the native sidebar's top-level label), and optional `defaultBranchStatus` (`branchName`, `remoteRef`, `behindCount`) when the default checkout is behind its origin default branch. Private access requires Tailscale owner authorization. The temporary gateway requires WEB-2.11.

**WEB-7.2** When a client sends `POST /worktrees` with a JSON body `{repoPath, worktreeName, branchName}`, the application shall create a new worktree under `<repoPath>/.worktrees/<worktreeName>` on a fresh branch named `<branchName>`, starting from the repo's resolved default branch (same `GitOriginDefaultBranch` resolution the native sheet uses); discover the new worktree into `AppState.repos` so it appears in the sidebar immediately; spawn its first ghostty surface via the same `TerminalManager.createSurfaces` path the native sheet uses; and respond with `200` and `{sessionName, worktreePath}`. The `sessionName` is the `ZMX-2.1`-derived name of the first leaf, suitable for use as `/session/<sessionName>`.

**WEB-7.3** The application shall reject `POST /worktrees` requests with invalid JSON, missing fields, a whitespace-only `branchName` for a named or existing-branch worktree with `400 Bad Request` and a JSON `{error: "<message>"}` body. `GET /worktrees` and other verbs shall return `405 Method Not Allowed`. Request bodies exceeding 64 KiB, or the size of the largest allowed attachments for `POST /worktrees`, shall return `413 Payload Too Large` before any creator is invoked.

**WEB-7.4** When `git worktree add` fails (branch already exists, path already in use, fatal ref-format rejection, etc.), the application shall respond `409 Conflict` with the captured stderr as `{error: "<stderr>"}`. When post-git discovery or surface creation fails, the application shall respond `500 Internal Server Error` with the underlying message. The web-created worktree shall not leave the Mac's `AppState` holding a half-materialized entry: either the entry appears in `.running` state with a surface, or not at all.

**WEB-7.5** The native Mac window's `selectedWorktreePath` shall not change as a side effect of a web-initiated `POST /worktrees`. Rationale: remote-creating a worktree from an iPad should not yank the local user's Mac window focus away from whatever they are currently doing. The new worktree still appears in the sidebar (via `WEB-7.2`'s discovery step) and a running pane is visible there.

**WEB-7.6** The bundled web client shall expose an "Add worktree" entry point on its root page that routes to `/new`. `/new` shall render a form containing (a) a project picker populated from `GET /repos` (hidden when only one repo is tracked), (b) a worktree-name field that may be left blank for the host to fill in, (c) a branch-name field defaulting to mirror the worktree-name field until the user types a differing branch name. Both name fields shall sanitize input live to the same allowed set as the native sheet (`A-Z a-z 0-9 . _ - /`, consecutive disallowed chars collapsing to a single `-`) and shall trim whitespace plus leading/trailing `-` / `.` at submit time. When creation succeeds with an initial prompt, the client shall return to the list or, at desktop width, leave the previous pane open. When creation succeeds without a prompt, the client shall navigate to `/session/<sessionName>`. If creation fails, then the client shall display the server error inline.

**WEB-7.7** When `AppState.repos` is empty (no repositories tracked yet), the `/new` route shall render an empty-state message directing the user to open a repository in the native Graftty app first, with a back-link to `/`. The web client shall not implement repository-adding (the Mac-side file dialog + security-scoped bookmark mint has no web equivalent in Phase 2).

**WEB-7.8** When a client sends `POST /worktrees/delete` with `{ "worktreePath": "<abs>", "force": <bool> }`, the application shall route the request through `DeleteWorktreeFlow.delete` and respond `200 { "dismissed": <bool> }` on success. `dismissed` shall be `true` when the flow took the GIT-3.6 / GIT-4.13 prune-on-vanished branch and `false` when `git worktree remove` succeeded. The `/worktrees/delete` endpoint accepts `POST` only; other verbs return `405 Method Not Allowed`.

**WEB-7.9** If the server-side delete flow encounters a git failure that `--force` could resolve, then the application shall respond `409 Conflict` with `{ "error": "<stderr>", "forceAllowed": true, "shortStatus": "<git status --short output>" }`. When `--force` has already been attempted, or the failure class is one `--force` cannot help (e.g. main-checkout rejection), the response shall be `409 Conflict` with `forceAllowed: false` and no `shortStatus` field.

**WEB-7.10** If the server's `worktreeRemover` closure is not injected, then `POST /worktrees/delete` shall respond `503 Service Unavailable` with `{ "error": "worktree deletion not available" }`. This matches the create endpoint's pre-injection contract (WEB-7.4 sibling) so a mobile or web client can distinguish "not supported yet" from "wrong URL".

**WEB-7.11** While `/new` is creating a new branch and the selected repository's default checkout is behind its origin default branch, the web client shall offer to pull the default checkout and hold back `POST /worktrees`; accepting the offer shall call `POST /repos/default-branch/pull` with `{repoPath}` and shall leave worktree creation pending until the user submits again after the pull succeeds.

**WEB-7.12** When a client sends `POST /repos/default-branch/pull` with `{repoPath}`, the application shall run the injected default-branch puller for that repository and respond `200` with `{ok: true}` on success, `409` with `{error}` when git rejects the pull, and `503` when the puller is not wired.

**WEB-7.13** When a worktree create, delete or default-branch pull finishes, the application shall report it to web and paired-device clients from one shared result, mapping each failure to that transport's existing status, code and message.

**WEB-7.14** When a web or paired-device client pulls a repository's default branch, the application shall fast-forward the main checkout and then refresh its divergence stats.

**WEB-7.15** When a REST worktree create, delete or default-branch pull finishes, the application shall answer success with 200 and its JSON result, invalid input with 400, an unknown worktree with 404, a Git refusal or conflict with 409, and any other failure with 500, each failure carrying a JSON error message and a delete 409 also carrying whether a forced retry is allowed.

**WEB-7.16** If a web or paired-device client asks to delete a worktree whose creation or removal is still in progress, then the application shall refuse it as a failure that a forced retry cannot resolve, without running Git or changing the worktree's row.

**WEB-7.17** When the Add worktree form is displayed, the application shall select the default agent, allow another provider and an optional multiline task description, and submit both without treating Return in the description as creation.

**WEB-7.18** When `POST /worktrees` leaves the worktree name blank, the application shall accept the request, and shall accept a blank branch with it unless the request is for an existing branch.

**WEB-7.19** When a browser asks for a worktree without a name, the application shall name it and its new branch from the task on the host, avoid names the repository already uses, and let the agent replace the name with its first drawing.

**WEB-7.20** When the web client opens the Add Worktree form, the application shall put the keyboard in the task, fold the project, names and branch under Worktree options with a summary, and create the worktree on Command-Return.

**WEB-7.21** When a person chooses an existing branch in the web client, the application shall list the repository's branches with a filter, refuse those that a worktree already has open, and name the worktree after the branch unless the person has typed a name.

**WEB-7.22** When a person adds a worktree in the web client, the application shall name the host's default agent, offer the models the host reports for the chosen agent, and offer a shell with no agent.

**WEB-7.23** While the Add Worktree form is open at desktop width, the web client shall show it as a sheet over the workspace, which stays open and takes no input, and shall give the keyboard back to its terminal when the form closes.

### WEB-8.x — Web TLS (HTTPS)

**WEB-8.1** When binding the HTTPS server, the application shall read `Self.DNSName` from Tailscale LocalAPI `/status`, strip the trailing dot, and use the resulting FQDN as the TLS SNI name and as the hostname in every composed Base URL / session URL. If `DNSName` is absent or empty, the application shall enter `.magicDNSDisabled` status and not bind. Settings shall render a "MagicDNS must be enabled on your tailnet" message plus a link to `https://login.tailscale.com/admin/dns`.

**WEB-8.2** The application shall fetch the TLS cert+key pair for the MagicDNS FQDN from Tailscale LocalAPI `/localapi/v0/cert/<fqdn>?type=pair`. If the response is classified (HTTP status ≥ 400 + body mentioning "HTTPS" and "enable") as "HTTPS disabled for this tailnet", the application shall enter `.httpsCertsNotEnabled` status and render an admin-console link without attempting to bind. Any other fetch failure shall enter `.certFetchFailed(<message>)` status.

**WEB-8.3** While the server is listening, the application shall re-fetch the cert every 24 hours. If the returned PEM bytes differ from the currently-serving material, the application shall construct a new `NIOSSLContext` and atomically swap the reference read by the per-channel `ChannelInitializer` via `WebTLSContextProvider.swap(_:)`. The application shall not close the listening socket and shall not disturb in-flight connections — existing WebSocket streams keep their prior context for their lifetime.

**WEB-8.4** For `.magicDNSDisabled` and `.httpsCertsNotEnabled`, the Settings pane shall render a human-readable explanation plus a SwiftUI `Link` to the relevant Tailscale admin page (`https://login.tailscale.com/admin/dns`). For `.certFetchFailed`, it shall render the underlying message plus a note that Graftty retries automatically.

**WEB-8.5** While reading a `/localapi/v0/cert/<fqdn>` response, the application shall use a recv timeout sized for first-time Let's Encrypt minting (≥60s), distinct from the 2s timeout used for `whois`/`status`, so a slow ACME exchange does not surface as `.certFetchFailed("malformedResponse")`.

**WEB-8.6** While the cert pair fetch is in flight on "Enable web access", the application shall hold a `.provisioningCert` status, render a `ProgressView` plus "Provisioning certificate from Tailscale…" message in the Settings pane, and shall not block the MainActor for the duration of the fetch. On completion the status shall transition to `.listening` (success), `.httpsCertsNotEnabled` (tailnet-disabled), or `.certFetchFailed(<message>)` (any other error) without leaving the pane stuck on `.provisioningCert`.

### WEB-9.x

**WEB-9.1** While the web viewport is at desktop width, the application shall present a persistent worktree sidebar alongside the pane content.

**WEB-9.2** When rendering a worktree pane tree, the application shall lay panes out in nested proportional splits mirroring the host split ratios.

**WEB-9.3** While showing a pane overview, the application shall render each pane as a live read-only terminal preview.

**WEB-9.4** When a worktree has exactly one pane, the application shall open that pane fullscreen instead of showing an overview.

**WEB-9.5** When role is preview, the client shall send hello with role:preview and shall not send takeControl or ownerResize frames, even after receiving an ownership snapshot naming another owner.

**WEB-9.6** When listing worktrees, the application shall group panes under their worktree rather than listing each pane separately.

**WEB-9.7** While at desktop width, the application shall render the selected worktree panes as fully interactive terminals with click-to-focus keyboard routing, showing its agents on the stage with shells in a terminal drawer when the worktree has agents, and the host split layout otherwise.

**WEB-9.8** While at compact width, the application shall navigate worktree list to overview to fullscreen as a push flow.

**WEB-9.9** When Web Access receives GET /ghostty-keybindings, the server shall return a JSON object whose bindings map Ghostty action raw names to the host-resolved ShortcutChord values so remote clients can install the same app-level command shortcuts as the host.

**WEB-9.10** While no ghostty-keybindings provider is wired (e.g. the host app is still starting up), GET /ghostty-keybindings shall return 503 rather than an empty 200 map, so remote clients fall back to their bundled defaults instead of caching an empty binding set as host-resolved.

**WEB-9.11** When a pane slot changes sessions, the web client shall mount fresh tile state for the new session.

**WEB-9.12** When a client sends Accept-Encoding: gzip, writeHTTPResponse shall compress eligible text and JSON responses with Content-Encoding: gzip and preserve ETag and 304 Not Modified semantics.

### WEB-10.x

**WEB-10.1** When a browser sends a host command that manages devices, transfers files between hosts, or administers the host, the application shall refuse it with 403 without running it.

**WEB-10.2** When a browser posts a worktree command to /host/worktree-management, the application shall run it through the paired-device worktree handler and return that handler's response.

**WEB-10.3** When a browser posts a pane command to /host/pane-control, the application shall run it through the paired-device pane handler and return that handler's response.

**WEB-10.4** When a browser opens agent chat, the application shall carry chat messages as WebSocket text frames using the same messages, limits and ordering as a paired device.

**WEB-10.5** While an agent has an unanswered question, the web client shall list its worktree first under Needs you with the question, its background and its choices, and shall send a chosen or typed answer to the pane that asked.

**WEB-10.6** While an agent waits for an approval or an answer in web chat, the application shall offer only the decisions the host accepts, and shall offer to open the terminal for a request it cannot answer.

**WEB-10.7** While an agent is working, the web chat composer shall send a message into the current turn by default, offer to queue it with a button or Option-Return, and offer to stop the turn with a button or Escape.

**WEB-10.8** When a person opens a worktree's menu in the web client, the application shall offer to rename it and, for a linked worktree, to pin, block, archive and delete it, using the same host commands as a paired device.

**WEB-10.9** While listing a repository's worktrees, the web client shall group them as Pinned, Working, Recent, Blocked and Archive with the Mac sidebar's rules, omit empty groups, and collapse Blocked and Archive until opened or searched.

**WEB-10.10** While a worktree has agents, the web client shall first show one agent on the stage, list every agent in a column beside it, keep shells in a terminal drawer, and remember per agent whether it is shown as Chat or as its terminal.

**WEB-10.11** When a person closes a pane in the web client while something runs in it, the application shall ask before stopping it.

**WEB-10.12** When a chat message holds text that the person did not write, the web client shall leave out Graftty's own instructions and Why requests, shall fold another agent's note under that agent's name, and shall show a Graftty, forge or background task message as a quiet line with its source, which expands when there is more text.

**WEB-10.13** While the software keyboard covers part of a phone's screen, the web client shall keep an agent's page, with its terminal or its Chat composer, inside the part that remains visible.

**WEB-10.14** When a person opens a shell at phone width, the web client shall offer a way back to the worktree list and a separate command to close the terminal and return to that list on success.

### WEB-11.x

**WEB-11.1** When a browser lists a worktree's files, the application shall return only the unexpired files offered in that worktree that name no recipient, and shall omit links and files addressed to a paired device.

**WEB-11.2** When a browser reads a file, the application shall accept only the ID of a file it may list in the named worktree, and shall never interpret request text as a host path.

**WEB-11.3** The application shall render agent-made HTML only in a frame whose Content-Security-Policy gives it an opaque origin, allows inline scripts and embedded data, blocks every HTTP and WebSocket request, and lets only the web client embed it.

**WEB-11.4** The web client's Content-Security-Policy shall let its frames load only the empty preview frame, so that a preview cannot navigate its frame to another host route or site.

**WEB-11.5** If a preview request comes from another user, another site or a preview's own opaque origin, then the application shall refuse it with 403.

**WEB-11.6** When a person opens Files in the web client, the application shall list the worktree's shared files, newest first, show the newest, and refresh a shown file when its content changes.

**WEB-11.7** When the web client shows an HTML file, the application shall render it only inside the preview frame, sandboxed without the web client's origin, popups, forms or top navigation, and hand it the file once.

**WEB-11.8** When the web client shows a Markdown file, the application shall ignore its raw HTML, load no image that is not embedded in it, and open only absolute web links, in a new tab.

**WEB-11.9** When the web client shows an image, text or other file, the application shall show an image as an embedded image and text as plain text, and shall offer every file as a download that the browser does not render.

**WEB-11.10** While an agent's question names files or has a linked document, the web client shall offer to open them beside the question, and shall say which named file the host could not share.

**WEB-11.11** If a shown HTML file takes the keyboard while the person has neither pointed at it nor tabbed into it, then the web client shall return the keyboard to where it was, and shall stop a file that keeps taking it.

**WEB-11.12** While a worktree is on another Mac, the web client shall not offer its shared files, and shall name the files of its agent's question and the Mac they are on.

### WEB-12.x

**WEB-12.1** When a browser opens a terminal that belongs to another Mac, the application shall carry its output, input and window size over the web connection in order, holding input until the other Mac has opened the terminal.

**WEB-12.2** When the web client asks for worktrees, the application shall append the worktrees on connected Macs and the cloud agents to its own, and shall send older clients only the rows they can open.

**WEB-12.3** If a request for a remote terminal lacks the page's credential or origin, comes from another user, or names a terminal that no connected Mac offers, then the application shall refuse it without contacting the other Mac.

**WEB-12.4** While worktrees from several hosts are listed, the web client shall group them by project and host, name the host beside each project that is not on this Mac, and find them by host name in a search.

**WEB-12.5** While a worktree is on another Mac, the web client shall show its ports without a link and say that they open from that Mac, because this Mac does not serve them.

**WEB-12.6** While the agents column shows a worktree whose history its host keeps back, the web client shall ask that host for the history and show it.

**WEB-12.7** While cloud agents are listed, the web client shall show each one's state in the Mac sidebar's words, list those that wait for the person under Needs you, and show an agent whose connection failed as not connected.

**WEB-12.8** When a person opens a cloud agent in the web client, the application shall show its conversation and explain that it has no terminal, and its menu shall offer to rename, pin and hide it.

**WEB-12.9** While Macs are connected, the web client's worktrees shall match those the Mac sidebar lists from other Macs, and shall offer Chat for each agent whose Mac this Mac can reach directly.

**WEB-12.10** When a browser sends a worktree or pane command for a worktree on another Mac, the application shall run it on that Mac, including one reached through a second Mac.

**WEB-12.11** When a browser renames, pins or hides a cloud agent, the application shall make the same change as the Mac sidebar's menu, and shall refuse a command for a cloud agent it does not list.

**WEB-12.12** When the updates of an open agent chat stop although its conversation has not ended, the application shall close the viewer's chat channel, so that the viewer attaches again instead of showing a conversation that no longer changes.

**WEB-12.13** When the open worktree is on another Mac and leaves the list, the web client shall keep it open as unavailable until it returns or the person chooses another, rather than move the keyboard to another worktree's terminal.

**WEB-12.14** When a browser splits one terminal message into several WebSocket frames, as Chromium does for a large paste, the application shall deliver the whole message as one input, and if the frames do not form a message, then it shall close the connection.

### WEB-13.x — Arranging agents in the web client

**WEB-13.1** While arranging a worktree's agents and shells, the web client shall follow the same stage, tab, gallery and drawer rules as the Mac workspace, keeping every session in exactly one position.

**WEB-13.2** When a person drops an agent or a shell on a stage pane, or chooses the same place from its menu, the web client shall show it beside that pane on the dropped side, or in that pane when dropped on its centre, with each stage pane as its own live terminal or chat.

**WEB-13.3** While one pane is on the stage, the web client shall show it without a header or tabs; while several are, it shall name each in a slim header that removes its pane from the stage without closing its agent. Agents that no pane shows shall be chosen from their cards. While a shell has a stage header, its menu shall offer to close the terminal. While a shell has focus, the worktree menu shall offer to close it and, if it is on stage, to move it to the terminal drawer.

**WEB-13.4** When a person drags a stage divider or presses an arrow key on it, the web client shall resize the panes on its two sides once the drag ends, leaving each at least a tenth of the split.

**WEB-13.5** When a person drags the terminal drawer's edge or presses an arrow key on it, the web client shall resize the drawer from its shown height, between 120 pixels and 70 percent of the workspace.

**WEB-13.6** The web client shall show the agents column beside every worktree until a person hides it with its button, shall let the person drag its edge between 180 and 600 pixels, shall keep both choices for every worktree in that browser, and shall let the person reorder cards without changing the stage.

**WEB-13.7** The web client shall remember each worktree's arrangement in that browser, drop sessions that have closed from it, and keep it while the worktree is not running.

**WEB-13.8** The web client shall offer a menu command or a key for every arrangement that dragging can make.

**WEB-13.9** When a person removes a pane from a split stage in the web client, the application shall keep its agents running behind a neighbouring pane and return its shell to the terminal drawer.

**WEB-13.10** While the browser is at phone width, the web client shall show one agent at a time and shall leave the arrangement saved for wider windows unchanged.

**WEB-13.11** While the terminal drawer is open, the web client shall let the person hide it without stopping a shell and shall hide it automatically when its last terminal closes.

### WEB-14.x

**WEB-14.1** When the web client asks for projects, the application shall list the Mac project column's projects in the same order, with one entry for a project on several hosts, its icon or initials, and a reason when its hosts are not connected.

**WEB-14.2** While at desktop width, the web client shall show a project column left of the worktrees with each project's icon or initials, name, and counts of worktrees waiting for the person and agents working.

**WEB-14.3** When the person collapses the web project column with its button or by dragging it narrower than 112 points, the application shall keep only the icons and counts in a 64-point column, and shall keep the collapse and the expanded width between visits.

**WEB-14.4** When counting a project's activity in the web client, the application shall count each worktree with a question, a notice or an unread finished turn once as waiting and each busy agent as working, and shall leave out worktrees set aside in Blocked or Archive.

**WEB-14.5** When the person chooses a project in the web project column, the application shall list only that project's worktrees and open the one last open there, or its first.

**WEB-14.6** When the person searches worktrees in the web client at desktop width, the application shall search every project, and opening a result shall choose its project.

**WEB-14.7** When a URL in a web terminal wraps over several rows, the application shall treat every row of it as one link to the whole URL, on the screen and in scrollback.

**WEB-14.8** When the person taps a link in a web terminal on a touch screen, the application shall open it in a new tab without opening the keyboard, and any other tap shall still focus the terminal.

### WEB-15.x

**WEB-15.1** While showing an agent's conversation, the web client shall fold consecutive work into one row with the Mac's summary, short paths, file changes with counts, and previewed files.

**WEB-15.2** When an agent asks questions in web chat, the application shall show each one's heading, choices and whether several may be chosen, let the person change or withdraw a choice, and keep unsent answers while the terminal is shown.

**WEB-15.3** When an agent stops with a question, its web chat shall show the question and its choices while the agent is idle and its terminal holds no unsent text.

**WEB-15.4** While an agent's terminal holds unsent text, an untouched web chat composer shall show that text, and when it changes after the person edited the composer, the application shall show it and replace it only when the person chooses to.

**WEB-15.5** When the person edits a queued message in web chat, or presses Up in an empty composer, the application shall take the message out of the queue and put its text in the composer.

**WEB-15.6** While the person types a slash command in web chat, the application shall list matching commands with their arguments, move through them with the arrow keys, choose with Return or Tab, and close the list with Escape.

**WEB-15.7** While the person reads earlier messages in web chat, new text shall not move the page, and the application shall offer to go to the latest message.

**WEB-15.8** When an agent's reply holds a callout, code or a path on its own host, the web client shall style the callout, colour the code, and show the path as text rather than as a link the browser cannot open.

**WEB-15.9** When the conversation shows a message whose delivery the host could not confirm, web chat shall withdraw the warning, and shall clear the message from the composer unless the person has changed it.

**WEB-15.10** If Claude cannot take a message from web chat, then the application shall keep the message in the composer and say whether it is a terminal command or whether the terminal holds text that Chat cannot read.

**WEB-15.11** While showing an agent's conversation, the web client shall word each step's status as the Mac does, and shall say that a step happened only when the agent reported its result.

### WEB-16.x

**WEB-16.1** When the web client asks for the theme, the application shall send the colours and fonts resolved from the host's Ghostty configuration, with the contrast rules native Chat uses already applied.

**WEB-16.2** When the web client opens, the application shall paint its chrome, Chat and terminals in the host's theme, light or dark, and if the host has no theme, then it shall keep the client's own colours.

**WEB-16.3** While a worktree is open, the web client shall wash its header and the columns on its right with the predominant hue of its drawing, emoji or project icon, and shall leave them plain when that picture has no hue.

**WEB-16.4** While worktrees are pinned, the web client shall show them as tiles on a shelf with their picture, name and a mark for one that works or waits, and shall list the open one's panes below the shelf.

**WEB-16.5** While several agents run in a worktree, the web client shall show their providers' marks on its row and ring those that work or wait for the person.

**WEB-16.6** While the web client lists one project, it shall show the project's pinned worktrees above Needs you; while it lists several, it shall show Needs you first.

**WEB-16.7** While the web client shows the agents column, it shall put the worktree's purpose, next step, diff and pull request above the agents' cards, leave out the current status while the lead agent's card carries it, and fold why it matters, the decisions and earlier purposes behind one row that names what it holds.

**WEB-16.8** When a person returns to a worktree in which agents changed or added facts since the person last left it in that browser, the web client shall list those changes under its purpose, changed facts first, showing two and folding the rest behind a count.

**WEB-16.9** While the web client shows the agents column, it shall list each agent's card under the agent that started it, with its provider, name, current step and Chat and Terminal switch, the earlier steps of an agent on the stage, and its question with the choices; finished agents shall be folded after the tile that starts a new one unless they wait for the person.

## OWN — Display Ownership

### OWN-1.x — Follower Convergence

**OWN-1.1** When a display follower receives an ownership snapshot whose revision is lower than one already applied, the application shall discard the superseded delivery and preserve the current ownership and grid state.

**OWN-1.2** When the current display owner reports a resize whose grid equals the authoritative grid, the application shall validate the owner and epoch without advancing the ownership revision or notifying observers.

**OWN-1.3** When the leader disconnects, the application shall retain its identity and last grid until an eligible device gains control.

**OWN-1.4** When the authenticated leading device reconnects interactively, the application shall restore its leadership on the new connection without changing the retained grid or accepting traffic from the old connection.

**OWN-1.5** While leadership is retained for a disconnected device, the application shall reject takeover by preview or hidden attachments even on the same device.

**OWN-1.6** When another device takes control during a leader's disconnection, the application shall reconnect the former leader as a follower.

**OWN-1.7** When a visible interactive client opens a terminal with no explicit controller for its worktree, the application shall make that client the leader, preserve the retained grid until its viewport is confirmed, and notify ownership observers.

**OWN-1.8** When a local Mac pane reattaches after its leader detached, the application shall accept its viewport and input without manual takeover unless another device last explicitly took control.

**OWN-1.9** If a Mac terminal attachment fails to start after acquiring leadership, then the application shall close its session and detach its ownership registration so a later attachment can become leader.

**OWN-1.10** When an authenticated visible interactive SSH client sends hello on opening a worktree with no explicit controller, the host shall acknowledge its automatic leadership and accept terminal input without a Take Control request.

**OWN-1.11** If a Mac terminal backend closes while measuring its initial viewport, then the application shall not register that closed backend as an attached leader.

**OWN-1.12** When a device explicitly takes control of a worktree, the application shall allow only that device to regain control automatically, even after disconnection.

**OWN-1.13** When a cached Mac terminal becomes visible again, the application shall regain automatic control unless another device last explicitly took control.

**OWN-1.14** When an interactive remote terminal becomes visible, the host shall apply the same automatic control rule as on initial open without promoting previews.

**OWN-1.15** When a device takes control in one pane, the application shall apply that choice to subsequent opens across the same worktree while keeping other worktrees independent.

**OWN-1.16** When a fresh Mac shell starts in the background, the application shall accept launch input without gaining display control or bypassing an existing owner.

**OWN-1.17** While mobile chat covers a retained terminal, the application shall keep the terminal hidden unless another view displays it.

### OWN-2.x — Mac Take-Control Affordance and Reclaim

**OWN-2.1** While a zmx-backed Mac pane follows another display or is ownerless after a previous ownership change or another device's explicit worktree takeover, the application shall offer Take Control and otherwise hide it.

**OWN-2.2** When a non-command key press reaches a zmx-backed Mac pane that can take display control (OWN-2.1), the application shall reclaim display ownership at the key event itself — synchronously, before dispatching the key — rather than relying on the asynchronous emitted-bytes classification, which runs on libghostty's IO thread after the user-input scope has already exited.

**OWN-2.3** When a clipboard paste is delivered to a zmx-backed Mac pane that can take display control (OWN-2.1), the application shall reclaim display ownership before completing the clipboard request — the clipboard read completes asynchronously on the main queue after the triggering key or menu event, so neither the OWN-2.2 key-event reclaim (command chords are excluded) nor the emitted-bytes classification can claim ownership for the paste bytes.

**OWN-2.4** When display ownership changes without terminal input, the application shall synchronize follower zmx attachment PTYs to the authoritative grid so the daemon's existing leader applies the new width immediately.

**OWN-2.5** While a Mac pane follows another display, the application shall preserve the leader's native grid, shrink it to fit the pane width without enlarging the configured font, center a narrower canvas, and restore the Mac's physical viewport before taking control.

**OWN-2.6** When native text input commits to a follower terminal, the application shall acquire display ownership before delivering text and shall reject delivery if acquisition fails.

**OWN-2.7** While a terminal follows another display, the application shall calculate canvas placement, scroll extent, and history row height from one presentation scale, center unused horizontal space, and preserve the native grid when zooming.

**OWN-2.8** When a Mac follower is magnified, the application shall scale its entire canvas and allow horizontal scrolling without changing its native grid, then discard the presentation zoom when it becomes leader.

**OWN-2.9** When a Mac terminal receives a zoom command or pinch, the application shall change the native font while leading and change only presentation scale while following, without taking display ownership.

**OWN-2.10** When scrollback becomes available to a taller Mac follower, the application shall fill spare height with preceding history from the current native scrollbar without requiring input or a scrollbar callback.

**OWN-2.11** While a Mac follower canvas is narrower than its pane with room for framing, the application shall present the terminal and its scrollback inside one centered, rounded, theme-matched frame with a fine border and soft shadow while preserving the leader's native grid.

**OWN-2.12** When a Mac follower replays history that fills the native app mailbox, the application shall keep main-thread mailbox processing available, render the latest history in order, and finish surface replacement and teardown safely.

**OWN-2.13** When the previous follower terminal frame has zero width, the application shall clamp its previous scroll offset to the new canvas bounds.

**OWN-2.14** While a Mac terminal surface is read-only, a key press shall neither reclaim display ownership nor write directly to the session.

**OWN-2.15** When a Mac terminal repeats a settled leader or follower layout, the application shall preserve its viewport without reapplying scrollers, frames, or scroll position.

## UPDATE — Self-Update

### UPDATE-1.x — Install flow

**UPDATE-1.1** While the user has consented to automatic checks (Sparkle

**UPDATE-1.2** When a scheduled check discovers a newer version, the

**UPDATE-1.3** When the user clicks the titlebar indicator, the

**UPDATE-1.4** While no update is available, the application shall hide

**UPDATE-1.5** When the user selects `Graftty → Check for Updates…`,

**UPDATE-1.6** If the user has not yet chosen a preference for automatic

**UPDATE-1.7** When an update is installed, the application shall

### UPDATE-2.x — Release pipeline

**UPDATE-2.1** When a new version tag is pushed, the release workflow

**UPDATE-2.2** The Homebrew cask shall declare `auto_updates true` so

**UPDATE-2.3** The release workflow shall extract only the base64

**UPDATE-2.4** The `appcast-updater` tool shall reject `--ed-signature`

**UPDATE-2.5** The release workflow shall render the GitHub release

### UPDATE-3.x

**UPDATE-3.1** When the release workflow publishes a prerelease, the application shall add that update to the shared appcast with a `sparkle:channel` value of `prerelease`; stable items shall remain on Sparkle's default channel by omitting the element.

**UPDATE-3.2** When the release workflow publishes any update, the application shall write its monotonically increasing build version to `sparkle:version` and its human-readable tag version to `sparkle:shortVersionString`.

**UPDATE-3.3** When the user changes "Receive pre-release updates" in General Settings, the application shall persist the subscription, allow Sparkle's `prerelease` channel in addition to its always-available default channel while enabled, and clear pending update UI and remove only the prerelease channel when disabled.

**UPDATE-3.4** When the release workflow processes a version tag, the application shall assign suffixed versions to the `prerelease` appcast channel and stable versions to the default channel, then derive a numeric build version that increases with both the GitHub run number and each run attempt.

## KBD — Keyboard Shortcuts

### KBD-1.x

**KBD-1.1** When the user presses a chord bound in their Ghostty config

**KBD-1.2** When the user's Ghostty config omits a binding for an action,

### KBD-2.x

**KBD-2.1** When the user presses `toggle_split_zoom` on a focused pane

**KBD-2.2** When the user presses `toggle_split_zoom` on a lone pane

**KBD-2.3** When the user presses a `goto_split:*` chord while a pane is

### KBD-3.x

**KBD-3.1** When the user presses a `resize_split:<direction>` chord,

**KBD-3.2** When no matching-orientation ancestor exists, the

### KBD-4.x

**KBD-4.1** When `reload_config` fires, the application shall rebuild

### KBD-5.x

**KBD-5.1** When another on-disk worktree has attention, Ctrl+Option+Tab shall select the next attention-carrying worktree in cyclic sidebar order (skipping non-attention worktrees between), flattening worktrees across repos in sidebar order.

**KBD-5.2** When no other worktree has attention, Ctrl+Option+Tab shall select the immediate next on-disk worktree in cyclic sidebar order, wrapping from the last back to the first.

**KBD-5.3** When the user presses Ctrl+Option+Shift+Tab, the application shall apply attention-first selection in reverse cyclic order, and select the immediate previous on-disk worktree (wrapping) when no worktree has attention.

**KBD-5.4** When a worktree carries attention from any source (agent-stop, user notify, command-finished) at worktree or pane scope, the application shall count it as a navigation target, while excluding the currently-selected worktree from the attention subset so its own attention does not trap navigation on itself.

**KBD-5.5** When zero or one on-disk worktree is selectable, Ctrl+Option+Tab and Ctrl+Option+Shift+Tab shall be no-ops (return nil) while their chords remain reserved; non-on-disk worktrees (.stale/.creating/.deleting) shall never be navigation targets even when they carry attention.

**KBD-5.6** When no worktree is selected, Ctrl+Option+Tab shall select the first attention worktree else the first on-disk worktree, and Ctrl+Option+Shift+Tab shall select the first attention worktree scanning backward from the end else the last on-disk worktree.

### KBD-6.x

**KBD-6.1** The application shall list Back, Forward, Previous Worktree and Next Worktree with Command+Left, Command+Right, Command+Up and Command+Down, and shall reserve those shortcuts over Ghostty bindings even when there is nowhere to go.

**KBD-6.2** When the user presses Command+Left or Command+Right, the application shall go Back or Forward through visited worktrees, including those on paired Macs, and shall do nothing when no visited worktree is available in that direction.

**KBD-6.3** When the user presses Command+Down or Command+Up, the application shall select the next or previous row in the order the sidebar shows, skipping collapsed sections and projects, worktrees being created or deleted, and worktrees on hosts that are not connected, and shall stop at the first and last row.

**KBD-6.4** While the user presses Command+Down or Command+Up less than 0.3 seconds apart, or holds either one down on Mac, the application shall move only the sidebar highlight, and shall open the highlighted worktree 0.3 seconds after the last press without acknowledging, waking, or recording the worktrees passed over.

**KBD-6.5** While a web page or an editable text field that contains text has keyboard focus in any window, the application shall apply Command and the arrow keys to its cursor instead of moving between worktrees, except that Command+Up and Command+Down shall keep moving between worktrees within 2 seconds of the last step. While a web page has keyboard focus and no text field in it does, the application shall scroll the page to its beginning on Command+Up and to its end on Command+Down.

**KBD-6.6** The application shall label the Control+Option+Tab commands Next Worktree Needing Attention and Previous Worktree Needing Attention.

**KBD-6.7** While Command+Up moves between worktrees, the application shall load older terminal history on Shift+Command+Up when Ghostty resolves its previous-prompt shortcut to Command+Up.

**KBD-6.8** While an iPad workspace is visible, the application shall offer Back, Forward, Previous Worktree and Next Worktree on a hardware keyboard with the same shortcuts and rules as the Mac.

**KBD-6.9** While the user steps with Command+Up or Command+Down, the application shall keep sidebar rows in place until 2 seconds after the last press.

**KBD-6.10** While a sheet has keyboard focus, the application shall not move between worktrees when the user presses Command and an arrow key.

**KBD-6.11** If the highlight that Command+Up or Command+Down moved ends without opening a worktree, then the application shall show the open worktree's project in the sidebar again.

## PR — PR/MR Status Display

### PR-1.x — Branch-to-PR Association

**PR-1.1** When the application resolves the PR for a worktree's branch on a GitHub origin, it shall scope the lookup to PRs whose head ref lives in the same repository as the base so that PRs from forks which happen to share the branch name are not associated with the worktree. Per-repo batched fetching applies the filter post-hoc by comparing each PR's `headRepositoryOwner.login` (case-insensitive) against the origin's owner and dropping PRs from other repositories before they reach the per-worktree distribution.

**PR-1.2** If multiple same-repository requests reuse a head branch, then the application shall prefer an open request and otherwise choose the highest request number, regardless of update order.

**PR-1.3** If a worktree's branch matches no PR/MR head ref by name or tracked upstream, then the application shall associate the worktree with the same-repository PR/MR whose head commit equals the branch's tip commit, preferring the PR/MR whose head ref is the branch's own name, then an open PR/MR, and otherwise the highest number. The application shall skip this fallback for the repository's default branch and for any branch whose tip is the default branch's tip, and shall not match a PR/MR whose head ref is another local branch or another local branch's tracked upstream, so a branch created from another branch's tip does not inherit that branch's PR/MR.

**PR-1.4** When a refresh is requested for a worktree whose branch has no remote but whose tip commit matches a PR/MR in the repository's last snapshot, the application shall refetch the repository's PRs/MRs instead of waiting for the next poll.

**PR-1.5** When a remote branch disappears and the local branch tip is unchanged, the application shall keep the previously matched PR/MR if the forge reports the same request merged on that branch, even if its head commit changed.

**PR-1.6** If a terminal request's head differs from both the local and remote tips, then the application shall reject a branch name match unless the same request was already associated with those unchanged tips.

### PR-2.x — Refresh Triggers

**PR-2.1** When a worktree's HEAD reference changes (per GIT-2.4), the application shall drop the worktree's previously cached PR display synchronously and shall trigger a fresh PR resolution for the new branch — rather than waiting for the next polling tick to discover the change. This prevents the previous branch's PR from continuing to display through the polling cadence window after a `git checkout`, rebase, or other HEAD-rewriting operation.

**PR-2.2** When the application observes an origin-ref change for a repository (per GIT-2.5), the application shall trigger a fresh PR resolution for every non-stale worktree in that repository whose branch is fetchable. This catches the `gh pr create` / `git push` flow — neither moves local HEAD, so PR-2.1 doesn't fire, and without this trigger the user would wait up to the full `absent` polling cadence before a newly-opened PR appears in the sidebar.

### PR-3.x — Sidebar Indicator

**PR-3.1** While a linked worktree has a resolved PR/MR (open or merged), no assigned emoji, and no in-flight operation, its sidebar row shall use the SF Symbol `arrow.triangle.pull` as its leading icon in place of the default `arrow.triangle.branch` glyph. The icon's color shall continue to encode the worktree's running state (closed / running / stale) per existing behavior; the leading-icon change communicates only the PR's existence, while detailed PR state (number, title, check status) remains in the breadcrumb's PR button.

**PR-3.2** While a worktree has a resolved PR/MR, the application shall display a forge-specific reference badge between its leading project icon, emoji, or fallback icon and its worktree label: `#<number>` for GitHub and `!<number>` for GitLab, with ungrouped decimal digits regardless of locale.

**PR-3.3** When the user clicks a forge-specific PR/MR reference sidebar badge, the application shall open its URL in the system browser without triggering the row's worktree-selection action.

**PR-3.4** The forge-specific PR/MR reference sidebar badge shall have an accessibility label of the form "Pull request `<number>`, open|merged|closed[, CI failing|CI running|merge conflict]. Click to open in browser." and a tooltip showing "Open `<reference>` on `<host>`". The optional suffix shall match the badge's `ciFailure`, `ciPending`, or `conflicting` tone per `PR-3.5` and `PR-8.20`.

**PR-3.5** While a worktree's PR/MR is open, the forge-specific reference sidebar badge text shall be colored to reflect CI state, overriding the open-state green: red (matching the breadcrumb PR-button failure dot, RGB ~0.97/0.32/0.29) when the latest checks verdict is `failure`, orange (matching the pending dot, RGB ~0.82/0.60/0.13) when the verdict is `pending`. The pending indicator shall pulse only while Reduce Motion is off. A `success` or absent (`none`) verdict shall keep the open-state green so repos without CI do not lose the open-vs-merged signal. While the PR is merged, the badge shall remain purple regardless of the CI verdict, since CI status on a merged PR is stale and would distract from the actionable signal on still-open PRs.

**PR-3.6** While Reduce Motion is enabled, the application shall display the pending CI indicator at a steady opacity.

### PR-4.x — Host Detection

**PR-4.1** The application shall resolve the hosting origin for a repository by running `git remote get-url origin` in the repository's path and parsing the returned URL. Both scp-style (`git@<host>:<owner>/<repo>`) and HTTP(S)/SSH URLs (`https://<host>/<owner>/<repo>`, `ssh://<host>/<owner>/<repo>`) shall be accepted; `file://`, `git://`, and bare local paths shall resolve to no origin.

**PR-4.2** Hosts whose name is `github.com`, ends in `.github.com`, or begins with `github.` shall classify as provider `github`. Hosts whose name is `gitlab.com`, ends in `.gitlab.com`, or begins with `gitlab.` shall classify as provider `gitlab`. Any other host shall classify as `unsupported`.

**PR-4.3** For worktrees belonging to a repository whose origin resolves to an `unsupported` provider or to no origin at all, the application shall not attempt PR fetches and shall not display a PR badge.

**PR-4.4** When `git remote get-url origin` exits unsuccessfully, the application shall return a cacheable missing origin only for stderr containing "no such remote" (case-insensitive) and rethrow all other failures.

**PR-4.5** When the user adds a repository whose origin's host CLI (`gh` for github, `glab` for gitlab) is not available on the application's PATH, the application shall present an informational nudge with installation guidance. The nudge shall fire at most once per provider per process and shall be permanently suppressible per provider via a "Don't show again" affordance persisted in UserDefaults.

**PR-4.6** When detecting hosting from an SCP-style Git origin, the application shall accept only RFC 1123 hostname labels.

### PR-5.x — PR Fetching

**PR-5.1** For GitHub origins, the application shall fetch open PRs via `gh pr list --repo <owner>/<repo> --head <branch> --state open --limit 5 --json number,title,url,state,headRefName,headRepositoryOwner` and take the first result whose `headRepositoryOwner.login` matches the origin owner. Merged PRs shall use the same shape with `--state merged` and the additional `mergedAt` JSON field. The limit is 5 (rather than 1) so a fork PR returned first by `gh`'s default sort cannot crowd out a same-repo PR that the owner filter would otherwise accept.

**PR-5.2** For GitHub origins, the application shall fetch per-check status via `gh pr checks <number> --repo <owner>/<repo> --json name,state,bucket`. The `bucket` field (values `pass`/`fail`/`pending`/`skipping`/`cancel`) is the canonical verdict; `conclusion` is not a field `gh` emits from this command.

**PR-5.3** When GitLab returns merge requests for a source branch, the application shall keep only same-project merge requests whose `source_project_id` equals `target_project_id`. If either project ID is absent or the IDs differ, then the application shall exclude that merge request so a fork cannot be attributed to the local worktree.

**PR-5.5** When the application stores a PR/MR title into a `PRInfo` for display (breadcrumb `PRButton`, accessibility label, tooltip), it shall first strip every Unicode bidirectional-override scalar (the embedding, override, and isolate families — the same ranges as `ATTN-1.14`). PR titles are author-controlled, including authors who submit from malicious forks; a poisoned title like `"Fix \u{202E}redli\u{202C} helper"` would otherwise render RTL-reversed in the breadcrumb as `"Fix ildeeper helper"`-style text — the same Trojan Source visual deception (CVE-2021-42574) `ATTN-1.14` and `LAYOUT-2.18` block on self-owned surfaces. Unlike those surfaces, the PR-title path STRIPS rather than REJECTS: a poisoned title shouldn't hide the PR entirely from the user (they still need to see "a PR exists"); stripping yields a legible-ish version and the user can click through to the hosting provider for the raw text. Applies to both `GitHubPRFetcher` and `GitLabPRFetcher`.

**PR-5.6** When `GitOriginHost.parse` normalises a remote URL, it shall strip trailing `/` characters from the repo path segment before stripping the `.git` suffix. Scp-style URLs (`git@host:owner/repo.git/`) don't go through `URL`'s path normalisation, so a configured remote with a stray trailing slash — common on copy-paste from a browser address bar into `git remote set-url` — would otherwise retain `repo.git` as the repo slug. The downstream `gh pr list --repo <owner>/<repo.git>` returns no results and the sidebar silently shows no PR badge for the whole session.

### PR-6.x — Check Rollup

**PR-6.1** A PR's overall check status shall roll up its individual check buckets as follows: any `fail` → `.failure`; any `pending` bucket or any in-flight state (`IN_PROGRESS`, `QUEUED`, `PENDING`) → `.pending`; all-`pass` → `.success`; anything else (including `skipping`, `cancel`, or unclassified) → `.none` (neutral).

**PR-6.2** When a PR has no checks, its overall status shall be `.none`.

### PR-7.x — Polling Cadence and Backoff

**PR-7.3** The application shall not poll worktrees whose branch is a git sentinel value (`(detached)`, `(bare)`, `(unknown)`, any other parenthesized value, or empty / whitespace-only), since none of these correspond to a real ref that a hosting provider can associate with a PR.

**PR-7.4** The application shall not poll stale worktrees.

**PR-7.5** `PRStatusStore.refresh` and `PRStatusStore.branchDidChange` shall also apply the `PR-7.3` sentinel-branch gate, not just the background polling loop. Otherwise an on-demand refresh (sidebar selection, HEAD-change event) against a detached / bare / unknown worktree still fires two wasted `gh pr list --head <sentinel>` invocations per event — the gate belongs at the fetch entry point, not duplicated at every caller.

**PR-7.6** While the Mac is inactive and memory pressure is below critical, the application shall continue polling PR status.

**PR-7.10** When a PR fetch fails (network error, rate limit, expired `gh` auth), the application shall preserve every worktree's last-known `PRInfo` cache entry for that repo rather than removing them. A transient failure is not evidence that any PR stopped existing, and dropping cached info on every failed poll makes the sidebar badge and breadcrumb PR button flicker in and out while the per-repo backoff waits to retry. The next successful fetch either confirms the cached state or updates it.

**PR-7.11** When host detection throws, the application shall retry detection on a subsequent eligible poll without caching the failure as a missing origin.

**PR-7.12** When the user selects a worktree, the application shall refresh its pull request immediately unless a successful repository query covering that worktree completed within five seconds.

**PR-7.13** `PRStatusStore` shall time-bound its per-repo `inFlight` refresh guard so a hung `gh pr list` or `glab api` subprocess cannot permanently lock out subsequent polls and user-triggered refreshes. A dispatch whose start timestamp is within the inFlight cap (30 seconds) shall suppress a fresh refresh; beyond that cap, the prior dispatch shall be treated as abandoned and superseded, with the per-repo `generation` counter bumped so the abandoned Task's late write is dropped if it ever returns. Without this, a single stuck subprocess (network flake, rate-limit back-off, expired gh auth refresh loop) freezes that repo's worktrees' sidebar badges and breadcrumb PR buttons at their last-cached state until the app is relaunched — the user-observable shape "PR status only updates when I click between worktrees". Mirrors `WorktreeStatsStore`'s `DIVERGE-4.4` recovery pattern for the equivalent stats-store bug.

**PR-7.14** The PR polling tick shall dispatch eligible per-repo fetches and return without awaiting those fetch Tasks. The ticker loop itself must remain live even if a `gh` / `glab` subprocess hangs, otherwise `PR-7.13`'s abandoned-in-flight recovery never gets a later polling tick on which to supersede the stuck fetch. A hung fetch may occupy that repo's `inFlight` slot until the `PR-7.13` 30-second inFlight cap elapses, but it must not stop unrelated repos from polling or require the user to click the sidebar to trigger the separate on-demand refresh path.

**PR-7.15** PRStatusStore.onTransition shall deliver a (RoutableEvent, worktreePath, attrs) tuple on every PR state or CI conclusion transition, so consumers can re-route via TeamEventDispatcher without parsing wire-format event types.

**PR-7.16** When PR polling detects an uncached repository origin, the application shall time-bound the local `git remote get-url origin` subprocess below the 30-second in-flight replacement threshold so a filesystem-blocked detection cannot accumulate abandoned Git children and pipe descriptors.

**PR-7.17** When a tracked repository adds, changes or removes origin, the application shall refresh PR discovery on the next eligible poll and discard badges and pending results from the previous origin.

### PR-8.x

**PR-8.10** While a ticker is eligible to poll, it shall continue firing on the cadence for the current memory pressure level and run a requested refresh without waiting for the interval to expire.

**PR-8.11**

**PR-8.12**

**PR-8.13**

**PR-8.14** When the application polls a GitHub repository's pull requests, it shall fetch the 100 most recently updated PRs, their head checks, and mergeability in one GraphQL request per repository and distribute the snapshot to worktrees by head ref.

**PR-8.15** When the application resolves PR/MR status for a GitLab repo's worktrees, it shall retrieve the project’s 100 most recently updated merge requests with one `glab api` call and fetch the details of open merge requests in parallel only for branches the caller cares about.

**PR-8.16**

**PR-8.17**

**PR-8.18**

**PR-8.19**

**PR-8.20** When the application picks the sidebar reference badge tone for a worktree's PR/MR, the priority shall be merged/closed > CI failure > CI pending > merge conflict > open. CI signals win over a merge conflict because they're tighter feedback on the user's current change; once CI is clean, the conflict tone surfaces and tells the user to rebase. Terminal states (`.merged` and `.closed`-without-merging) ignore CI entirely — CI on a dead PR/MR is stale. The `.conflicting` tone gives "PR/MR has conflicts but CI is green" a visually distinct signal from "PR/MR is broken in CI".

**PR-8.21**

**PR-8.22**

**PR-8.23** When a worktree's local branch name differs from the remote branch it tracks (via `branch.<name>.merge` / `git push -u`), the application shall associate the worktree with the PR/MR whose head ref equals the tracked remote branch name, not the local branch name. PR fetchers key snapshots by the remote-side head ref (`headRefName` for GitHub, `source_branch` for GitLab), so the previous `prsByBranch[localBranch]` lookup silently dropped the badge whenever the worktree's branch was renamed locally only or its upstream was bound to a differently-named ref.

**PR-8.24** While polling a tracked PR or MR, the application shall preserve raw `checks == .none` and `mergeable == .unknown` values for the UI but shall retain only meaningful checks and mergeability conclusions as notification baselines. When a meaningful conclusion follows transient absence for the same PR identity, the application shall notify only if it differs from the last meaningful conclusion or reports terminal CI for a new known head commit. When the PR disappears, the worktree cache is cleared, or PR identity changes, the application shall seed a new baseline without comparing distinct PR observations.

**PR-8.25** When a pulse is requested, the application shall force the next poll past the per-repo cadence gate so an explicit refresh signal (window focus, add-worktree picker, newly-pushed branch) fetches fresh PR data even while the background cadence is in a long backoff.

**PR-8.26** When multiple same-project GitLab merge requests reuse one source branch, the application shall select an opened MR over a terminal MR and otherwise select the newest candidate by highest IID, independent of list result order, and shall attribute pipeline status to that selected MR.

**PR-8.27** While polling an open GitLab merge request, the application shall derive textual-conflict state from `has_conflicts` and `merge_status` in the raw single-MR REST response. If `has_conflicts == true`, then the application shall report conflicting. If `has_conflicts == false` and `merge_status == can_be_merged`, then the application shall report mergeable. If the detail call fails, omits `has_conflicts`, or reports a transient recomputation state such as `checking`, `unchecked`, or `cannot_be_merged_recheck`, then the application shall report `.unknown` rather than a conclusion that can trigger a false transition. The application shall not interpret a `detailed_merge_status` such as `draft_status` as textual conflict state because it describes broader merge policy.

**PR-8.28** When a remote-branch snapshot gains refs for one repository, the application shall force PR polling only for that repository rather than bypass the cadence gate for every repository in the workspace.

**PR-8.29** When displaying a PR/MR number in the breadcrumb or branch picker, the application shall use ungrouped decimal digits regardless of locale.

**PR-8.30** When polling observes a terminal CI conclusion for a new head commit of a tracked PR or MR, the application shall emit one Forge event even if the conclusion matches the prior commit and polling missed the pending state.

**PR-8.31** When a runner observes a pull or merge request for a worktree's tracked branch, the application shall publish its status in worktree snapshots and its summary in branch choices.

**PR-8.32** When a cancelled GitHub Actions run for an open pull request's head commit shares its app, workflow, triggering push, and push or pull_request event with a newer run, the application shall exclude the cancelled run's checks from the fetched contexts. A queued replacement shall report pending unless a current check reports failure or GitHub reports failure for a truncated check list.

**PR-8.33** When a remote-tracking branch advances past the head commit of its open PR/MR and that PR/MR has reported CI, the application shall immediately show the PR/MR's CI as running until the forge reports checks for the new head, reports another head commit, or two minutes pass. The application shall not emit Forge events or record Forge observations from this inferred status.

**PR-8.34** When GitLab still reports an earlier commit's pipeline as an open merge request's head pipeline, the application shall report no checks for the merge request. The application shall keep the status of merged-results and merge-train pipelines, whose commit never matches the merge request's head.

## IOS — iOS App

### IOS-1.x — Target and platform

**IOS-1.1** The application shall provide a universal iOS app, `GrafttyMobile`, targeting iOS 17 or later, running on both iPhone and iPad form factors with layouts forked on `horizontalSizeClass`. (iOS 17 is the minimum because the app uses Swift's `@Observable` macro, which requires iOS 17 at runtime.)

**IOS-1.2** All iOS business logic (views, stores, session management, terminal bridging) shall live in the SwiftPM library target `GrafttyMobileKit`. The iOS .app bundle shall live in a separate Xcode project at `Apps/GrafttyMobile/GrafttyMobile.xcodeproj` that depends on `GrafttyMobileKit` by local package reference.

**IOS-1.3** Wire-format types shared between `GrafttyMobile` and the `GrafttyKit` web server — `SessionInfo`, `WebControlEnvelope` — shall live in a shared library target `GrafttyProtocol`, imported by both targets. This ensures a breaking JSON-shape change is a compile-time error on both sides.

**IOS-1.4** While the iOS application is installed, it shall appear on the home screen and in the app switcher as "Graftty" (via `CFBundleDisplayName`) and shall use the same app icon as the macOS application, sourced from the shared master `Resources/AppIcon.png`. The Xcode target, `.xcodeproj`, on-disk sources directory, and bundle identifier keep the `GrafttyMobile` name internally so `Bundle.main.bundleIdentifier` checks, keychain service strings, and the `GrafttyMobileKit` SPM target continue to work unchanged — "GrafttyMobile" is the codebase's internal handle, "Graftty" is the user-facing brand on both platforms.

**IOS-1.5** When the mobile project is regenerated, XcodeGen shall reproduce the shared Watch scheme in Xcode’s saved form and stop before overwriting custom Watch scheme edits.

### IOS-2.x — Discovery and host storage

**IOS-2.3** The application shall persist the saved-host list to a JSON file in `~/Library/Application Support/<bundleID>/hosts.json`, written atomically on each mutation. Each paired host record shall carry its stable device ID, protocol version, advertised routes, and last-known routing hint in addition to its UI identity and timestamps. The full pinned host public key shall remain in `PinnedHostStore`.

**IOS-2.4** For compatibility with older mobile clients, the macOS application's Advanced settings may continue to render its Web Base URL as a scannable QR code alongside the copy/open actions (`WEB-1.12`). Current GrafttyMobile onboarding shall use authenticated device pairing (`IOS-2.1`) and shall not require Web Access.

**IOS-2.5** `HostStore.init` shall not perform filesystem I/O — neither reading `hosts.json` nor creating its parent directory. The picker view shall populate the store by `await store.loadIfNeeded()` from a SwiftUI `.task` modifier, so the JSON read + decode runs after the first frame commits rather than during view-tree construction on the launch path. While `store.hasLoaded` is false, `HostPickerView` shall suppress the pairing step (`IOS-2.7`) so a user with persisted hosts does not see a flicker of the pairing step in the brief window between view appearance and the detached read landing back on the main actor. Mutations (`add` / `update` / `delete` / `deleteAll`) shall guard with a synchronous `ensureLoaded()` fallback so a user-initiated mutation that races ahead of the async load cannot overwrite persisted state with an empty `next` list. The `~/Library/Application Support/<bundleID>/` parent directory shall be created lazily on first `write(_:)` (idempotent `createDirectory(withIntermediateDirectories:)`), so a launch that performs no mutation makes no directory-creation syscalls.

**IOS-2.6** When a paired Mac is rediscovered after its LAN address or listener port changes, GrafttyMobile shall update the saved address by stable remote device identity without creating a duplicate row.

**IOS-2.7** While no host is saved, the application shall start with a Pair your Mac step that says how to pair and offers its button, and shall hide the notification relay, GitHub sign-in, and Apple Watch settings unless they are already in use.

### IOS-3.x — Authentication

**IOS-3.1** While at least one host is saved or the saved hosts cannot be read, the application shall on cold launch display a full-screen lock overlay until device owner authentication succeeds, and shall show no saved host names, session names, or terminal contents while locked. While no host is saved, the application shall open without a lock overlay or an authentication prompt.

**IOS-3.2** When the application enters the background, it shall record the wall-clock timestamp. When it foregrounds, if ≥5 minutes have elapsed since that timestamp, the application shall re-prompt per `IOS-3.1`.

**IOS-3.3** On authentication denial or cancellation, the application shall remain locked with a retry button; no UI behind the lock shall become interactive.

**IOS-3.4** During pre-main launch, the application's `LaunchScreen.storyboard` shall render a uniform `systemGroupedBackgroundColor` background with no foreground image and no branded color, so the visual transition from pre-main into the first frame is seamless. The first visible frame after pre-main paints the same color until storage says whether any host is saved. The application then shows either the lock overlay (`IOS-3.1`) or the pairing step (`IOS-2.7`), so neither flashes in place of the other. Per Apple's HIG, the launch screen is a shell that resembles the first screen, not a branding splash.

**IOS-3.5** When launch, scene activation, or the Unlock button requests authentication while a prompt is pending, the application shall keep a single authentication request in flight.

**IOS-3.6** When the scene first becomes active while locked, the application shall promptly request authentication once per foreground visit. Transient inactive-to-active transitions after denial or cancellation shall leave the retry button available without reopening the prompt.

**IOS-3.7** While the application is locked, the lock overlay shall display the Graftty logo above its unlock controls using a bundled image asset.

**IOS-3.8** When authentication completes after the application has entered the background, the application shall discard that result and request fresh authentication on the next active foreground visit.

**IOS-3.9** When the first host is paired, the application shall keep the current visit open and shall lock on the next cold launch and after the background timeout.

**IOS-3.10** When the last saved host is removed, the application shall return to the pairing step and stop locking until a host is saved again. The application shall then show no names kept from the removed host.

**IOS-3.11** When a notification opens the application while it is locked, the application shall hold the notification until authentication succeeds. If its host is no longer saved, then the application shall say so.

**IOS-3.12** If the device has no passcode, then the application shall stay locked over saved hosts, say that a passcode is needed, and authenticate again when the user returns from setting one. While no host is saved, the pairing step shall warn that a passcode is needed.

**IOS-3.13** While the application is locked, the lock overlay shall cover sheets and alerts that were already presented.

### IOS-4.x — Session fetching and rendering

**IOS-4.1** When the user selects a paired Mac, the application shall consume its authenticated panes-state channel and render the snapshot as a **worktree** picker grouped by `WorktreePanes.repoDisplayName` (one row per running worktree, not one row per pane). The mobile flow remains drill-down — worktree → pane tree → single pane.

**IOS-4.3** When the user selects a pane, the application shall open that pane's terminal subsystem over the mutually authenticated paired connection and attach its byte stream to an `InMemoryTerminalSession` from `libghostty-spm` rendered by `GhosttyTerminal.TerminalView`.

**IOS-4.4** When the selected terminal transport supports owner-aware control frames, the application shall send an initial `hello` containing a fresh iOS display client ID, kind `.ios`, role `.interactive` for fullscreen panes or `.preview` for pane previews, visibility, and the last measured viewport grid. The authenticated terminal subsystem may use its direct resize protocol.

**IOS-4.5** Binary bytes received from the authenticated terminal subsystem shall be forwarded to `InMemoryTerminalSession.receive(_:)` unmodified. User input emitted by libghostty via the `writeHandler` callback shall be sent back through the same authenticated terminal byte stream.

**IOS-4.6** On subsequent fullscreen terminal resizes (viewport change, keyboard appearance, rotation), the application shall memoize the local viewport immediately. If and only if the current ownership snapshot confirms this iOS client as display owner, it shall send `ownerResize(clientID, epoch, cols, rows)`; follower, ownerless, and preview clients shall not resize the remote PTY. Legacy/non-web-control transports may still use their direct resize protocol for compatibility.

**IOS-4.7** When the user selects a paired Mac, the application shall request `hostPresentation` over the authenticated worktree-management channel and pass a non-empty Ghostty config to `TerminalController.shared.updateConfigSource(.generated(text))` before mounting a `TerminalPaneView`. A missing or empty config is non-fatal and falls back to `libghostty-spm` defaults. The response also carries the Mac's resolved keybindings so terminals mirror desktop presentation without Web Access.

**IOS-4.8** While a mobile terminal is displayed fullscreen, the application shall extend its background to the screen edges, keep its terminal viewport below top chrome, keep floating controls within the safe area, and reserve the keyboard and its control bar when the keyboard is visible.

**IOS-4.9** The application shall display a floating keyboard button at the bottom-trailing corner of the pane view with three states:

**IOS-4.10** When the user selects a worktree from the picker (`IOS-4.1`), the application shall present a second screen rendering the worktree's pane split tree faithfully to the Mac sidebar's layout: each split respects its `direction` (horizontal/vertical) and `ratio`; each leaf is a tappable tile labelled with the pane's current title (or the session name when no title has been set yet). Tapping a tile pushes the fullscreen terminal for that session.

**IOS-4.11** When the user taps a pane tile, the application shall open a fullscreen terminal view for that session, using a single `TerminalPaneView` with the navigation bar hidden, the background reaching the screen edges, and the viewport below top chrome (`IOS-4.8`). The authenticated terminal channel is opened on view appear and closed on view disappear; system edge-swipe-back returns to the worktree detail.

**IOS-4.12** While the worktree-detail screen is rendering live pane previews (`IOS-4.10`), each `PaneTile` shall own its own `TerminalController` whose font-size is computed dynamically from the tile's geometry (`tileWidth / authoritativeCols × monospaceAspect`) so the authoritative grid renders at scale 1 within the tile. The font is updated via `setTerminalConfiguration().fontSize(_)` whenever the tile width or authoritative column count changes — including device rotation, since landscape gives each tile a different width. The preview shall not apply a runtime `scaleEffect` driven by libghostty's reported `cellWidthPoints`: that value is shared with the fullscreen view (`IOS-4.11`), which renders at a much larger font, so a feedback-loop safety-net would oscillate or progressively shrink the preview when the user navigates between the tile and fullscreen. Preview legibility is sacrificed for fit: previews communicate pane shape and live activity, not readable text. The fullscreen view (`IOS-4.11`) keeps the iOS-scaled font as it remains the primary read surface.

**IOS-4.13** When GrafttyMobile constructs a `TerminalController` from the Mac-provided Ghostty config (`IOS-4.7`), it shall not install libghostty-spm's built-in light/dark `TerminalTheme` overlay. UIKit trait changes may still report the phone's `.light` or `.dark` color scheme to libghostty, but the rendered config shall continue to use the Mac config's background, foreground, palette, and theme-derived colors rather than switching to GhosttyTerminal's default Alabaster/Afterglow themes.

**IOS-4.14** When a worktree's pane layout is a single leaf, the worktree-detail screen shall render a static labeled tile rather than a live terminal preview, and shall not open a preview terminal channel for that pane.

**IOS-4.15** When the fetched Ghostty config specifies a single `theme =` value (not a `light:X,dark:Y` pair), the application shall force `overrideUserInterfaceStyle` on the terminal container view to match that theme's appearance so that libghostty-spm's `traitCollectionDidChange` → `setColorScheme` path never substitutes the system-default appearance over the user's explicit choice.

**IOS-4.16** When the mobile client decodes a `WorktreePanes` payload from a server that predates the sidebar-mirror fields (state, branch, isMainCheckout, prBadge, stats, attentionText), the application shall fall back to safe defaults — empty branch, `.running` state, no PR badge, no stats, no attention — rather than fail decoding, so a version mismatch in either direction keeps the mobile picker functional.

**IOS-4.17** When the user selects a worktree from the picker (`IOS-4.1`) whose creation is not in progress, whose folder has not been deleted (`LAYOUT-2.344`), and whose pane layout is a single leaf, the application shall push the fullscreen terminal for that pane directly onto the navigation stack, bypassing the worktree-detail screen (`IOS-4.10`). The system edge-swipe-back gesture and the in-app back button (`IOS-5.5`) shall return the user to the worktree picker.

**IOS-4.18** While a `SessionClient` is operating as a worktree-detail pane preview (`IOS-4.10`, `IOS-4.12`), it shall identify itself with `DisplayClientRole.preview`, report `visible=false`, never claim display ownership, never forward libghostty bytes to the server, and never send takeover or `ownerResize` frames. Preview sizing shall render the authoritative grid locally; only fullscreen terminal input or an explicit fullscreen Take Control action can change the display owner.

**IOS-4.19** While a `PaneTile` already has a `TerminalController` whose font was last sized from real authoritative grid columns, the application shall not re-apply a font computed from the `PanePreviewFontSizing.defaultColumns` fallback when the underlying `SessionClient` is replaced and its new authoritative grid is briefly nil (background↔foreground, navigate-away-and-back, or any pool rebuild). The previously-applied font shall be preserved until the next authoritative grid arrives, so the preview does not visibly grow on every refresh before the server publishes the first ownership/grid snapshot.

**IOS-4.20** While the user pull-to-refreshes the worktree picker (`IOS-4.1`), the application shall not blank the already-loaded list to a loading placeholder; the refresh shall re-fetch in place so the SwiftUI `.refreshable` host view remains mounted and the gesture completes without error.

**IOS-4.21** When the user opens a pane from an attention request in the worktree picker (`IOS-4.1`), the application shall push the fullscreen terminal for that pane directly onto the navigation stack, bypassing the worktree detail screen.

**IOS-4.23** When an ownership snapshot arrives whose epoch is older than the most recently applied snapshot, the application shall ignore it, so a reordered broadcast cannot revert the owner or grid the client already advanced past. Owner resizes keep the same epoch; an equal-epoch snapshot is applied only when its revision is not lower than the last applied (see IOS-4.27).

**IOS-4.24** When an ownership snapshot promotes this client from non-owner to display owner, the application shall send an `ownerResize` carrying its current iOS viewport before queued input, waiting for the physical viewport after releasing a follower canvas.

**IOS-4.25** When a visible interactive iOS client opens a worktree with no explicit controller, the application shall make it the display owner without requiring a Take Control action.

**IOS-4.26** When a visible interactive iOS terminal client sends a hello on opening a worktree with no explicit controller, the application shall return an ownership snapshot naming that client as leader without requiring a Take Control frame.

**IOS-4.27** When an ownership snapshot arrives with the same epoch as the last applied snapshot but a lower revision, the application shall ignore it, so a reordered same-epoch owner resize cannot roll the grid back to a stale size. A same-epoch snapshot with an equal or higher revision is still applied.

**IOS-4.28** When an authenticated connection to a paired Mac is unavailable, GrafttyMobile shall fail closed and shall not downgrade the terminal to the legacy unauthenticated `/ws` transport.

**IOS-4.29** While the initial authenticated worktree load remains incomplete for at least 750 milliseconds, the application shall reveal the current connection stage and elapsed time. Loads that finish sooner shall keep the loading presentation compact.

**IOS-4.32** When a follower takes control without typing, the application shall lay out and confirm its physical viewport before sending the owner resize, including while rendering is reduced.

**IOS-4.33** When a paired Mac sends a stopped-agent recap, GrafttyMobile shall display its full report in a presentation that fits a compact iPhone width.

**IOS-4.34** When the user taps Back from a mobile terminal, the application shall return to the worktree list regardless of pending work, preserving pending-work navigation as a separate action.

**IOS-4.36** When a mobile worktree report is viewed, the application shall preserve its pending question until the agent resumes and retain the recap as a previous report afterward.

**IOS-4.37** When a mobile Attention card is opened, the application shall open the originating pane using its stable slot ID, use a unique title match for legacy stopped cards, and fall back to the worktree picker if the target is missing or ambiguous without changing acknowledgement scope.

**IOS-4.38** When a compact mobile project is selected, the application shall push its worktrees as a separate native navigation destination so the system Back button and edge swipe return to the project list.

**IOS-4.39** While this iOS client owns the display and its viewport changes repeatedly within one quiet window (keyboard animation, rotation), the application shall coalesce those changes and send at most one trailing ownerResize carrying the latest grid, so the remote PTY is not resized once per layout tick.

**IOS-4.40** When a follower presenting an authoritative canvas requests display control, the application shall claim at the canvas's authoritative grid rather than a memoized pre-canvas viewport, so the claim itself never resizes the PTY; the confirmed physical viewport that follows carries the owner's real grid.

**IOS-4.41** When owner promotion's confirmed physical viewport is followed within the quiet window by further viewport changes (the software keyboard sliding in), the application shall send one ownerResize carrying the latest grid and then the queued input, preserving the IOS-4.24 ordering without an intermediate resize.

**IOS-4.42** While the owner-transition resize is parked behind the quiet window, the application shall queue input typed by the new owner behind it, so the trailing ownerResize still precedes every byte and bytes queued before promotion stay ahead of bytes typed after it.

**IOS-4.43** When GrafttyMobile sends an owner resize, the application shall include the terminal's pixel width and height derived from its cell pixel size so the host PTY reports the phone's real pixel geometry.

**IOS-4.44** When the user swipes right across a fullscreen mobile terminal without active text selection or presentation zoom, the application shall return to its originating worktree list using the Back action, while retaining leftward and vertical scrolling and leaving pending requests unchanged.

**IOS-4.45** When a Mac supplies terminal presentation to GrafttyMobile, the application shall send its resolved background, foreground, and ANSI palette without host theme or config-file references, preserve non-color settings from root and included config files including fonts and keybindings, and retain explicit overrides over the selected host theme branch.

**IOS-4.46** When a retained mobile pane releases its follower canvas while its route callbacks are detached, the application shall preserve the pending physical viewport confirmation and deliver it once after the route restores its callback.

**IOS-4.47** While a mobile terminal consumes a paged source stream, the application shall preserve the source parser grid across local viewport and font changes until the next in-band source grid is applied.

**IOS-4.48** When a paged source grid arrives before the mobile terminal surface mounts, the application shall wait for native readiness before completing the ordered grid operation.

**IOS-4.49** When an owning mobile pane receives an in-band source grid, the application shall update the parser without fitting the physical viewport to that grid, while continuing to report keyboard, rotation, and font size changes.

**IOS-4.50** While a mobile terminal is displayed, long-pressing Back shall offer the most recently opened distinct panes with host, project, worktree, and pane labels, retain visits across relaunches, and open the selected stable pane identity without changing ordinary Back taps or allowing stale targets or superseded navigation to redirect the user.

**IOS-4.51** While a mobile view observes a paired host's worktrees, the application shall deliver the newest pushed panes-state frame without polling. When a subscription that delivered frames ends after staying open for at least a minimum lifetime, the application shall subscribe again immediately; when it ends sooner, the application shall wait a retry delay first without reporting the host unavailable. If subscribing fails or a subscription ends before delivering a frame, then the application shall report the host unavailable and subscribe again only after a retry delay, stopping once the view stops observing.

**IOS-4.52** While a paired host's worktree list is displayed, when the host pushes a changed panes-state frame, the application shall render it without fetching the list again.

**IOS-4.55** When the phone shows a worktree with agents, the application shall list agent cards ordered by waiting for the user, working, idle, failed, then finished, each titled by its live terminal title and showing its question or result, followed by the worktree's shells and a one-line purpose from its brief.

**IOS-4.56** While an iPhone agent terminal is visible, the application shall extend its background to the screen edges, run its terminal rows from the status bar's lower edge behind the floating row containing Back, the agent's name and resource controls, so output dissolves into the header, and reserve the keyboard and its control bar when visible.

**IOS-4.57** While an iPhone agent terminal is visible, the application shall blend the screen's top edge into the shared worktree identity smear, fade that overlay into the terminal below, and preserve the terminal's touch handling.

**IOS-4.58** While an iPhone agent workspace shows top-right resource controls, the application shall show Preview and Agents and context in one capsule with at least 44-point targets, include Browser only when active browser offers exist, never reserve a blank Browser slot when absent, and keep the group stable when no latest pane preview exists.

**IOS-4.59** When a mobile terminal displays a Back badge, the application shall count pending requests only in the worktree list that Back opens, respecting its project scope and search query.

**IOS-4.60** While a mobile terminal's parser is behind by its backlog threshold, the application shall pace further terminal output with waits bounded to one second, while continuing to apply control frames that arrive ahead of that output.

**IOS-4.61** While a mobile worktree header shows a home checkout whose project image has loaded, the application shall draw that image instead of the project initials, without applying it to another project or to a linked worktree's emoji.

**IOS-4.62** When a project image has loaded into the shared icon cache, the application shall draw it in the phone terminal header wash for the home checkout.

**IOS-4.63** When the selected host changes, the application shall keep the project images loaded from every host, keyed by the host that owns each project, since another host may reuse its project identifiers.

**IOS-4.64** If the user leaves the worktree list while a project image is loading, then the application shall still finish loading it so the screens above the list can draw it.

**IOS-4.65** When a mobile client fetches a worktree drawing, the application shall keep only a decodable image of at most 262144 bytes, scaled to at most 256 pixels per side, for that revision, and fetch each revision once at a time.

**IOS-4.66** While a mobile worktree list row, header or header wash shows a linked worktree whose drawing has loaded, the application shall draw that drawing, and show the emoji until it loads.

**IOS-4.67** When an iPhone opens an agent's terminal, the application shall start the terminal screen with the rows it already has for that host, so the terminal is not rebuilt and left blank when the worktree's agents arrive.

**IOS-4.68** When a fullscreen mobile terminal first connects, the application shall wait for its confirmed physical viewport and pass that grid to the transport before shell startup, while cancellation before confirmation shall prevent the dial.

**IOS-4.69** When a worktree finishes creation with multiple panes, the iPhone detail shall continue accepting snapshots after the host clears the creation operation.

**IOS-4.70** If the biometric gate locks or the worktree has no pane layout, then the iPhone detail shall suspend preview terminal transport.

**IOS-4.71** When a mobile client types before its first ownership snapshot, the application shall allow a fresh takeover after a later ownership change.

**IOS-4.72** When a mobile terminal client is released during a suspended socket send, the application shall close the socket and release the client.

**IOS-4.73** While a fullscreen mobile terminal shows its Back badge, the application shall count pending worktrees on every live paired host that Back's worktree list shows, not only on the terminal's own host.

**IOS-4.74** When Context reveals an event in a mobile agent terminal, the application shall find that terminal by its host and session name, since two paired hosts can use the same session name.

**IOS-4.75** When answering hosts stop reporting a project or a worktree drawing, the application shall drop its cached image, so images do not accumulate over a long session.

**IOS-4.76** While the feed has not yet reported a terminal's host live, the application shall keep the rows the terminal opened with, and once it has, show no rows while the host is unreachable.

**IOS-4.77** When ProjectIconCache or WorktreeDrawingCache has a disk cache directory, decoded icons and drawings shall persist across cold starts by SHA-256 revision and avoid redundant remote fetches.

**IOS-4.78** When fetching a remote worktree drawing with `preferSVG: true`, the application shall accept a compact SVG + hue payload, validate the SVG and its content-addressed revision, render the white-outlined PNG locally on Mac and iOS, persist colon-delimited revisions in `DiskRevisionCache`, and reject tampered or invalid SVGs so callers fall back to host-rendered PNGs.

**IOS-4.79** When the user opens a worktree terminal on iPhone, the application shall render the selected session's output on the first visit and after returning to the worktree.

**IOS-4.80** When opening directly into a terminal on iPhone or iPad, the application shall lay out the selected session’s terminal grid on the first presentation in the navigation stack or split view.

**IOS-4.81** While a stopped-turn question is presented on iPhone, the application shall keep the terminal from taking keyboard focus or resizing for the reply field.

### IOS-5.x — Multi-pane layout

**IOS-5.4** When multiple panes exist, only one pane shall be focused at a time. The keyboard accessory bar and hardware keyboard routing shall deliver input only to the focused pane.

**IOS-5.5** While a terminal is fullscreen, the application shall display a translucent Back control with at least a 44-point tap target within the top and leading safe area, returning to the worktree list.

**IOS-5.6** While the iOS client follows an authoritative terminal grid, the application shall preserve the leader's exact columns and rows on a canvas fitted to the available width, including non-paged streams, so terminal redraws and wrapping match the leader.

**IOS-5.7** When a non-paged mobile follower attaches or receives an authoritative grid change, the application shall apply the leader's columns and rows before parsing replay or live output.

**IOS-5.8** While a mobile follower is displayed in a worktree preview tile, the application shall preserve full-width replay lines and soft wraps at the leader's grid throughout SwiftUI mounting and layout.

**IOS-5.9** When a mobile preview receives an ownerless ownership snapshot before any display has claimed the session, the application shall wait for the source grid before parsing replay instead of using the preview's echoed hello dimensions.

**IOS-5.10** When a non-paged mobile follower receives a grid announcement, the application shall drain earlier terminal output before publishing that grid to layout.

**IOS-5.11** When a mobile transport is suspended while draining output for a grid announcement, the application shall reject that announcement after a replacement transport starts.

**IOS-5.12** While a mobile follower has spare height above its live screen, the application shall display resident scrollback in that space while preserving the source grid.

**IOS-5.13** When a follower receives output after a viewport resize callback, the application shall confirm native parser grid readiness before parsing that output, even if the callback already reports the target dimensions.

**IOS-5.14** If a mobile terminal stalls while draining or flushing output, preparing a legacy grid, or importing history, then the application shall replace that terminal and retry its channel unless suspended or ended, ignoring late renderer completions.

### IOS-6.x — Input

**IOS-6.1** While the software keyboard is visible, the application shall render a compact terminal control bar above the keyboard with Esc, Tab, sticky Ctrl, tray Shift, Ctrl-C, Ctrl-D, arrows, submit Return, literal LF, Auto-correct, and Hide Keyboard controls. The terminal key controls shall send their explicit terminal bytes through `SessionClient`. Tapping sticky Ctrl once shall arm it for the next software-keyboard letter, tapping it twice shall lock it, and libghostty shall translate Ctrl+A through Ctrl+Z to ASCII bytes `0x01` through `0x1A`. When terminal input becomes ineligible, the application shall clear sticky Ctrl and tray Shift state.

**IOS-6.2** `UITerminalView` shall be the sole terminal keyboard responder and the primary owner of rendering and hardware-key event translation for every iOS pane. Before Ghostty translation it may delegate enabled application commands, the listed transport corrections in `IOS-6.19`, and active agent completion in `IOS-6.32`; every unmatched key, including arrows, shall flow through libghostty, and GrafttyMobile shall not reimplement general terminal key translation.

**IOS-6.3** When committed software-keyboard input supplies a newline, the application shall translate it to a single CR byte (`0x0D`) before sending it to the server. Bytes emitted by libghostty's terminal session shall otherwise pass through unchanged, including Ctrl+J's LF byte (`0x0A`).

**IOS-6.4** When the user taps the terminal control bar's "Insert newline" control, the application shall send a single literal LF byte (`0x0A`) to the remote session via `SessionClient.insertNewline()`. This is the explicit way to insert a multi-line boundary into a TUI prompt after software Return has been reserved for submission.

**IOS-6.6** While an owner terminal pane is focused on iOS, committed software-keyboard text and delete shall flow through `UITerminalView`'s supported `TerminalSoftwareInputDelegate` and be forwarded exactly once to `SessionClient.sendSoftwareKeyboardText(_:)` and `deleteBackward()`. A single software-keyboard newline shall be translated to CR (`0x0D`) per `IOS-6.3`, and delete shall send DEL (`0x7F`), without using Ghostty's paste-text path.

**IOS-6.7** While a terminal pane is rendered in the iOS app, `UITerminalView` shall remain the sole terminal keyboard responder and its supported `showsInputAccessory` property shall be false, so the GhosttyKit accessory is absent without Objective-C runtime swizzling. The only visible software-keyboard accessory row shall be GrafttyMobile's terminal control bar (`IOS-6.1`).

**IOS-6.8** While no authoritative checkpoint grid is set, the terminal shall fill the padded viewport, remain its rendering touch target, and retain libghostty-spm's built-in pan-to-scroll and pinch-to-zoom gestures.

**IOS-6.9** While the iOS software keyboard is docked against the bottom edge of the `UIViewRepresentable`-wrapped `UITerminalView` container, the application shall raise the terminal layout by the keyboard's bottom-edge overlap so the terminal and the `IOS-6.1` control bar remain above it. A floating keyboard that does not reach the container's bottom edge shall not shrink the terminal tree.

**IOS-6.10** When the iOS client becomes the display owner, the application shall explicitly synchronize the mounted terminal's physical viewport without waiting for keyboard input, preserving the owner's selected font size.

**IOS-6.11** While a fullscreen mobile terminal is visible, the application shall keep its viewport below top chrome and extend it to the bottom screen edge or, when the keyboard is visible, to the measured terminal control bar above the keyboard.

**IOS-6.12** While connected to a legacy (non-owner-aware) server, the application shall not resize the remote PTY until the user first engages with the session (keystroke, paste, or control key); a mere connection or layout tick shall leave the shared PTY size untouched so an already-attached client's column width is not stolen. On first engagement it shall send the current iOS viewport as the legacy window size.

**IOS-6.13** GrafttyMobile shall expose software-keyboard chrome and keyboard responder wiring only while the mobile client is the current display owner. Followers and ownerless clients can take control, but showing a keyboard before ownership is confirmed sends no useful input and implies authority the client does not have.

**IOS-6.14** While the mobile client is the display owner, its pane is focused, and the user allows the keyboard, the application shall install committed-software-input handlers on the sole `UITerminalView` responder; otherwise it shall disable keyboard eligibility without blocking Ghostty gestures.

**IOS-6.15** When a fullscreen iOS session reconnects, the application shall adopt the host-confirmed retained leadership or follower state without sending an automatic takeover.

**IOS-6.16** When a fullscreen mobile client transitions from non-owner to owner while keyboard input is allowed, the application shall request keyboard focus for the sole `UITerminalView` responder. This covers takeovers initiated by Paste or Take Control, where the terminal was not eligible before ownership was confirmed.

**IOS-6.17** While a terminal pane is rendered on iPad with a trackpad, indirect pointer scroll gestures shall reach libghostty's terminal scroll/input recognizers on the sole `UITerminalView` touch surface, with no GrafttyMobile keyboard or selection overlay blocking them.

**IOS-6.18** When a hardware press does not match an enabled application command, a Return/quote/Escape/Tab/Ctrl-letter correction in `IOS-6.19`, or active agent completion in `IOS-6.32`, the sole `UITerminalView` responder shall pass it to libghostty's hardware-key translation. GrafttyMobile shall not install any other per-key handlers; explicit control-bar Escape shall use active agent completion under `IOS-6.34` or otherwise remain a `SessionClient.sendEscape()` command under `IOS-6.1`.

**IOS-6.19** While an owner terminal pane is the eligible iPad hardware-keyboard target, `UITerminalView` shall offer each physical press to Graftty's hardware-input delegate before Ghostty translation. The delegate shall intercept enabled app commands plus unmodified Return, unmodified apostrophe, Shift-apostrophe, unmodified Escape, unmodified Tab, and Ctrl+A through Ctrl+Z, using logical UIKit characters ahead of suspect HID usage. It shall forward the exact terminal text or ASCII control byte for each correction. An app-level shortcut shall win an exact chord collision. Shift-Return and every other unmatched hardware key shall return to `UITerminalView`, and an ineligible pane shall expose no transport corrections.

**IOS-6.20** When GrafttyMobile mounts a terminal from a Mac host presentation, the application shall reduce the Mac font size to 80 percent before mounting the terminal, including the Ghostty default when the presentation contains no font-size.

**IOS-6.21** When the user pinch-zooms an owner terminal, the application shall persist the resulting font size by host and worktree path, use it as the live base through ownership changes, and restore it for every terminal in that worktree when the worktree is reopened.

**IOS-6.22** While the software keyboard is hidden and the show-keyboard control is visible, the application shall render its keyboard glyph with the same dark-gray primary foreground and plain button styling as the fullscreen back control, rather than the blue accent tint.

**IOS-6.23** While the user has hidden the mobile keyboard, the application shall reject terminal keyboard focus requests without disabling scrolling, and restore focus eligibility when the user chooses Show keyboard.

**IOS-6.24** When the iOS text input system inserts, replaces, selects, or composes terminal text, the application shall deliver committed text once without reporting those same edits back to the input delegate as external changes.

**IOS-6.25** While a mobile terminal is displayed, the application shall keep fullscreen terminal viewports below top chrome through multiline output, wrapping, scrollback, and preview dismissal, and preserve embedded iPad viewport bounds.

**IOS-6.26** When a user begins a scroll drag in an interactive mobile terminal, the application shall place the terminal pointer at the gesture location before sending wheel input so fullscreen applications receive scrolling in the touched region.

**IOS-6.27** While native iOS dictation streams or revises terminal text, the application shall retain the text and UTF-16 positions reported to UIKit across commits, apply revisions without duplicating prior words, and clear that input context when terminal keyboard focus ends.

**IOS-6.28** While a hardware arrow key is held in a mobile terminal, the application shall use its own repeat scheduler with libghostty's automatic repeat disabled, repeat that key after an initial delay, and stop repeating on release, cancellation, keyboard ineligibility, focus loss, or dismissal of the agent picker that received the held arrow.

**IOS-6.29** While the terminal tray's Shift toggle is selected, the application shall send shifted arrow escape sequences and Shift-Tab as back-tab; while Shift is off, it shall send the unmodified arrow and Tab bytes.

**IOS-6.30** When the user toggles tray Shift, the application shall retain its selection across tray key presses until toggled off, and clear it when terminal input becomes ineligible or sticky modifiers are reset.

**IOS-6.31** When committed iOS terminal input starts a percent agent token, the application shall buffer and edit the token locally, filter the native picker, and accept software Return or Tab without sending a submit byte or deleting remote text.

**IOS-6.32** While an iOS agent picker is active, the application shall consume unmodified hardware arrows, Backspace, Return, Tab and Escape before terminal translation; modified keys and application shortcuts shall preserve their existing behavior.

**IOS-6.33** When iOS terminal composition, sticky Control, keyboard focus loss, or keyboard hiding interrupts agent completion while the original transport remains available, the application shall close the picker and preserve its literal token on the original input transport; marked text shall never open the picker.

**IOS-6.34** While an iOS agent picker is active, the application shall route unmodified tray arrows, Return, Tab and Escape to completion and flush its literal token before other explicit terminal controls.

**IOS-6.35** When an iOS agent picker opens, the application shall load the terminal-owning host's agent catalog using its worktree identifier over its paired management connection or its configured HTTP API, preserve remote candidate addresses, and report failures without falling back from a paired connection to HTTP.

**IOS-6.36** When UIKit offers a software-input callback for a hardware key already consumed by iOS agent completion, the application shall suppress that callback so the token and accepted address are processed exactly once.

**IOS-6.37** When an active iOS agent picker is interrupted by a transient inactive scene while its owned terminal transport remains live, the application shall preserve the literal token before closing the picker; when the application backgrounds or its transport becomes unavailable, the application shall discard the buffered token.

**IOS-6.38** When the user toggles Auto-correct in the iOS keyboard accessory tray, the application shall enable or disable native terminal autocorrection without changing existing text or sending terminal input, default to off, and remember the preference across panes and app launches.

**IOS-6.39** When mobile terminal writes suspend, the application shall preserve input order through subsequent typing, control keys, owner-transition resizes, and image paste, and discard unsent input when its transport is replaced or its ownership tenure changes.

**IOS-6.40** When the user drags to scroll a mouse-capturing application in a mobile follower pane, the application shall request control and forward the drag after the owner viewport is ready, keep keyboard input disabled until Show keyboard is chosen, and preserve ownership during passive attachment and local scrolling in other panes.

**IOS-6.41** While a mobile terminal that reserves space for top chrome is in a window and has no scrollback, the application shall poll its viewport for first-line clearance at most four times per second; while it has scrollback, the application shall not poll its viewport for that check.

**IOS-6.42** While a mobile terminal that reserves space for top chrome is outside a window, the application shall not read its viewport for first-line clearance after received output, and shall re-evaluate that clearance when the terminal returns to a window.

**IOS-6.43** When a width-only resize wraps or unwraps the lone first line of a mobile terminal that reserves space for top chrome, the application shall re-evaluate first-line clearance without further output.

**IOS-6.44** When a mobile terminal that reserves space for top chrome replaces its screen content without received output, the application shall re-evaluate first-line clearance.

**IOS-6.45** While a mobile terminal's window scene is in the background, the application shall pause polling for first-line clearance and additional history until the scene returns to the foreground.

**IOS-6.46** When a two-finger trackpad scroll reaches an iPad terminal, the application shall scroll the terminal and shall not start a pointer-drag text selection.

**IOS-6.47** While a non-modifier hardware key is held in a mobile terminal, the application shall repeat it after the same initial delay and interval as a held arrow key, as a Mac does, without repeating a standalone modifier or a Command shortcut.

**IOS-6.48** While a mobile terminal's content is unchanged, the application shall stop presenting frames rather than redraw on every display refresh, and shall present new output when it arrives.

**IOS-6.49** While mobile history requires recovery, the application shall refresh recovery visibility after live output is parsed even if a screen switch leaves scrollbar dimensions unchanged.

**IOS-6.50** When a mobile terminal hardware key invokes a one-shot app shortcut, the application shall deliver the shortcut once and leave hardware repeat stopped.

**IOS-6.51** When committed keyboard text contains a carriage return within a larger edit, the application shall send the entire edit as one bracketed paste so that no partial line submits.

**IOS-6.52** When the keyboard or another change of height briefly brings the end of a mobile terminal's scrollback into view, the application shall return to the row the user was reading once the terminal shrinks again, unless in between the user scrolled, typed or went to a message, or that row left the screen.

### IOS-7.x — Lifecycle

**IOS-7.1** When the application enters the background, it shall close every active authenticated terminal channel and invalidate each paired host connection while preserving each mounted `InMemoryTerminalSession` and Ghostty surface. The zmx daemon remains alive per `ZMX-4.4`, so reconnect picks up the same session without freeing a renderer that QuartzCore may still reference.

**IOS-7.2** When the application foregrounds and the biometric gate is satisfied (either the ≥5 min path with re-prompt per `IOS-3.2` or the within-5-min fast path), the application shall fetch a fresh authenticated panes-state snapshot for each paired Mac whose panes were previously active and concurrently re-dial every preserved `SessionClient` and mounted `TerminalView` so foreground resume does not serialize terminal attach behind panes-state. Per `PERSIST-4.1` the application does not persist scrollback itself; whatever the zmx daemon still has is what the user sees.

**IOS-7.3** When a previously active pane's session name is absent from the fresh authenticated panes-state snapshot (e.g., the worktree was stopped on the Mac while the iOS app was backgrounded), the application shall mark that pane as `sessionEnded` with a non-retryable banner and tear down any concurrent resume dial for it. The banner shall offer "Back to worktrees" as the only action.

**IOS-7.4** On authenticated terminal-channel failure for a pane whose session name is still present in the latest paired panes-state snapshot, the application shall display a per-pane "disconnected" banner with "Reconnect" and "Back to worktrees" buttons. While the host view is visible, the application shall retry automatically with exponential backoff: the delay starts at 1 second, doubles after each successive failure, and is capped at 30 seconds. Each successful connect resets the delay to 1 second. When the host view is not visible, no automatic retry shall occur.

**IOS-7.5** When the host reports that a live terminal process reached EOF, the iPad application shall mark that pane ended and shall not reconnect its terminal channel. Clean process exit is distinct from the retryable authenticated-channel failures in `IOS-7.4`; reattaching after EOF can recreate the zmx session before the host removes the pane from its authoritative split tree.

**IOS-7.6** When a mobile terminal channel is replaced after its mounted terminal has received output, the application shall cancel unfinished VT parsing and reset the retained terminal before applying the replacement zmx attach's first replay bytes, so the replay replaces the existing screen and scrollback instead of appending a duplicate copy.

**IOS-7.7** When a paging-capable mobile attachment opens or reconnects, the application shall install its current-screen checkpoint before live output, request older history on viewport demand, and keep live output and authorized input usable while that history is pending.

**IOS-7.8** When a terminal receive or replay fails, the application shall close and discard that channel before reconnecting so failed attachments cannot submit input or accumulate on the host.

**IOS-7.9** While mobile remains in the foreground, switching compact pane views shall retain up to four recently visited pane connections and their existing leadership, reusing connections on return and releasing the least recently visited connection when the limit is exceeded.

**IOS-7.10** If a mobile checkpoint restore or source-grid update exceeds its deadline, then the application shall retain its latest checkpoint diagnostic, replace its native terminal session before reconnecting, rebind retained surfaces to the replacement, and ignore callbacks from the failed session.

**IOS-7.11** When a retained pane is detached into the background cache or retained offscreen in a workspace, the mobile application shall report `hidden` visibility so live PTY streaming pauses; when attached on screen it shall report `visible`; and multi-pane preview tiles shall report `preview` while active and `hidden` when suspended.

**IOS-7.12** While a paged mobile terminal's parser backlog gate holds live binary output, the application shall continue dispatching history page and control frames from the receive loop without waiting for the parser backlog to clear.

**IOS-7.13** When mobile backgrounds or locks with retained panes, `RetainedPaneClientPool.suspendAllAndFlush(timeout:)` shall synchronously suspend every pane and await their `.pause` flush completions within the bounded timeout before parent SSH transports close.

**IOS-7.14** When a paired host's `RemoteHostPresentation` is fetched, `RemoteConnectionCoordinator` shall cache it persistently by `host.id` across reconnects, return the cached presentation immediately while refreshing asynchronously in the background, and wake sleeping `RemoteWorktreeUpdates` retry loops immediately when a connection registers.

**IOS-7.15** When a fullscreen mobile terminal seeds a cached or estimated initial viewport before starting, `SessionClient` shall start `openTerminalSession` immediately in parallel with view mount rather than blocking on `initialViewportWaiter`, and adopt the confirmed physical viewport once layout completes.

**IOS-7.16** When a host reports a terminal exit, mobile shall retain the status for diagnosis and prevent automatic reconnection even after a signal exit.

**IOS-7.17** When a paged mobile terminal receives streamSync or resumeAck while earlier binary output is still queued behind the parser backlog, applying those pre-sync bytes shall not inflate streamSeq past the synchronized cursor, and forceReconnectNow shall reset any active binary output pump.

**IOS-7.18** When the scene becomes active and unlocked after the retained pane pool suspends, the application shall resume and revalidate each mounted non-ended pane once, even if its view missed suspension, without redialing healthy panes.

### IOS-8.x — Non-goals (recorded for future specs)

**IOS-8.1** The v1 iOS app shall not support connecting to non-Graftty SSH/mosh hosts.

**IOS-8.2** The v1 iOS app shall not forward terminal mouse events, OSC 52 clipboard reads, or Kitty graphics/keyboard-protocol sequences. (Mirrors `WEB-6.2`.)

**IOS-8.4** The v1 iOS app shall not persist terminal scrollback on the device. On reconnect, it renders whatever the zmx daemon's buffer still contains.

### IOS-9.x — Creating worktrees from the iOS client

**IOS-9.1** The worktree-picker screen (`IOS-4.1`) shall display an "Add Worktree" action as a primary toolbar item. Tapping it shall present a modal sheet collecting the fields required by the authenticated `.createWorktree` request: a repository picker populated by `.listRepositories` (hidden when only one repo is tracked), a worktree-name field, and a branch-name field.

**IOS-9.2** Both the worktree-name and branch-name fields shall sanitize input live with `WorktreeNameSanitizer` (same allowed set as the Mac sheet and the web client: `A-Z a-z 0-9 . _ - /`, consecutive disallowed chars collapsing to a single `-`). The branch field shall auto-mirror the worktree-name field until the user types a branch that differs, at which point the mirror breaks and further edits to the worktree field stop overwriting the branch. On submit, both fields shall be trimmed of leading/trailing whitespace plus `-` and `.` (matching the macOS sheet's `submitTrimSet` and the web client's `trimForSubmit`). The sheet's Create button shall be disabled while either field is empty after trim.

**IOS-9.3** When mobile worktree creation succeeds, the application shall auto-select the created worktree only if it has no initial prompt, a running pane has appeared, and no newer navigation intent has superseded creation.

**IOS-9.4** When `.listRepositories` returns an empty list, the sheet shall render an empty-state "No projects" that asks the user to add a project on a paired host first, and shall not show the input fields. The iOS app shall not implement repository-adding (the Mac-side file-picker + security-scoped bookmark mint has no iOS equivalent).

**IOS-9.5** When a valid mobile Add Worktree form is submitted, the application shall dismiss the form immediately and display a creating row in the target repository while creation runs, allowing inspection once host progress arrives.

**IOS-9.6** When the user swipes a worktree row in `WorktreePickerView`, the application shall offer worktree removal as "Delete" for non-stale rows and "Dismiss" for stale rows, except for main checkouts and in-flight worktrees where removal is unavailable.

**IOS-9.7** When the user taps the trailing destructive action revealed by `IOS-9.6`, the application shall present a SwiftUI confirmation dialog before issuing any delete request. For a non-stale row, the dialog shall name the worktree in its title and use the text the Mac shows for a worktree on another host (GIT-4.2), which states "This will delete the worktree but not the branch." and warns about running processes and files ignored by Git. For a `.stale` row, the title shall be "Dismiss Worktree?" and the body "This will remove this stale entry from Graftty.". On cancel, no request shall be issued.

**IOS-9.8** If a worktree delete management request returns an error with `forceAllowed: true`, then the application shall present a Force Delete confirmation surfacing the `shortStatus` field as the dialog body, and shall retry the request with `force: true` only on user confirmation. An error with `forceAllowed: false`, or any other non-deleted response, shall present a non-retryable error toast and shall not loop.

**IOS-9.9** While rendering grouped worktrees in `WorktreePickerView`, the application shall preserve the order of `repoDisplayName` first-occurrences in the authenticated panes-state snapshot rather than sort the group keys alphabetically, so the mobile picker's repo order matches the user's Mac sidebar order.

**IOS-9.10** When the user presses Return in a mobile Add Worktree name or branch field, the application shall finish editing and keep the draft open for Create. Return in the optional task description shall insert a newline.

**IOS-9.11** While moving between mobile worktrees outside the worktree list, the application shall order pinned agents across projects before temporary worktrees, preserving host order within each region and retaining a flat list for hosts without pin metadata.

**IOS-9.13** When the user taps a mobile worktree's information button, the application shall show its report without selecting the worktree or acknowledging its request; the button shall provide a 44-point touch target.

**IOS-9.14** While a mobile worktree identity is displayed at a narrow width, the application shall keep its name on one line and retain space for the information button.

**IOS-9.15** When mobile worktree creation fails, the application shall remove its temporary row and show the error outside the dismissed form.

**IOS-9.16** While a mobile worktree row is creating, deleting, or opening, the application shall center its progress indicator beside the primary title without moving the title baseline or enlarging the row.

**IOS-9.17** If the mobile Add Worktree sheet has no authenticated paired connection, then the application shall fail its repository list closed instead of reading repositories over unauthenticated HTTP.

**IOS-9.18** When a paired client creates a worktree, the application shall request its host's default agent as the first session unless the request explicitly selects shell-only creation.

**IOS-9.19** When mobile worktree creation selects an existing branch, the application shall preserve its local or remote-only source and resolve an automatic source on the owning host before starting the default agent.

**IOS-9.20** When the selected host for a mobile Add Worktree project fails to load its repositories, the application shall offer Retry for that host and keep host selection available when the project has multiple hosts.

**IOS-9.21** When the user switches hosts in mobile Add Worktree, the application shall preserve the draft, use the selected host's repository and branch source, and ignore superseded repository load results.

**IOS-9.22** While a mobile worktree creation is running, the application shall show its creating row in whichever worktree list is displayed and apply the same auto-selection rules across lists.

**IOS-9.23** When the user goes back from or browses past a mobile worktree list while a creation without an initial prompt is running, the application shall still open the created worktree when it finishes, unless the user opened another worktree or pane meanwhile.

**IOS-9.24** When a paired host cannot recognize project setup, the application shall tell the user to update Graftty on that host.

**IOS-9.25** When a user chooses a paired host that lacks the project in Add Worktree, the application shall preserve the draft on cancellation and use the confirmed checkout and selected agent for creation.

**IOS-9.26** When a host refresh removes the chosen checkout or marks it offline in mobile Add Worktree, the application shall keep the selection and draft, disable Create while the checkout is unavailable, and use that checkout when it returns.

**IOS-9.27** When the user pastes text and images into the mobile Add Worktree prompt, the application shall insert the text at the selection, preserve line breaks, and attach the images in order for the first agent turn.

**IOS-9.28** When the mobile Add Worktree prompt contains images and files, the application shall show them in one horizontal row with a separate removal control for each attachment.

**IOS-9.29** When the user selects a non-default agent in mobile Add Worktree, the application shall keep that explicit provider across repository loads, parent refreshes, form edits, and submission without changing the host's default preference, and shall submit the default path when no override is chosen.

### IOS-10.x

**IOS-10.1** While `scenePhase` is transiently `.inactive`, the application shall preserve active terminal channels so Control Center, app-switcher transitions, and system interruptions do not cause visible reconnect churn. When the scene enters `.background`, the application shall close terminal channels and suspend every paired host connection while keeping live `TerminalPaneView` instances mounted; when the scene becomes active and unlocked, it shall resume transport through the same `SessionClient` and `InMemoryTerminalSession` so foregrounding does not free and remount Ghostty renderers during a QuartzCore transaction.

**IOS-10.2** When `WorktreeDetailView` is active with a multi-leaf layout, the application shall create a live preview `SessionClient` for every leaf so each pane tile renders a real-time preview rather than a static title.

**IOS-10.8** While any terminal session, including a pane preview, has received no output or user interaction for 5 seconds, the application shall reduce that surface's render pace to at most one frame per second while keeping the surface mounted. Quiet-state optimization shall not free and remount a Ghostty surface because QuartzCore may still hold a pending Metal draw for that surface.

**IOS-10.9** When output, input, or a touch arrives while a surface is render-reduced, the application shall restore full render pace immediately.

**IOS-10.10** When a paired host pushes a worktree frame equal to the one the feed already holds, the application shall leave the feed's state unwritten, so views observing it are not redrawn by a repeated frame.

**IOS-10.11** When a view shows a project icon it has already decoded, the application shall reuse the decoded image instead of decoding the icon data again.

**IOS-10.12** While Low Power Mode is on, the application shall draw the worktree header wash without its blurred smear, keeping the watermark and gradient.

**IOS-10.13** While the mobile feed is observing paired hosts, when the host list changes, the application shall start observing only added hosts and stop only removed ones, leaving every other host's stream open even when its label or last-used time changes.

**IOS-10.14** If a connected host never answers the attempt to open its worktree feed, then the mobile application shall close that connection so the next request dials the host again. Other feed failures shall keep the connection.

### IOS-11.x

**IOS-11.1** When the user presses and holds terminal text on mobile, the application shall select the word under the press, show a handle at each end of the selection, and present an edit menu containing Copy, Select All, and Paste when the clipboard holds text or an image, without synthesizing mouse input.

**IOS-11.2** If the user presses and holds a blank region of a mobile terminal with no text nearby, then the application shall present Select All and Paste without creating a selection.

**IOS-11.3** When the user chooses Select All from a mobile terminal menu, the application shall select all terminal text including scrollback and show its handles.

**IOS-11.4** While a mobile terminal has a text selection, the application shall scroll the terminal or checkpoint canvas for one-finger drags outside the selection handles and shall leave the selection unchanged.

**IOS-11.5** When the user finishes dragging a selection handle on mobile, the application shall present the edit menu clear of the selection and its handles.

**IOS-11.6** When the user chooses Copy from a mobile terminal selection menu, the application shall write the selected text to the pasteboard and clear the selection; if nothing is selected, then the pasteboard shall not be modified.

**IOS-11.7** When the user taps outside a mobile terminal selection or presses a terminal control-bar key, the application shall clear the selection without modifying the pasteboard.

**IOS-11.8** When the user taps Paste in the long-press menu, the application shall upload a clipboard image when present, otherwise send non-empty clipboard text as bracketed paste; an empty clipboard shall be a silent no-op.

**IOS-11.9** When pasting clipboard text, the application shall remove embedded paste delimiters and unsafe control characters, preserve tabs and line endings, and send one bracketed-paste frame.

**IOS-11.10** When the user selects or clears text in one mobile terminal pane, the application shall leave the selection of every other pane unchanged.

**IOS-11.11** While a pane is rendered as a worktree-detail preview tile (`IOS-4.10`), the long-press selection menu shall not be installed; tapping the tile shall continue to open the fullscreen pane per `IOS-4.21`. Guaranteed by `.allowsHitTesting(false)` applied to the inner `TerminalPaneView` in `paneContent` — `TerminalInputContainerView`'s long-press gesture recogniser never receives touches. The `onPasteRequested` closure is also left `nil` at the `TerminalPaneView` call site.

**IOS-11.12** When the user taps Paste from the terminal long-press edit menu, the application shall forward the clipboard paste request and re-focus the eligible `UITerminalView` after UIKit's edit-menu dismissal completes, so the dismissal cannot subsequently resign the terminal and leave the user without keyboard control.

**IOS-11.13** When the user presses and holds a displayed HTTP or HTTPS URL on mobile, the application shall offer Open Link, which opens the URL on the device, then an action naming the host, which opens any URL in Chrome on that host, then Copy Link, ahead of its text-selection actions. Pressing ordinary text shall not offer link actions.

**IOS-11.15** When a clipboard image is transferred, the application shall carry bounded image chunks separately from PTY bytes and require a complete, ordered upload before committing the paste.

**IOS-11.16** If an image upload is oversized, incomplete, out of order, or belongs to another request, then the application shall reject it without pasting.

**IOS-11.17** When an image upload completes for the controlling client, the host shall write the image to its clipboard before sending Ctrl+V to that client's attached pane, without sending Enter or restoring the clipboard.

**IOS-11.18** If the host cannot write a clipboard image or the originating attachment loses control or disconnects, then the application shall report failure and shall not send Ctrl+V.

**IOS-11.19** When the user pastes an image to a capable host, the mobile application shall send image control frames, show upload progress until the host replies, and shall not inject image bytes or Ctrl+V into the PTY itself.

**IOS-11.20** If a host lacks the required paste capability (file upload on Linux or clipboard image paste on Mac), then the mobile application shall explain the requirement and shall not send the image or Ctrl+V.

**IOS-11.21** When the user sends Ctrl+V with an image on the mobile clipboard, the application shall upload that image; if the clipboard has no image, then Ctrl+V shall retain its terminal control-byte behavior.

**IOS-11.22** While an image paste awaits host confirmation, the mobile application shall queue subsequent terminal input in order and send it only after a successful confirmation; if image paste fails or the input queue exceeds its limit, then the application shall discard queued input and explain the failure.

**IOS-11.23** When a native terminal long-press or Cmd-click targets a plain or OSC8 link in an unselected terminal without mouse capture after Unicode output and soft wraps, the application shall recognize and route the exact hyperlink target without installing another gesture.

**IOS-11.24** If a terminal link menu outlives its originating session or ownership context, then the application shall discard its Open and Copy actions instead of invoking callbacks for a replacement pane.

**IOS-11.25** While a terminal application captures mouse input or a native selection is active, the application shall retain text-selection actions and omit long-press link actions whose OSC8 target cannot be verified without changing that input state.

**IOS-11.26** When a retained terminal pane detaches its controls, the application shall discard browser callbacks and cached link actions while preserving its renderer and ownership.

**IOS-11.27** When the user double-taps terminal text on mobile, the application shall select that word with handles, and when the user triple-taps, the application shall select that line.

**IOS-11.28** When the system pastes into the terminal while the clipboard holds an image, such as from the keyboard's photo suggestion, the application shall send the image to the pane's host as the Paste menu does, instead of typing the path of a file saved on the device.

**IOS-11.29** When a pasted or dropped file is transferred, the application shall name the file in the upload's begin message and the host shall advertise file uploads separately from image uploads, leaving the image upload's wire form unchanged.

**IOS-11.30** When a file upload completes for the controlling client, the host shall write the file into a fresh private folder under its staging directory and send that client's pane the file's shell-quoted host path and a space as a bracketed paste, without touching the clipboard.

**IOS-11.31** If an uploaded file's name carries path separators, control characters, a leading dot, or no usable characters, then the host shall reduce it to one safe name inside that upload's folder.

**IOS-11.32** When the host stages a file upload, it shall first remove staged uploads older than 24 hours.

**IOS-11.33** If a pane's shell cannot read the host's files, such as a pane relayed from another machine or one running in a dev container, then the host shall not advertise file uploads and shall reject one without writing a file or typing a path.

**IOS-11.34** When the user pastes or drops files on mobile, the application shall upload each file in turn to the pane's host under its own name and remove the copy saved on the device, holding later typing until the host has typed every file's path.

**IOS-11.35** If the pane's host does not accept file uploads or a pasted or dropped file is larger than 10 MB, then the mobile application shall explain why, remove the device copies, and type nothing.

**IOS-11.36** When a paste or drop on the mobile terminal saves files on the device, the application shall hand them to the pane's host instead of typing their device paths, discarding them when no host takes them.

**IOS-11.37** When an upload would exceed the host staging byte or file quota, the host shall evict the oldest complete uploads before writing the new one.

**IOS-11.38** While file and image uploads are in flight, the host shall reserve their declared byte counts against one shared budget until the corresponding buffers are released.

**IOS-11.39** When sending or receiving a paste chunk, the application shall use a typed JSON envelope compatible with the existing file and image upload format.

**IOS-11.40** When mobile pastes a clipboard image into a Linux pane, the application shall upload a named PNG only if the pane advertises file uploads, even when an older runner advertises a clipboard.

### IOS-12.x

**IOS-12.1** When graftty open offers a regular file, the application shall retain a bounded temporary snapshot scoped to the caller's worktree and allow paired clients to retrieve only that offered snapshot in bounded chunks.

**IOS-12.2** When a user opens an offered host file on mobile, the application shall download its bounded snapshot to a temporary local file and reject invalid names and incomplete transfers.

**IOS-12.3** When the user runs graftty open with a file path, the CLI shall send the caller's pane session with the file in its tracked worktree and report request failures.

**IOS-12.4** When graftty open receives an HTTP or HTTPS URL on a directly paired host, the application shall preserve its origin and offer it to mobile with tunnel approval limited to the offered loopback endpoint.

**IOS-12.5** When a mobile browser requests an approved loopback endpoint through its authenticated SOCKS proxy, the application shall relay HTTP bytes through authenticated SSH to the paired host.

**IOS-12.6** If a browser tunnel cannot connect before its deadline, then the application shall fail that browser connection without disconnecting terminal panes sharing the host transport.

**IOS-12.7** When displaying an offered file, the application shall use the sandboxed document viewer for HTML and Markdown, Quick Look for other supported files, and the system sharing interface for other file types.

**IOS-12.8** When graftty open runs in a pane led by GrafttyMobile, or by a paired Mac whose attached client declares that it opens links, the host shall offer its resource to that device; when a local Mac, a Mac without that declaration or another client leads, or no pane session in the worktree is supplied, the host shall open it itself.

**IOS-12.9** When graftty open successfully enqueues a resource, the CLI shall stay quiet without claiming browser completion, and shall propagate host rejection and transport failures.

**IOS-12.10** When a pane offers a local resource, the host shall accept regular non-executable documents and reject links, bundles, scripts, shortcuts and executable files before opening them.

**IOS-12.11** When graftty open offers a resource to a controlling Mac, the host shall disclose its listing and bytes only to that Mac; a file offered to GrafttyMobile shall name no recipient.

### IOS-13.x

**IOS-13.1** While a worktree list shows a project, the application shall show pinned tiles above Needs you, Working, and Recent, with Needs you listing questions and notifications newest first.

**IOS-13.2** While a pinned worktree needs attention on Mac or mobile, the application shall keep its tile in place and also list it in Needs you until attention clears.

**IOS-13.3** While a pinned worktree has a working agent, the application shall keep it in Pinned, so Working holds only temporary worktrees.

**IOS-13.4** When a temporary worktree finishes a routine turn, the application shall list it under Recent and reserve Needs you for explicit requests and notices.

**IOS-13.5** While a worktree is being created, the application shall list it under Working so it stays near the top of the list.

**IOS-13.6** While a row comes from a sleeping host, the application shall list it under Recent rather than Needs you or Working, because its last report says nothing about what is happening now.

**IOS-13.7** While the user is touching or editing a mobile worktree list or a row's report is open, the application shall keep each row in its section and position, then apply any changes on release.

**IOS-13.8** While a mobile ask card has a known time, the application shall state how long ago it asked or was last active in one compact unit, and otherwise shall show no time.

**IOS-13.9** While the compact Projects screen previews worktrees with unread updates, the application shall show up to two with a control for the rest until it is used.

**IOS-13.10** While a finger is on a mobile worktree list, the application shall report it held without claiming the touch, so scrolling, tapping, and swiping keep working.

**IOS-13.11** While a worktree is open on mobile, the application shall show how far it is ahead of and behind its base in the workspace.

**IOS-13.12** While a mobile worktree list shows a row, the application shall preserve the name’s letter case, align any PR number beside the name on the same line, and show no time except the last check in Blocked.

**IOS-13.13** While a mobile worktree list is shown, the application shall offer Edit from a More menu, replace that menu with Done while editing, and provide pull-down search in the combined list and a compact search button in the project toolbar on iOS 26 or later.

**IOS-13.14** When the compact Projects screen appears, the application shall clear any worktree search, because a list opened afterwards would filter by it with its search field hidden.

**IOS-13.15** While the Projects screen lists worktrees needing the user for something other than a question, the application shall name each one's project on its own line above the worktree, so a long worktree name can't crowd it out.

**IOS-13.16** When the user taps a worktree with agents on iPhone whose folder has not been deleted (`LAYOUT-2.344`), the application shall open the agent that most needs them, in the order asking, working, idle, failed, then finished, rather than a list of its agents.

**IOS-13.17** While a terminal is open, the application shall name its worktree and host under the agent's name, because nothing else on that screen says where it is.

**IOS-13.18** While a mobile worktree row offers to remove a merged worktree, the application shall keep the row as tall as it is without that button.

**IOS-13.19** While a terminal is open, the application shall show no activity indicator beside the agent's name, because the terminal itself shows whether the agent is working.

**IOS-13.20** While a worktree's agent has stopped with a question, its ask card shall show the question, the agent's catch-up or else what it last completed, and Explain more shall send the catch-up prompt to that agent's pane and open that pane at once.

**IOS-13.21** While an agent waits at its harness's own prompt rather than a stopped turn, its ask card shall open that prompt's pane, and its Explain more shall open it without typing into it.

**IOS-13.22** While a mobile worktree row shows a status line, the application shall place it directly under the name, with no padding between them.

**IOS-13.23** While iPhone Home has live decisions or unread updates, the application shall group live decisions under each project card in Ready to decide and Needs terminal tiers, fold updates into that project's footer, and keep updates accessible and clearable from the footer.

**IOS-13.24** While agents are working across projects on iPhone, the application shall list them in a dedicated Working tab rather than above projects, including agents in pinned worktrees and multiple working agents in one worktree.

**IOS-13.25** While the iPhone picker displays pinned agents, the application shall use wider tiles with four across at typical phone widths and at most five across on wider layouts.

**IOS-13.26** When the user swipes an iPhone question card to open an identified agent pane, the application shall open that pane and request control when the terminal connects.

**IOS-13.27** When a question-card drag ends with more vertical than horizontal displacement or its projected endpoint crosses the origin, the application shall leave the card in place and preserve terminal control.

**IOS-13.28** While a mobile worktree row offers removal, the application shall center the trash icon in the recessed corner on Needs you cards and align it to the trailing edge on other rows.

**IOS-13.29** When the user deletes or dismisses a worktree from its row or tile on iPhone or iPad, the application shall anchor the confirmation to that row (or its trailing trash icon when shown) or tile, and to no other row, including a same-path worktree on another host.

**IOS-13.30** While a mobile worktree delete confirmation is open, the application shall keep its row in its section and position through live activity updates.

**IOS-13.31** When a mobile pinned tile is tapped while its relayed worktree is available, the application shall navigate to the worktree through the paired intermediary.

**IOS-13.34** While the phone shows one agent on stage and an offstage agent asks for user input outside the request assigned to the stage's banner, the application shall show a chip naming the offstage agent. When the user taps the chip, the application shall put that agent on stage.

**IOS-13.35** While the phone shows an agent workspace, the application shall open one sidebar from the header's sidebar button, holding the worktree's purpose, a card for every agent, the new-agent tile and Terminal, and shall offer no second agent switcher on the agent's name.

**IOS-13.36** When the user deletes a merged mobile worktree whose row shows the trailing trash icon, the application shall anchor the confirmation popover to that trash icon rather than the whole row.

**IOS-13.37** When the user triggers worktree deletion or stale entry removal from a mobile row's trailing swipe action, the application shall keep the confirmation popover presented until the user confirms or cancels it.

**IOS-13.38** While a mobile worktree needs attention, the application shall place large artwork at the trailing edge of an icon-tinted Liquid Glass card and keep the name and summary on the leading side.

**IOS-13.39** While a mobile worktree appears in Recent, the application shall show its drawing at full opacity to the left of its name, sized to 42 by 28 points in the iPad sidebar and 46 by 31 points in the phone list.

**IOS-13.40** While a mobile project is open, the application shall offer Add worktree above the pinned shelf and show the worktree list without row dividers or opaque section bands.

**IOS-13.41** While mobile shows a blocked worktree row, the application shall show the last verified check beside the heading or beneath it on narrow screens, the waiting condition aligned below the name, and any check failure or latest result on a separate line.

**IOS-13.42** When a search matches a blocked worktree’s condition or latest check message, the application shall include that worktree in the results.

**IOS-13.43** While All Projects shows a question in Needs you, the application shall include the worktree heading and question alongside its artwork, retaining the age, catch-up, Explain more and Open controls.

**IOS-13.44** When the user chooses Show report on an All Projects question, the application shall present that worktree’s report.

**IOS-13.45** While a Blocked row shows a wait and a distinct check result at the default text size without extra controls, the application shall fit it in 72 points on both iPad and iPhone.

**IOS-13.46** While the mobile Home hub classifies waiting worktrees, the application shall separate structured or preview-referenced stopped-turn decisions into Ready to decide, place open-ended and harness prompts in Needs terminal, fold asks older than six hours into Older, and exclude non-blocking notices from the live decision count.

**IOS-13.47** While the mobile Home hub lists projects, the application shall preserve pinned project order, cap each project to three live decisions in All mode while prioritizing Ready to decide and pinned worktrees, and filter to matching projects and uncapped matching items when Quick, Preview, or Terminal is selected.

**IOS-13.48** When the user snoozes a mobile Home decision, the application shall persist the snooze across reloads until its deadline and shall immediately unsnooze the worktree if a newer question occurrence arrives.

**IOS-13.49** When a compact iPhone terminal is opened directly from Home, navigating back shall return to Home rather than to that project's worktree list.

**IOS-13.50** When the user swipes left on a waiting mobile worktree row and taps Clear, the application shall dismiss its current attention without opening, deleting, or unpinning the worktree.

**IOS-13.51** While iPhone Home displays a project card, the application shall show exactly one disclosure chevron in its header.

**IOS-13.52** When the user taps a named attachment on an iPhone Home decision, the application shall open that preview directly, leave the question pending on dismissal, and open the decision separately when the question is tapped.

**IOS-13.53** When the user touches and holds a linked worktree row or pinned tile on mobile, the application shall offer Pin Worktree for an unpinned worktree on disk or Unpin Worktree for a pinned one, unless creation or deletion is in progress.

**IOS-13.54** When the viewer moves between worktrees or hosts on GrafttyMobile, the application shall keep the unsent draft of each agent tab with that tab alone.

## IPAD — iPad Layout

### IPAD-1.x — Root Layout and Sidebar

**IPAD-1.1** When `horizontalSizeClass == .regular`, the iPad application shall render `IPadRootLayout` (two-column tiled split view) in place of the compact-width `NavigationStack`.

**IPAD-1.3** While `IPadRootLayout` is presented, the sidebar shall render `WorktreeListContent` extracted from `WorktreePickerView`, preserving `WorktreePickerGrouping`, swipe actions, PR badges, and attention cards.

**IPAD-1.4** When the user opens a pane from an attention request at iPad regular width, the application shall set `MobileAppModel.focusedPaneId` to that leafs `sessionName` without pushing a new navigation stack frame.

**IPAD-1.5** While `IPadRootLayout` is presented, the sidebar's row text (worktree name, secondary branch label, type icon for closed/creating/deleting states, pane `↳` arrow and pane title, section titles, and the Section repository header) shall be colored from `appState.theme` rather than system label colors, sharing the same opacity ladder the Mac sidebar applies via `GhosttyThemeColors.sidebarPrimaryText`/`sidebarSecondaryText`/`sidebarDimIcon`/`sidebarStaleText`/`paneArrow`/`paneTitle`.

**IPAD-1.6** While `IPadRootLayout` is presented, the sidebar and detail shall render side-by-side as a permanent two-column layout (tiled two-column split view with an initial `columnVisibility` of `.all`) rather than the system's overlay default, mirroring the Mac sidebar's always-visible behavior.

**IPAD-1.7** While `IPadRootLayout`'s detail column is rendering a session via `SingleSessionView`, the application shall keep the terminal edge-to-edge (`.ignoresSafeArea()`) but render the navigation bar with a transparent background (`.toolbarBackground(.hidden, for: .navigationBar)`) instead of hiding it. The system-provided sidebar-toggle button then floats over the terminal — preserving full terminal height while keeping a way to re-show a collapsed sidebar. The iPhone compact path keeps the existing fullscreen chrome (hidden navigation bar).

**IPAD-1.8** While `IPadRootLayout` is presented, the application shall apply the shared `themedSidebarSurface(_:)` view modifier (defined in `GrafttyProtocol`) to the sidebar container so the host's ghostty `sidebarBackground` (a ±6% luminance shift of the terminal background) reads through a transparent `List`, and shall apply `.preferredColorScheme(theme.isDark ? .dark : .light)` to the layout so the system-rendered sidebar-toggle button picks contrast that matches the sidebar's text color. The Mac sidebar consumes the same `themedSidebarSurface` helper, single-sourcing the surface treatment.

**IPAD-1.9** The sidebar row contract shall be the cross-platform `WorktreePanes` (in GrafttyProtocol): both the Mac sidebar (via the shared `WorktreePanes(entry:repo:inputs:)` projection in GrafttyKit, also used by the published Mac and Linux snapshots) and the iPad sidebar (received from the authenticated panes-state channel) flatten onto the same shape — state, displayName, displayBranch, isMainCheckout, prBadge, stats (with baseRef), attentionText, pane layout. The state-icon mapping (`running=green`, `stale=yellow`, otherwise `sidebarDimIcon`) is single-sourced as `GhosttyThemeColors.worktreeStateIcon(_:)` and consumed by both targets. `WorktreeWireState.hasOnDiskWorktree` mirrors the Mac `WorktreeState.hasOnDiskWorktree` so cross-platform sidebar code can gate on-disk-only behavior without referring to the server-only enum.

**IPAD-1.10** While the iPad workspace is presented, the application shall respect the top and horizontal safe-area boundaries, extending only beneath the bottom home indicator so navigation controls cannot cover tabs or overlap the sidebar.

**IPAD-1.11** When the sidebar is collapsed (`MobileAppModel.columnVisibility != .all`) and any live paired host's worktree carries attention (worktree-scoped `attentionText`, any pane leaf with `attentionText`, or an unseen agent stop), the application shall surface a red attention dot in the detail column's leading toolbar position next to the system sidebar-toggle button — so a user with a hidden sidebar sees something needs review without re-opening it. The dot is derived from the shared feed's live rows on every render.

**IPAD-1.12** While `IPadRootLayout` is presented, the sidebar shall render a 1pt trailing border at `appState.theme.foreground.opacity(0.15)` along its leading-of-detail edge so the column boundary reads as a thin divider, matching the Mac sidebar's automatic `NSSplitView` divider. The overlay ignores safe areas so the border runs the full sidebar height including under the nav bar and home indicator.

**IPAD-1.13** While `IPadRootLayout` is presented, each worktrees row and its status line shall be packed into a single `List` row with explicit compact row insets and `.listRowSeparator(.hidden)`.

**IPAD-1.15** While the iPad sidebar displays a worktree, the application shall keep its heading on one line without repeating a differing branch or a retained report beneath it.

**IPAD-1.16** While a worktree is selected on iPad, the application shall highlight its whole sidebar group and keep the agent on stage unchanged when the worktree row is tapped again.

**IPAD-1.17** When an authenticated panes-state snapshot still contains the selected worktree but its layout no longer includes `MobileAppModel.focusedPaneId`'s session name, the application shall reset `focusedPaneId` to the first leaf of the worktree's current layout (or nil if the worktree has no panes).

**IPAD-1.18** While an iPad detail `SingleSessionView` renders with `isFullScreen == false` to preserve the split-view sidebar toggle, ownership controls shall remain independent of that visual mode. A fullscreen-role mobile client that is currently a follower or ownerless shall still expose Take Control in the detail column.

**IPAD-1.19** While the iPad sidebar shows worktree rows, the application shall align both edges of the Needs you and Blocked cards with the pinned tray, leaving six points on each side.

**IPAD-1.20** While `IPadRootLayout` is presented, iPad shall paint the terminal theme background behind the sidebar while keeping terminal content bounded to the detail column.

**IPAD-1.21** While iPad navigation has less than 1100 points of available window width, the application shall use the icon rail without overwriting the user's expanded-rail preference.

**IPAD-1.22** While the iPad split-view sidebar has a compact column size class, the application shall retain the project rail and select projects within the sidebar rather than push compact navigation destinations.

**IPAD-1.23** When a host publishes or renders a worktree row, the application shall project it through the one shared WorktreePanes projection, sending a pane layout only for a running worktree unless the Mac sidebar asks to keep a stopped worktree's saved layout, and dropping divergence stats for a worktree without an on-disk checkout.

**IPAD-1.24** While the iPad layout displays a paired host, the application shall apply the host's pushed panes-state frames to the shared worktree state from outside the split view's columns, so that state stays current while the sidebar list is off screen.

**IPAD-1.25** When the iPad layout starts observing a paired host's pushed panes-state frames, the application shall recompute the shared worktree state from the first frame even if its rows equal state seeded before observation.

**IPAD-1.26** When the iPad layout applies a pushed panes-state frame whose rows equal the shared worktree state, the application shall leave the shared rows unwritten, so views observing them are not invalidated by a repeated frame.

**IPAD-1.27** When a phone's retained RootView enters or resizes in the regular-width mobile split layout, the application shall use the current safe-area width and render the retained sidebar visibility.

**IPAD-1.28** When the regular-width mobile sidebar is collapsed or has no host content, the application shall preserve the remembered expanded sidebar width through the persistence debounce.

**IPAD-1.29** While a measured regular-width mobile sidebar width waits in the persistence debounce, the application shall keep the remembered width until the debounce elapses.

**IPAD-1.30** When MobileAppModel is constructed with an injected UserDefaults suite, the application shall read and write the nested sidebar navigation state through that same suite rather than the standard defaults.

**IPAD-1.31** While an iPad workspace is visible, the application shall title the navigation bar inline with the worktree's name and, on iPadOS 26, its PR and Git divergence as the subtitle, on its emoji wash, offer its agents from the title menu, keep the agent gallery directly under the navigation bar, gather the sidebar toggle, previews, the focused pane's browser, the terminal drawer toggle, and split actions in one toolbar group, show no drawer bar while the drawer is closed, and show Back to worktrees only while the sidebar is hidden.

**IPAD-1.32** While an iPad workspace is visible, the application shall show worktree history Back and Forward buttons to the left of the worktree name, enabled only when a visited worktree is available in that direction.

**IPAD-1.33** While the app shows worktrees from several paired hosts, the application shall merge their rows and projects, show cached rows for disconnected hosts with wake details, and keep each row tied to the host that delivered it.

**IPAD-1.34** While a different host's worktree is selected, the application shall leave shared worktree state alone when other hosts push frames.

**IPAD-1.35** While the iPad sidebar displays a worktree, the application shall draw its name at 13 points, smaller than the 15 points used on iPhone, so the sidebar fits more.

**IPAD-1.36** When the user returns to a worktree, the application shall focus the tab last selected in that worktree's workspace rather than the worktree's first pane.

**IPAD-1.39** While an iPad workspace is visible on iPadOS 26, the application shall leave the worktree's purpose out of the navigation subtitle, because the sidebar's purpose block shows it.

**IPAD-1.40** While an iPad stage pane has no header and its controls are in the toolbar, the application shall reserve no row above the pane, so the stage starts level with the sidebar column.

**IPAD-1.41** When the user taps the sidebar button in the iPad toolbar, the application shall show the agent sidebar when it is hidden and hide it when it is shown, and the toolbar shall hold no new-agent button, because the sidebar holds the new-agent tile.

**IPAD-1.42** When the user taps the collapsed-sidebar attention dot, the application shall route to the next pending worktree across every live paired host, the same hosts the dot reflects, rather than only the selected host's worktrees.

**IPAD-1.43** When the user taps the collapsed-sidebar attention dot while a worktree is selected, the application shall continue after the selected host's row, even when another host has a worktree at the same path.

**IPAD-1.44** When a notification, recent pane, or context link resolves from a separate snapshot, the application shall open the resolved target and show the selected host's live rows by its next frame, even if that frame repeats.

**IPAD-1.45** When the regular-width mobile split layout mounts cold, the application shall settle its committed split geometry within a bounded layout pass budget without detaching the root controller.

**IPAD-1.46** While the iPad sidebar displays unselected Recent rows, the application shall show the host's sidebar background through each row and its insets.

### IPAD-2.x — Multi-Pane Detail View

**IPAD-2.1** While a worktree is selected and the iPad layout is regular-width, the detail column shall render device-local tabs, splits, and a terminal drawer over the worktree's complete host session inventory.

**IPAD-2.2** When `MultiPaneDetailView` renders a `.split(.horizontal, ratio, left, right)`, the application shall render an `HStack` with the two children proportionally sized by `ratio` and a draggable `Divider` between them.

**IPAD-2.3** When `MultiPaneDetailView` renders a `.split(.vertical, ratio, left, right)`, the application shall render a `VStack` with the two children proportionally sized by `ratio` and a draggable `Divider` between them.

**IPAD-2.4** When `MultiPaneDetailView` renders a `.leaf(sessionName, …)`, the application shall render a `PaneLeafView` that owns its own SSH terminal session channel (one `TerminalSessionClient` per visible leaf over the shared `RemoteHostConnection`).

**IPAD-2.5** While an iPad pane-layout leaf is not the display owner and the authoritative grid's column count exceeds the leaf's allotted width at the configured (iOS-scaled) font size, the application shall apply the same exact-grid canvas policy as `IOS-5.6` (per-leaf), initially fitting each leaf's canvas to the full leaf width before any local presentation zoom.

**IPAD-2.6** While a focused pane exists in the iPad split tree, the application shall apply the same Ghostty `unfocused-split-fill` and `unfocused-split-opacity` dimming treatment as the Mac to every other live pane, without drawing an iPad-only focus outline. When no pane is focused, no pane shall be dimmed.

**IPAD-2.7** When the user drags an iPad workspace divider, the application shall persist the ratio in its device-local split tree without sending an RPC to the host or resetting the ratio when tabs change.

**IPAD-2.8** While the regular-width iPad detail is visible, the application shall keep workspace tabs and terminals below navigation chrome, extend the terminal tree to the bottom detail-column edge, and respect the sidebar boundary.

**IPAD-2.9** While the iPad detail toolbar offers Split Left, Split Right, Split Up, and Split Down, each button shall use a directional inset-filled rectangle whose filled half indicates where the new pane will be created, matching the Mac terminal context menu rather than using one indistinguishable axis-only icon per opposing pair.

**IPAD-2.10** While the regular-width iPad detail renders a split tree, the application shall observe keyboard frame changes once for the whole tree and derive each embedded pane's keyboard visibility from that shared observation, including a pane mounted while the keyboard is already visible.

**IPAD-2.11** While iPad panes are mounted, the application shall retain each pane's client independently of the recent-pane cache limit and shall reuse the client after its view is hidden.

**IPAD-2.12** When mobile opens or restores a workspace, the application shall make its focused live session visible in the device-local layout before routing input.

**IPAD-2.13** When the user navigates spatially on iPad, the application shall use selected device-local tabs and the visible terminal drawer without changing the host inventory.

**IPAD-2.14** When an iPad split divider is resized, the application shall persist its device-local ratio through tab selection and workspace restoration.

**IPAD-2.15** When the remembered compact agent is no longer live, the application shall return from a terminal to a surviving agent or omit the Back to agent action.

**IPAD-2.16** When an iPad terminal moves between the drawer and a split group, the application shall preserve its identity and restore the prior canvas focus when the drawer hides.

**IPAD-2.17** When the iPad terminal drawer is resized, the application shall persist its height per host and worktree and keep the rendered height within the available viewport.

**IPAD-2.18** While mobile displays agent tabs or its compact agent picker, the application shall distinguish waiting, failed, and finished awaiting cleanup without treating a viewer disconnect as assignment completion.

**IPAD-2.19** When another device adds sessions to an observed worktree, the application shall preserve the iPad's selected tabs, selected terminal, and drawer visibility until a local focus request selects a new session.

**IPAD-2.20** While an iPad workspace is selected, the application shall retain every visited live tab's renderer beyond the recent-pane cache limit and release closed sessions and inactive workspace retention.

**IPAD-2.21** When switching iPad workspaces, the application shall release excess cached clients from the inactive workspace even when the new workspace contains unvisited tabs.

**IPAD-2.22** When a compact workspace opens Terminal, the application shall present its shells separately from the selected agent, reuse the selected live shell, and create one shell only when none exists.

**IPAD-2.23** When a user dismisses Terminal during shell creation, the application shall retain the resulting shell without reopening the sheet or launching a duplicate.

**IPAD-2.24** While a compact Terminal sheet is visible, the application shall reserve only the keyboard overlap within its safe content bounds.

**IPAD-2.25** While a compact worktree has no agent with a presentable session, the application shall present its terminal panes full screen without the agent bar, the Terminal sheet, or the agent placeholder.

**IPAD-2.26** While a compact agent workspace shows the software keyboard, the application shall keep the terminal above the keyboard and place its key accessory bar directly against the keyboard.

**IPAD-2.27** While a compact agent workspace is shown, the application shall open its shells from Terminal in the sidebar's top row instead of reserving a button in the top-right controls or a bottom bar, and shall open that sidebar only from the header's sidebar button, not from the agent's name.

**IPAD-2.28** While an iPad workspace is visible, the application shall keep the agent gallery's tiles below the navigation bar and let selecting a tile change the focused terminal.

**IPAD-2.29** While the compact Terminal sheet has a mounted shell, the application shall show its display name beside the switcher icon, expose the full name to accessibility, and mark only that session as selected in the picker, including after switching shells or reconciling a removed shell. Long names shall leave the new-shell and close controls usable.

**IPAD-2.30** When a user picks an agent that is off stage from the iPad title menu, the Context drawer, or the Chat / Terminal switch on its card, the application shall put the agent in the focused stage pane, keep the other panes, and return a shell the change hides to the terminal drawer.

**IPAD-2.31** When the user picks a completed agent from the title menu, the application shall focus its retained conversation without requesting terminal input.

**IPAD-2.32** When the user cycles focus between iPad panes, the application shall follow the visible device-local pane order, including completed agents on stage.

**IPAD-2.33** When iPad switches hosts, the application shall discard the previous host's pending pane commands and optimistic close projections.

### IPAD-3.x — Focused-Pane Toolbar

**IPAD-3.1** When `MultiPaneDetailView` has a focused leaf and the soft keyboard is hidden, the application shall expose a focused-pane toolbar containing Split Right, Split Down, Split Left, Split Up, Swap, and Close controls.

**IPAD-3.2** When the soft keyboard becomes visible, the application shall hide the `FocusedPaneToolbar` and yield its position to the terminal control bar.

**IPAD-3.3** When the user taps Split Right, Split Down, Split Left, or Split Up in the toolbar, the application shall send a `pane_control` RPC with `type: "split"`, `target` set to the focused leaf's `sessionName`, and `direction` set to `"right"`, `"down"`, `"left"`, or `"up"` respectively.

**IPAD-3.4** When the user taps Close in the toolbar, the application shall send a `pane_control` RPC with `type: "close"` and `target` set to the focused leaf's `sessionName`.

**IPAD-3.5** When the user taps Swap in the toolbar, the application shall send a `pane_control` RPC with `type: "swap"`, `source` set to the focused leaf's `sessionName`, and `target` selected per the swap-target policy resolved in milestone M7 (see design doc §12 Open Question #3).

**IPAD-3.6** When a `pane_control` RPC returns `409 Conflict`, the application shall not present an error toast and shall rely on the next `panes_state` snapshot to reflect actual server state.

**IPAD-3.7** While an iPad focused pane is available, the detail toolbar shall expose split actions for right, down, left, and up; when no pane is focused, split actions shall be disabled.

### IPAD-4.x — Live-Channel Budget

**IPAD-4.1** While the iPad layout is presented, the application shall cap concurrent open `terminal` channels at 8 leaves across all visible panes.

**IPAD-4.2** When opening a new `terminal` channel would exceed the IPAD-4.1 cap, the application shall close the least-recently-focused open `terminal` channel and render its leaf as an `IdleSnapshotView` placeholder.

**IPAD-4.3** When the user taps an `IdleSnapshotView` placeholder leaf, the application shall open a fresh `terminal` channel for that leaf, potentially evicting a different least-recently-focused leaf per IPAD-4.2.

**IPAD-4.4** When a leaf is closed (via `pane_control: close` or removed from a `panes_state` snapshot), the application shall close its `terminal` channel and drop it from the LRU budget.

### IPAD-5.x — Background and Foreground Lifecycle

**IPAD-5.1** When the application enters the background, the application shall close all `terminal` channels, close the `panes_state` channel, and tear down the `DirectSSHHostConnection`.

**IPAD-5.2** When the application foregrounds and the biometric gate is satisfied, the application shall rebuild the DirectSSHHostConnection over Tailcat, completing a fresh SSH userauth before opening any channel.

**IPAD-5.3** When the application foregrounds, the application shall re-open the `panes_state` channel before re-opening any `terminal` channel, so the splittree shape is current before deciding which leaves to attach.

**IPAD-5.4** When a previously-focused leaf is no longer present in the foreground-fresh `panes_state` snapshot, the application shall surface a "Pane no longer running" banner on the detail column with a "Back to sidebar" action.

### IPAD-7.x — Compact-Width Fallback

**IPAD-7.1** When `horizontalSizeClass == .compact`, the application shall render the existing compact `RootView` flow (NavigationStack: HostPicker → WorktreePicker → SingleSessionView) without any iPad layout components.

**IPAD-7.2** When `horizontalSizeClass` transitions between `.regular` and `.compact`, the application shall preserve `selectedHostId`, `selectedWorktreePath`, and `focusedPaneId` so the user lands on the equivalent leaf in the new layout.

### IPAD-8.x

**IPAD-8.1** When the user presses Ctrl+Option+Tab on iPad and another selectable worktree has attention or an unseen agent stop, the application shall select the next attention-carrying worktree in cyclic sidebar order.

**IPAD-8.2** When no other iPad worktree has attention, Ctrl+Option+Tab and Ctrl+Option+Shift+Tab shall cycle through selectable worktrees in sidebar order.

**IPAD-8.3** When resolving iPad worktree navigation, the application shall skip stale, creating, and deleting worktrees even when they carry attention.

**IPAD-8.4** When resolving iPad attention-first worktree navigation, the application shall count pane-scoped attention while excluding the currently selected worktree.

**IPAD-8.5** When an iPad terminal opens as a follower, the application shall preserve the current owner through display updates and terminal-generated replies until user input or an explicit Take Control action requests ownership.

**IPAD-8.6** When no current iPad worktree is selected, forward Ctrl+Option+Tab shall start before the first selectable worktree and reverse Ctrl+Option+Shift+Tab shall start after the last selectable worktree.

**IPAD-8.7** iPad fixed worktree navigation commands shall be registered in both command projections even when zero or one target exists, reserving their chords while execution is a no-op.

**IPAD-8.9** When a terminal pane remounts with zero pending focus requests (all prior requests already honored and consumed), the application shall not call becomeFirstResponder, so a keyboard the user dismissed is not re-summoned by idle-snapshot swaps or other view recreations.

**IPAD-8.10** When a worktree or pane is selected at compact width, from the compact picker or a worktree context link, the application shall not add a terminal focus request to the shared app state, because only the regular-width detail column consumes those requests.

### IPAD-9.x

**IPAD-9.1** When iPad selects or refreshes a paired Mac, it shall consume the host-resolved Ghostty keybindings from the authenticated `hostPresentation` response, decode raw action-name keys for forward compatibility, and expose only known `GhosttyAction` chords through `GhosttyKeybindBridge`.

**IPAD-9.2** iPad command routing shall map only GhosttyCommandRegistry.iPadSupportedActions to executable iPad command kinds; unsupported Ghostty actions such as toggle_split_zoom shall not be routed or registered.

**IPAD-9.3** iPad shall always reserve fixed pane and worktree navigation chords; host tab-action chords remain reserved when their bridge is available, while disabled split, close, and directional commands are omitted.

**IPAD-9.4** Directional iPad pane-focus commands shall use the same spatial split-tree semantics as Mac TERM-7.3: nearest matching-axis ancestor, opposite subtree near-edge descent, and no wrapping for unrelated directions.

**IPAD-9.5** Previous-pane and next-pane iPad commands shall traverse PaneLayoutNode leaves in stable in-order layout order with wrapping; a single pane or unknown current pane shall be a no-op.

**IPAD-9.6** iPad shall project every winning app-level navigation candidate to responder-chain UIKeyCommands with the same stable identities and semantic execution as scene commands.

**IPAD-9.7** If authenticated `hostPresentation` is unavailable or cannot be decoded, iPad shall fall back to the bundled Ghostty default keybindings instead of an empty bridge.

**IPAD-9.8** The bundled Ghostty default keybinding table shall mirror the defaults reported by ghostty +list-keybinds --default for every iPad-supported action, leaving new_split:left and new_split:up chordless because Ghostty ships no default binding for them.

**IPAD-9.9** The `TerminalInputContainerView` in the active iPad terminal responder chain shall publish app-level Ghostty shortcuts as priority `UIKeyCommand`s for system arbitration and discoverability, and shall install itself as `UITerminalView`'s hardware-input delegate so the actual first responder dispatches the same enabled command candidates before Ghostty consumes raw presses. It shall publish priority correction commands only for Return, quote, Escape, and Tab, handle Ctrl-letter corrections through the delegate without adding 26 discoverability commands, synchronously request a UIKit menu-system rebuild whenever effective command metadata changes, and prefer an app-level shortcut on an exact chord collision. Every other unmatched terminal hardware key shall remain owned by `UITerminalView`.

**IPAD-9.10** Fixed Graftty pane and worktree chords shall be provenance-independent, host tab-action chords shall be additional when noncolliding, and both SwiftUI and responder projections shall use the same normalized input-and-modifier collision winners with precedence fixed worktree over fixed pane over host.

**IPAD-9.11** The iPad command list shall name each command once, and iPad shall still perform every additional shortcut the paired Mac assigns to a listed command.

## WATCH — Apple Watch companion

### WATCH-1.x — Watch inbox and replies

**WATCH-1.1** When Apple Watch receives an attention snapshot, the application shall preserve each question's host, worktree, context, choices, and exact reply target across encoding and decoding.

**WATCH-1.2** If refreshing the watch inbox fails, then the application shall retain the last snapshot and show the failure instead of showing an empty inbox.

**WATCH-1.3** When a watch reply is accepted by the host, the application shall mark that exact question as sent and prevent another submission while allowing a later question in the same worktree to be answered.

**WATCH-1.4** While a watch reply awaits host acknowledgement, the application shall prevent duplicate submissions even when snapshots temporarily omit the question, and show Sent only after the host accepts the answer.

**WATCH-1.5** If a watch card is obsolete, cannot accept a text answer, or has a blank reply, then the application shall refuse to submit it.

**WATCH-1.6** If the host rejects a watch reply, then the application shall preserve the question and display the host's failure without marking the answer sent.

**WATCH-1.7** When a newer watch inbox snapshot has arrived, the application shall ignore an older snapshot that finishes later.

**WATCH-1.8** If an attention snapshot exceeds the watch transfer budget, then the application shall keep the newest cards within the budget and report the number of omitted requests.

**WATCH-1.9** When a watch question is answered, the application shall use the same 60000-byte encoded request budget on both devices and report an oversized reply before sending it.

**WATCH-1.10** When only pane titles or the update time change, the iPhone shall not push a new watch snapshot, so animated agent titles cannot repeatedly wake Apple Watch.

**WATCH-1.11** When the watch receives a duplicate or older snapshot, the application shall skip replacing and persisting the inbox while accepting changed content at the same timestamp.

**WATCH-1.12** While the watch is inactive, dimmed, disconnected or within 15 seconds of a successful inbox refresh, the application shall suppress automatic refreshes without delaying manual requests.

**WATCH-1.13** When the phone reconnects while an inbox refresh is pending, the watch shall wait for that request and retry once if it fails and the view is still active.

**WATCH-1.14** While Watch Home lists decisions, the application shall list all current answerable questions by host and project with choices first and place terminal prompts in a separate section.

**WATCH-1.15** When Watch Home receives notices or questions at least six hours old, the application shall collect older answerable questions under Older and show notices separately, excluding both from the inbox count.

**WATCH-1.16** When a Watch Home filter is selected, the application shall show matching current requests and retain the counts for answerable questions and terminal prompts.

**WATCH-1.17** While viewing a Watch request, the application shall offer preset and custom answers only for a current, replyable question and replace the controls with progress or acknowledgement during and after delivery.

**WATCH-1.18** When the host accepts a Watch answer, the application shall remove that question from the ledger and offer the next current unanswered question, skipping older items, notices and terminal prompts.

**WATCH-1.19** If worktree artwork exceeds the Watch transfer budget, then the application shall retain requests and terminals before thumbnails and keep the fallback glyph and wash when space permits.

### WATCH-2.x — iPhone relay

**WATCH-2.1** When a paired iPhone projects a worktree's stopped question for Apple Watch, the application shall include its context and choices and preserve the host-validated occurrence and asking pane for replies.

**WATCH-2.2** If a watch reply's host, question, occurrence, or pane no longer matches a fresh authenticated snapshot, then the iPhone shall refuse the reply before delivering it.

**WATCH-2.3** While an attention request belongs to a harness permission prompt, the watch shall display the request without offering a text reply; resumed agents and routine recaps shall not appear as questions.

**WATCH-2.4** If a paired host becomes unavailable, then the iPhone shall retain its last watch questions with an unavailable label, remove forgotten hosts' questions, and avoid repeating a worktree delivered by a live route.

**WATCH-2.5** While the phone foreground or any enabled watch request needs a host connection, the application shall share its connection coordinator and keep access until the final consumer releases it.

**WATCH-2.6** When watch access is disabled or a watch request expires, the application shall release that request's connection lease without closing connections still needed by the foreground or another request, and shall refuse disabled or cancelled requests.

**WATCH-2.7** When a phone window reports a host whose pairing was removed, the phone shall exclude that host's cached questions and terminals from watch updates.

**WATCH-2.8** When a worktree has an unread notice, the watch shall show the notice text without offering a reply.

**WATCH-2.9** While pane title changes are withheld from Apple Watch, the iPhone shall keep the latest pane titles for its next watch snapshot, including the retained terminals of a host that becomes unavailable.

**WATCH-2.10** When the iPhone session activates, the application shall publish a missing or changed watch snapshot and skip an equivalent application context.

**WATCH-2.11** When projecting Watch Home, the application shall keep same-named projects distinct and classify non-question notifications as updates while retaining provider prompts as terminal decisions.

**WATCH-2.12** When projecting a worktree for Apple Watch, the application shall use its effective drawing, emoji or project identity and derive the wash from the same palette as the app header.

### WATCH-3.x — Terminal viewing

**WATCH-3.1** When a paired client reads terminal output, the host shall resolve the pane within the requested running worktree and read at most 200 recent lines without sending input, resizing the terminal, or acknowledging attention.

**WATCH-3.2** If terminal output exceeds the watch text budget, then the host shall retain the newest complete UTF-8 characters within 24000 bytes.

**WATCH-3.3** When a watch terminal refresh succeeds, the application shall display the returned output for the selected pane and retain it with an error if a later refresh fails.

**WATCH-3.4** While a watch terminal read is pending, the application shall prevent overlapping reads and ignore its result after the terminal view stops or the returned pane does not match.

**WATCH-3.5** When the watch browses terminals, the iPhone shall include running panes even without a question, link attention cards to their asking pane, and refuse terminal reads whose host, worktree, or pane is no longer present.

**WATCH-3.6** When terminal text is requested through a paired relay, the application shall translate both worktree and pane aliases to the owning host and refuse a pane from another worktree.

**WATCH-3.7** While an interactive watch terminal is visible and connected, the application shall poll changing output every three seconds after completion, slow down on repeated output or failures and resume normal polling when output changes.

### WATCH-5.x — Direct Mac access

**WATCH-5.1** When the iPhone is unreachable, the watch shall refresh enrolled Macs over HTTPS and keep unavailable hosts’ cached questions marked as stale.

**WATCH-5.2** If delivery through the phone is uncertain, then the watch shall never automatically submit the reply through a second route.

**WATCH-5.3** If a direct refresh fails, then the watch shall preserve its last update, permit a manual retry and discard results after access is disabled.

**WATCH-5.4** When the watch uses a direct grant, the application shall authenticate and encrypt each request and bind the response to that request and grant.

**WATCH-5.5** When an enrolled watch replies directly, the Mac shall check the current host, question, occurrence and pane and deliver an accepted answer only once across retries.

**WATCH-5.6** If the paired iPhone loses trust, either required capability, or its direct grant, then the Mac shall refuse watch requests before reading or changing worktree state.

**WATCH-5.7** When a newer phone policy removes a Mac or disables the Watch, the watch shall discard the corresponding direct grants even if its inbox was refreshed more recently.

**WATCH-5.8** When the iPhone is unreachable, the watch shall send replies and terminal reads only to the enrolled Mac for the selected target.

**WATCH-5.9** When direct access is configured, the Mac shall accept sealed Watch POST requests on a dedicated loopback listener and reject other routes.

**WATCH-5.10** When using a gateway, the Watch shall send only opaque route and grant identifiers with an encrypted request and accept only the matching encrypted response.

**WATCH-5.11** When registering Watch access, the Mac shall send only a dedicated address, route, grant ID and expiry to the authenticated relay and require a 204 response.

**WATCH-5.12** When a trusted phone requests a gateway grant, the Mac shall preserve an existing grant until successful registration and discard pending and active access on revocation.

**WATCH-5.13** When the gateway opens a stream, the Mac shall handle one encrypted Watch request on the stream and close after sending the response.

**WATCH-5.14** While the iPhone is unreachable and direct access is available, the active undimmed Watch shall allow inbox updates and one terminal snapshot without automatic terminal polling.

**WATCH-5.15** When the transport switches during a pending terminal read, the Watch shall wait for it to finish before requesting a direct snapshot.

**WATCH-5.16** If a phone withdrawal predates a direct inbox, then the Watch shall discard withdrawn hosts’ cached questions and terminals while preserving newer data for remaining hosts.

**WATCH-5.17** When a newer phone snapshot arrives during a direct refresh, the Watch shall preserve it after the direct request finishes.

**WATCH-5.18** If a reply exceeds the Mac’s 2000-character limit, then the Watch shall reject the reply before transmission.

## TEAM — Agent Teams

### TEAM-1.x — Settings & Enablement

**TEAM-1.1** When Graftty starts, the application shall make Agent Teams available without an enable switch, including for users who previously disabled them.

**TEAM-1.5** When the application routes a team event, it shall select recipients from the `teamEventRoutingPreferences` matrix (see TEAM-1.8) without consulting the retired `teamPRNotificationsEnabled` flag.

**TEAM-1.6** The Agents Settings pane shall expose one user-editable Stencil-templated text area, `teamPrompt`, backed by `@AppStorage` and registered into `UserDefaults.standard` at app startup so non-binding readers see the same default until the user overrides it. Clearing the field to the empty string disables that prompt. It shall retain a non-empty compact automated-event default that renders the event body first, adds only event-specific actionable guidance, and omits generic delivery and same-worktree preambles; it shall render per recipient against the four event-scoped `agent` fields plus top-level `body` and `event` (`event.type`, `event.attrs`, `event.body`). Authored `team_message` rows bypass this event template and store no `agent_prompt`; automated events store rendered `agent_prompt` separately from their unchanged `body`. If an event template omits `{{ body }}`, the renderer appends it before rendering so older templates continue to surface event content. Hook delivery emits authored messages from raw `body`, automated events from `agent_prompt` when present, and otherwise falls through to `body`. Agents are customized per repository and worktree through `GRAFTTY.md` instruction files rather than a session prompt setting.

**TEAM-1.8** The Agents Settings pane shall render a 4×3 matrix of toggles (rows: PR state changed / PR merged / CI conclusion changed / Mergeability changed; columns: Root agent / Worktree agent / Other worktree agents). Each cell binds to one bit of a `RecipientSet` field on the persisted `TeamEventRoutingPreferences` `Codable` struct. Defaults: state-changed/CI/mergeability → worktree only; merged → root only. The matrix is rendered under the Agents pane's Team events section, above the per-event prompt editor.

**TEAM-1.9** When `PRStatusStore` fires a transition that produces a routable team event (`pr_state_changed`, `ci_conclusion_changed`, `merge_state_changed`), the application shall consult `teamEventRoutingPreferences` for the corresponding row and write one inbox row per recipient resolved by `TeamEventRouter.recipients`. The router classifies `pr_state_changed` events with `attrs.to == "merged"` as the *PR merged* row; all other `pr_state_changed` events are the *PR state changed* row. Single-worktree repos receive the event only when the relevant row's `Worktree agent` cell is set; root and other-worktree cells are no-ops there.

**TEAM-1.10** When the application starts, the application shall migrate any legacy `channelRoutingPreferences` UserDefaults string into `teamEventRoutingPreferences` and clear the old key. The migration is idempotent: if `teamEventRoutingPreferences` is already populated, the migration leaves the new value alone and only clears the old key. If neither key is present the migration is a no-op.

**TEAM-1.11** When `EventBodyRenderer.split` renders the per-event `teamPrompt` template, the application shall expose a top-level `event` object on the render context with `event.type` (wire-format event-type string), `event.attrs` (the event's attribute dictionary), and `event.body` (the original event body) — letting templates branch on the event type via a chained `{% if event.type == "…" %} … {% elif … %}` block (Stencil has no `case`/`switch` tag).

**TEAM-1.12** On startup, the application shall migrate `agent.lead` references in the saved team event prompt template to `agent.main_worktree` before any AppStorage binding reads it.

**TEAM-1.13** When the user activates Restore Graftty Default for the per-event prompt editor, the application shall immediately replace the editor text with the built-in prompt and remove the persistent `UserDefaults` key so later built-in updates continue to apply.

**TEAM-1.14** When TeamEventRoutingPreferences initializes with defaults or decodes legacy JSON missing newer keys, the application shall default autoTrackFailed, worktreeAskPending, worktreeBlockerChanged, and agentLifecycle to empty recipients with quiet delivery mode, default PR routing rows to wake delivery mode, and treat explicit default delivery-mode entries as equal to omitted entries.

**TEAM-1.15** When an opt-in worktree lifecycle event (auto_track_failed, worktree_ask_pending, worktree_blocker_changed, or agent_lifecycle) is dispatched, the application shall route it to recipients configured in TeamEventRoutingPreferences using that row's configured delivery mode, while auto-track handoffs continue to write auto_track_handoff directly to the affected worktree and fan auto_track_failed only to other configured recipients.

**TEAM-1.16** When a worktree has an unanswered agent ask that started after the tracker began observing, the application shall emit worktree_ask_pending at most once per occurrence after the debounce window elapses, and shall suppress emission for pre-launch asks or asks answered, dismissed, or resumed before the window expires.

**TEAM-1.17** The Agents Settings routing matrix shall present all eight routable events (four PR/CI/merge events and four opt-in lifecycle events) with recipient toggles and a per-row Delivery mode selector that is disabled whenever a row has no recipients selected.

### TEAM-2.x — Team Identity & Membership

**TEAM-2.1** The application shall provide team identity and inbox delivery for every tracked repository, including a single worktree that communicates with a remote Mac.

**TEAM-2.2** A team's *member name* for a given worktree shall be `WorktreeNameSanitizer(worktree.branch)`, the same sanitization rule used for new worktree names per `GIT-5.1`.

**TEAM-2.3** A team's main worktree shall be the worktree where `worktree.path == repo.path` (the repository's main checkout per `LAYOUT-2.3`). Every other member is a linked worktree.

**TEAM-2.4** Team identity, membership, and main-worktree designation are derived live from `AppState`. The application shall not persist a separate team membership registry.

**TEAM-2.5** TeamMembershipEvents.fireJoined writes a team_member_joined inbox row through the dispatcher.

### TEAM-3.x — Team-Aware Hook Instructions

**TEAM-3.3** The per-event `teamPrompt` user template controls agent-facing automated-event text. The rendered `teamPrompt` is stored separately from the unchanged event body at write time per recipient; empty, whitespace-only, or invalid templates store no prompt, and render failures are logged. This covers PR/CI/merge events routed by `TeamEventDispatcher.dispatchRoutableEvent` plus `team_member_joined` and `team_member_left`; authored `team_message` rows bypass the automated-event template.

### TEAM-4.x — `graftty team` CLI

**TEAM-4.1** The application shall provide a `graftty team` CLI group with direct-message, broadcast, inbox, and member-list commands. Direct-message and broadcast commands shall accept message text from standard input via `--stdin`.

**TEAM-4.2** When `graftty team send [--urgent] [--stdin] <address> [text]` is invoked, the application shall resolve the calling process's worktree via `WorktreeResolver.resolve()`, resolve short member names within the caller's team or canonical worktree paths across tracked repositories, and write a `team_message` row in the recipient repository's inbox with the caller's member name and supplied body. If the caller has no team, the recipient cannot be resolved, or no non-empty body is supplied, then the CLI shall exit non-zero with a stderr message; unresolved-recipient errors shall list the caller's current teammates.

**TEAM-4.3** `graftty team list` shall print one line per team member of the caller's team to stdout: `<member-name>  branch=<branch>  worktree=<path>  main=<true|false>  running=<true|false>`, followed by `  sidebar=<name>` when ATTN-1.34 applies. The first printed line shall be a header `team=<repo-display-name>  members=<count>`. The CLI shall exit non-zero with a stderr message if the calling worktree has no team.

**TEAM-4.4** The Graftty Team provider skill shall instruct agents to send direct and broadcast message bodies through standard input with a quoted, freshly generated heredoc delimiter that is absent from the message, never as a shell argument, so shell syntax in messages remains literal.

**TEAM-4.5** When team inbox diagnostics contain more than one page, the application shall return a newest-first page selection bounded by both message count and encoded size, preserve chronological order within each page, and provide an opaque cursor whose traversal neither duplicates nor omits messages.

**TEAM-4.6** When a team member-list command is invoked with `--json`, the CLI shall emit a Codable document with `team` and `members`, using the existing snake_case `TeamListMember` wire keys rather than human-formatted rows.

**TEAM-4.7** When a team inbox request omits pagination support required for its read direction, the application shall reject it with an instruction to use the bundled CLI rather than return an oversized response or silently discard later pages.

**TEAM-4.8** When `graftty team inbox` displays unread messages for the calling worktree, the application shall advance that worktree's shared delivery watermark through the last displayed row only after stdout accepts the complete output.

**TEAM-4.9** When a team inbox read uses `--keep-unread`, its `--unread` alias, or a diagnostic selector, the application shall leave delivery state unchanged and explain on stderr how the target worktree can perform a consuming read.

**TEAM-4.10** When an unread team inbox read spans pages, the application shall return the oldest rows first from a fixed upper snapshot so only displayed rows are eligible for advancement and later arrivals remain unread.

**TEAM-4.11** When a nonempty unread team inbox response lacks the fixed-snapshot capability, the CLI shall reject it before output or advancement rather than risk misordered or silently truncated delivery.

**TEAM-4.12** When a sender addresses a tracked local worktree by canonical path with an optional runtime or exact agent suffix, the application shall accept recipients across repositories, store the message in the recipient repository's inbox, preserve the sender's team display name and reply identity, and permit replies across repositories, while keeping short member names scoped to the caller's team and rejecting unavailable exact agents without enqueuing.

**TEAM-4.13** When agents establish durable roles, the bundled Graftty Team skill shall demonstrate supported CLI commands for pinning the current or another tracked worktree, unpinning, and explicitly removing a pinned worktree, and explain role instruction files and retention after PR or MR resolution.

**TEAM-4.14** When `graftty team msg <address> <text>` is invoked, the CLI shall validate the body and send a normal-priority `team_send` request as a hidden alias of `team send` that `graftty team --help` does not list; if the body is empty, then the CLI shall reject it before sending.

**TEAM-4.15** When a team CLI caller inherits an agent ID from another worktree or pane, the application shall use only reachable top-level presence in the caller's worktree and pane to identify the sender, accepting the inherited ID only when it belongs to that presence and leaving ambiguous identity unset.

### TEAM-5.x — `team_*` Inbox Events

**TEAM-5.1** When team_message is dispatched, the application shall append exactly one inbox row addressed to the named recipient.

**TEAM-5.2** The application shall write a `team_member_joined` inbox row when a worktree is added to a team (a new worktree appears in a tracked repo, or a single-worktree repo gains a second worktree). Routing: addressed to the repository's main worktree only. Attributes: `team`, `member` (joiner's member name), `branch`, `worktree` (joiner's path).

**TEAM-5.3** The application shall write a `team_member_left` inbox row when a worktree is removed from a team (the worktree is deleted, or the repo collapses to one worktree). Routing: addressed to the repository's main worktree only. Attributes: `team`, `member` (departing member's name), `reason` (`removed` or `exited`).

**TEAM-5.4** When constructing a system endpoint, the application shall produce an endpoint with member='system', worktree=<repoPath>, and runtime=nil.

**TEAM-5.5** When PRStatusStore fires pr_state_changed (non-merged), the dispatcher shall write one inbox row per recipient resolved via the prStateChanged matrix row.

**TEAM-5.6** When pr_state_changed has attrs.to == 'merged', the dispatcher shall use the prMerged matrix row.

**TEAM-5.7** When a worktree joins a team-enabled repo, the dispatcher shall append one team_member_joined inbox row addressed to the main worktree.

**TEAM-5.8** When a worktree is removed from a team-enabled repo (collapsing to one worktree), the dispatcher shall still append one team_member_left inbox row addressed to the main worktree.

**TEAM-5.9** When pr_state_changed fires in a single-worktree repo, the dispatcher shall write the row to the subject worktree iff .worktree is in the matrix row.

**TEAM-5.10** When a team_message is dispatched, the application shall store its authored body verbatim and shall not apply the automated-event teamPrompt template.

**TEAM-5.11** When a team_broadcast is dispatched, the application shall write one authored team_message row per non-sender team member without applying the automated-event teamPrompt template.

**TEAM-5.12** When a routable event is dispatched and the user's teamPrompt template is non-empty, the dispatcher shall write the inbox row with the original event body intact and the rendered per-recipient prompt stored separately as agentPrompt.

### TEAM-7.x — Team Activity Log Window

**TEAM-7.1** When the user invokes the Window → Team Activity Log command, the application shall open the focused tracked repository's Team Activity Log, including repositories with one worktree, and shall disable the command when no tracked worktree is focused.

**TEAM-7.2** Right-clicking a team-enabled worktree row in the sidebar shall include a *Show Team Activity…* item that opens the activity-log window for that team. The routing key derives from the same `(teamID, teamName)` pair the Window menu command uses, so both entry points target the same per-team `WindowGroup` instance.

**TEAM-7.3** While the Team Activity Log window is open for a team, the application shall display every `TeamInboxMessage` for that team in chronological order, refreshing live as new rows land in the inbox.

**TEAM-7.4** When the messages.jsonl file appended-to is the team's inbox, the application shall emit the parsed message list to the registered observer callback within one second of the append, including when the file is created after the observer started watching. The observer shall stay correct even if the kqueue file-system event is dropped or its queue is briefly starved, by re-reading on a periodic change-gated poll. When the watched file is deleted (a present→absent transition), the observer shall not emit an empty list — so delta-tracking consumers keep their watermark — and shall resume emitting when the file is recreated.

**TEAM-7.6** While the Team Activity Log window is open, the application shall expose a "Reveal in Finder" affordance whose target is the team's `messages.jsonl` file.

### TEAM-8.x — Legacy Channel Cleanup

**TEAM-8.1** When the application starts, the application shall best-effort run `claude mcp remove graftty-channel`, ignoring non-zero exit and logging failure.

**TEAM-8.2** When the application starts, the application shall delete `~/.claude/.mcp.json` if it exists and contains no MCP server entries other than `graftty-channel`.

**TEAM-8.3** When the application starts, the application shall delete `~/.claude/plugins/graftty-channel` if present.

**TEAM-8.4** When the application starts, if `defaultCommand` contains `--dangerously-load-development-channels server:graftty-channel`, the application shall strip the substring (with any adjacent leading whitespace), write the cleaned value back to `defaultCommand`, and present a one-shot informational `NSAlert` describing the change.

**TEAM-8.5** The application shall bound the legacy `claude mcp remove graftty-channel` cleanup with a 30-second timeout so a wedged `claude` cannot block the remaining cleanup steps.

### TEAM-9.x — Stop Hook Filtering

**TEAM-9.1** When a Stop-event hook command (`graftty team hook <runtime> stop`) is invoked and the JSON the runtime wrote to the hook's stdin contains an `agent_id` string — Claude Code's marker that this Stop fired inside a Task subagent context rather than for a top-level agent turn — the CLI shall short-circuit before doing any per-Stop work: the only `teamHook` socket message it may send is one that clears that subagent's own permission prompts. Without this filter, every Task subagent end can start redundant lifecycle work while the top-level agent is still working.

### TEAM-10.x — Codex Wrapper App-Server Routing

**TEAM-10.1** When codex is invoked interactively — any option flags (known or unknown to the wrapper), a prompt, or arguments after `--` — the generated wrapper shall start a codex app-server and connect the TUI to it via `--remote`, so team-message delivery has a live app-server for the session.

**TEAM-10.2** If a codex invocation names a non-interactive subcommand, requests help or version output, or supplies its own `--remote` endpoint, then the generated wrapper shall run codex directly without starting an app-server.

**TEAM-10.3** When a wrapped Codex feature, plugin, marketplace, or MCP mutation runs, the application shall execute it against the user's durable Codex home so configuration and cache changes survive managed mirror rebuilds.

**TEAM-10.4** When a wrapped Codex runtime command with agent hooks enabled inherits the managed CODEX_HOME and runs without starting a managed app-server, the application shall reuse that home without rebuilding it and shall enable hooks with a launch-scoped override.

**TEAM-10.5** When a wrapped Codex feature, plugin, marketplace, or MCP mutation succeeds, the application shall tell the caller that running Codex sessions must be reloaded before the configuration change is available.

**TEAM-10.6** When Graftty upgrades a legacy managed Codex config that is newer than the durable config, the application shall reconcile its feature and Codex administration tables into the durable config while restoring the user's durable hooks setting and retaining unrelated durable settings.

**TEAM-10.7** If the durable Codex config is newer than a divergent legacy managed config during upgrade, then the application shall keep the durable config authoritative and preserve a recovery copy of the legacy config with Graftty's generated hook override removed.

**TEAM-10.8** While a wrapped Codex feature, plugin, marketplace, or MCP read command runs, the application shall execute it against the durable Codex home so it observes the latest administrative state.

**TEAM-10.9** When Graftty rebuilds a managed Codex home, the application shall migrate real managed entries other than Graftty-generated files and mirror-local runtime directories into the durable Codex home before replacing them with symlinks or pruning stale entries.

**TEAM-10.10** When a wrapped Codex login, login status, or logout command runs, the application shall execute it against the durable Codex home so authentication state survives managed mirror rebuilds.

**TEAM-10.11** While a managed Codex home rebuild and durable administration can access the same coordination lock, the application shall serialize them so one finishes before the other begins.

**TEAM-10.12** If the filesystem rejects an otherwise-readable managed Codex home lock, then the application shall warn and continue durable administration without coordination rather than suppress the command.

**TEAM-10.13** When Graftty rebuilds a managed Codex home, the application shall keep app-server-control as a real mirror-local directory rather than symlink the durable Codex control directory.

**TEAM-10.14** When the installed Codex command is a Node shim, the application shall launch its app-server from the native executable so the tracked PID belongs to the server itself.

**TEAM-10.15** When a wrapped Codex session loses its owning wrapper, the application shall stop its still-running app-server after verifying both process identities and that a Codex process owns the registered socket and retain its record until the server exits.

**TEAM-10.16** When a Codex hook binds an app-server record without owner identity, the application shall restore the wrapper PID and start time from the matching presence record.

**TEAM-10.17** When a wrapped Codex TUI exits unsuccessfully, the application shall preserve its app-server log and report its path while preserving the TUI exit status; when it exits successfully, the application shall remove the log.

**TEAM-10.18** When the periodic presence sweep runs, the application shall clean stale presence and orphaned app-server records and load the remaining presence records off the main thread before updating delivery liveness.

**TEAM-10.19** If a periodic presence refresh finishes after a newer foreground presence update or removal, then the application shall preserve the newer records and use them for delivery liveness.

**TEAM-10.20** When a Codex Node launcher has a nested npm platform package, the launch wrapper shall choose that package's native binary before sibling or in-package vendor fallbacks.

**TEAM-10.21** When agent hooks are disabled and CODEX_HOME is unset, the application shall run Codex administration in the durable home and coordinate with the managed-home rebuild lock.

**TEAM-10.22** When Codex wrapper paths contain newlines or shell metacharacters, the application shall treat them as literal data in comments and missing-binary diagnostics without executing them.

**TEAM-10.23** If lockf is unavailable, then the Codex wrapper shall use an exclusive flock to coordinate durable administration with managed-home rebuilds.

**TEAM-10.24** When Graftty refreshes a managed Codex config, the application shall retain hook trust hashes and enablement saved in that managed home without copying them into the durable config.

**TEAM-10.25** When Graftty refreshes a managed Codex home after a /model choice, the application shall retain the saved model and reasoning effort across launches while honoring subsequent durable model changes.

**TEAM-10.26** When Graftty starts or resumes a managed interactive Codex session, the application shall refresh the managed Codex home from the durable home before starting the app-server, even if the launch inherits the managed CODEX_HOME.

**TEAM-10.27** When starting the Codex app-server, the wrapper shall proceed immediately on socket readiness through the final poll after 300 waits of 100 ms, distinguish early exit from timeout, and preserve the server log on either failure.

**TEAM-10.28** When managed Codex starts in a linked Git worktree of a trusted main checkout, the application shall pass trust for that launch only, respecting explicit worktree decisions.

**TEAM-10.29** When refreshing the managed Codex home, the application shall retain project trust decisions made there without restoring removed durable decisions or changing the durable config.

**TEAM-10.30** When managed Codex starts inside a linked worktree of a trusted main checkout, the application shall pass launch-only trust for the exact subdirectory while respecting explicit denials and repository boundaries.

### TEAM-11.x — Idle Delivery

**TEAM-11.6** If the worktree watermark lock cannot be acquired within the configured timeout, the application shall throw a lock-timeout error instead of blocking the calling thread indefinitely.

**TEAM-11.7** If the worktree watermark cannot be advanced during hook delivery, then the application shall leave the session cursor unadvanced so the undelivered messages are redelivered by a later hook.

**TEAM-11.9** When an existing session cursor trails its worktree's shared delivery watermark, hook delivery shall use the later watermark as its effective read position so rows successfully read by another delivery surface are not redelivered.

**TEAM-11.11** While a team's message log is unchanged on disk, the application shall reuse its previously decoded rows instead of re-reading and re-decoding the log, so one team hook delivery decodes the log at most once.

**TEAM-11.12** While a native delivery pass is running for a worktree, the application shall coalesce further arrivals for that worktree into at most one follow-up pass after the current pass finishes, and shall keep running passes while each pass acknowledges rows.

**TEAM-11.13** When a native transport acknowledges only some of the rows it was offered, the application shall advance shared delivery state for exactly those rows, offer the remainder in a follow-up pass, and keep rows reserved for another runtime as pending gaps.

**TEAM-11.14** If no pending row resolves to a reachable agent of a native transport's runtime, then the application shall leave every row pending without contacting that transport.

**TEAM-11.15** When a worktree's pending inbox rows are all marked quiet, the application shall leave them queued without waking the worktree or contacting native delivery transports; when a wake row or a user prompt turn delivers, the application shall include deliverable quiet rows in chronological order and acknowledge them without dropping earlier unconsumed wake rows.

**TEAM-11.16** When only normal-priority automated system wake rows are pending for a worktree, the application shall coalesce delivery across a fixed system-event coalesce window before invoking the native transport, and shall cancel the wait immediately if a peer-authored or urgent wake row arrives.

**TEAM-11.17** When rows are appended to a team message log whose earlier rows are already decoded, the application shall decode only the appended rows, so message bursts in a long log do not delay other control requests.

**TEAM-11.18** When the application looks for unread messages to return, it shall search each team's log once however many worktrees have mail, so the check does not delay other control requests.

### TEAM-12.x

**TEAM-12.1** When a direct `team send` message arrives for a live Codex agent whose running worktree is in the background with no mounted terminal surface, the application shall wake and deliver to the agent without selecting or foregrounding that worktree.

**TEAM-12.2** When an automated team lifecycle or state event arrives for a live Codex agent whose running worktree is in the background with no mounted terminal surface, the application shall wake and deliver to the agent without selecting or foregrounding that worktree.

**TEAM-12.3** On application launch, the immediate retry of preexisting unread messages shall refresh automatic-delivery liveness after restoring pane-session metadata, so a live background Codex agent is not delayed until the periodic presence retry.

**TEAM-12.4** When a Codex app-server has one loaded root thread and one or more loaded subagent threads for the same worktree cwd, automatic team-message delivery shall use `thread/read` metadata to target the root thread. Spawned subagents are identified by `parentThreadId`; other subagent kinds are identified by their `source`. If more than one root thread matches, delivery shall remain ambiguous and shall not start a turn.

### TEAM-14.x — Messaging between Macs

**TEAM-14.1** When a team address names a remote Mac, the application shall preserve its device ID, absolute worktree path, and optional runtime or canonical agent suffix without path-character collisions.

**TEAM-14.2** When an authenticated remote Mac requests team members, the application shall list tracked local worktrees across repositories, including repositories with one worktree, with repository names and canonical agent addresses.

**TEAM-14.4** When an authenticated remote Mac sends a team message, the application shall durably append it to the local recipient inbox and qualify the sender worktree with the authenticated device ID.

**TEAM-14.5** When a remote team message names a recipient, the application shall require an exact tracked local worktree path and reject branch names, child paths, and unknown worktrees.

**TEAM-14.6** When a remote team message targets a canonical agent ID, the application shall bind delivery to that exact reachable agent and reject missing or stale agents without enqueuing.

**TEAM-14.7** When a remote team message targets a runtime, the application shall retain the runtime without pinning an agent so it can wait for that provider's next session.

**TEAM-14.8** If a remote team message has an invalid sender path, invalid sender agent ID, or blank body, then the application shall reject it without enqueuing.

**TEAM-14.9** When exchanging remote team requests and responses, the application shall preserve message priority, agent identities, and member records through encoding and decoding.

**TEAM-14.10** When a connected Mac publishes team members, the application shall qualify their worktree and agent addresses with that Mac's device identity.

**TEAM-14.11** When an agent sends to a remote address, the application shall route only to that connected device and return its inbox acknowledgement.

**TEAM-14.12** If a remote Mac is disconnected, then the application shall reject directed team sends without falling back to a local worktree.

**TEAM-14.13** When a replaced team connection closes, the application shall preserve the newer connection to that Mac.

**TEAM-14.20** When either Mac sends concurrent team requests over one authenticated channel, the application shall correlate each response by its request identifier.

**TEAM-14.21** When a team channel closes, the application shall fail pending requests and reject subsequent sends.

**TEAM-14.22** If a team response does not arrive before its deadline, then the application shall fail that request without matching its late response to another request.

**TEAM-14.23** When a peer opens the team subsystem, the application shall require a currently paired computer with terminal and worktree management permissions.

**TEAM-14.24** When a paired Mac opens a team channel, the application shall expose that same channel for host-originated requests and remove its session after channel closure.

**TEAM-14.25** When a caller cancels a team request, the application shall release that request without closing the shared channel.

**TEAM-14.26** When a Mac opens an authenticated SSH team subsystem, the application shall exchange concurrent requests in both directions and notify both endpoints when the subsystem closes.

**TEAM-14.27** If a team channel receives a malformed envelope, then the application shall close its transport and remove the registered team session.

**TEAM-14.28** When a host registers a team channel, the application shall defer incoming requests until registration completes while permitting replies to requests originated during registration.

**TEAM-14.29** While canceled or timed-out team requests still have unfinished network writes, the application shall retain their admission slots until those writes finish.

**TEAM-14.30** When a team session closes before a queued request starts, the application shall discard that request without invoking its application handler.

**TEAM-14.31** If opening a team channel stalls before SSH channel confirmation, then the application shall honor cancellation, closure, and a wall-clock deadline, and close any late channel without closing the shared connection.

**TEAM-14.32** When a team member query specifies a repository or worktree, the application shall preserve that scope and fetch remote members only for unscoped roster queries.

**TEAM-14.33** When an agent replies by inbox message ID, the application shall resolve the original sender from that caller's stored message, preserve its Mac and exact agent identity, allow an explicit runtime fallback on the same Mac, and reject unknown, system, other recipients' messages, or ambiguous local destinations without sending or advancing the inbox.

**TEAM-14.34** When delivering an agent message, the application shall include its XML-escaped inbox ID in the peer envelope alongside sender addresses and omit reply instructions, leaving reply procedures to the Graftty Team skill.

**TEAM-14.35** When a Claude agent replies through its Graftty reply socket, the application shall forward the reply using the socket's original message and exact recipient identity, preserving the sender device even when worktree names match.

**TEAM-14.36** If a native reply lacks the bound Claude socket sender address or a valid message ID, or repeats an accepted message ID, then the application shall not forward it, and native receipt envelopes shall not become replies.

**TEAM-14.37** If native reply forwarding fails, then the application shall notify the bound Claude recipient through its native socket with an explicit message-ID retry command and no reply socket.

**TEAM-14.38** While native reply sockets are available, the application shall bound their count and accepted frame size, omit system-message reply sockets, reuse an existing message binding, and reject new bindings after close.

**TEAM-14.39** When an agent requests an unscoped roster on a headless runner, the application shall include local members and discover connected Macs' members over the team channels those Macs opened.

### TEAM-15.x — Native agent completion

**TEAM-15.1** When a user types a percent prefix at a word boundary in a native iOS terminal, the application shall buffer the completion token locally, filter agent suggestions, and insert only the selected address without submitting terminal input.

**TEAM-15.2** When percent completion is dismissed or followed by a delimiter, the application shall preserve the literal token, and shall leave percentages within words and pasted text unchanged.

**TEAM-15.3** While agent completion is open, the application shall consume selection and deletion keys, preserve a valid selection after filtering, and ignore catalog replies from a dismissed picker.

**TEAM-15.4** When native agent completion lists candidates, the application shall rank the current project first, match worktree, project, host and provider text case-insensitively, and distinguish identical worktree names by their routing addresses.

**TEAM-15.5** When native agent completion loads the catalog, the application shall include reachable top-level agents from every tracked project, omit stale and untracked agents, and use stable worktree/provider addresses with canonical host routing for remote candidates.

**TEAM-15.6** When a paired client requests agent completions, the application shall round-trip the candidate catalog through the worktree management protocol without changing routing addresses.

**TEAM-15.7** When a Mac terminal accepts worktree search by keyboard, the application shall consume the query and acceptance presses, suppress their remaining repeats and releases, and deliver the selected agent address once through the terminal text path.

**TEAM-15.8** If an input-eligible Mac worktree search loses focus or begins composition or modified input, then the application shall discard its query before continuing the existing input path and shall not retain a hidden picker.

**TEAM-15.9** When a relayed terminal requests agent completion, the application shall fetch the terminal-owning host's catalog, preserve its routing addresses, and map the current worktree to the viewer's opaque ID for project priority.

**TEAM-15.10** When an authorized web-access client requests agent completion with a worktree query, the application shall pass the decoded worktree ID to the catalog provider and return its candidates as JSON, and shall reject unauthorized clients before loading the catalog.

**TEAM-15.11** While remote agent discovery is pending for a local Mac terminal, the application shall display and permit selection of available local agents and ignore later discovery updates after acceptance.

**TEAM-15.12** When completion opens in a quiet or externally located tracked worktree, the application shall determine current-project priority from registered worktree membership rather than candidate presence or directory nesting.

**TEAM-15.13** When a Mac terminal dismisses worktree search for a cursor key or paste, the application shall discard the search query before forwarding the external edit.

**TEAM-15.14** If a Mac user accepts a picker row while a navigation key remains held, then the application shall consume repeats and release of that picker key until a new physical press.

**TEAM-15.15** When a native Mac pane is reassigned to another tracked worktree, the application shall dismiss pending completion and use the pane's new worktree context for subsequent agent discovery.

**TEAM-15.16** While another display client owns a Mac pane, the application shall keep worktree search query edits and dismissal local without taking display control or sending terminal input.

**TEAM-15.17** While agent completion is idle, the application shall invalidate its input boundary without publishing unchanged picker state or triggering a terminal view refresh.

**TEAM-15.18** When a user searches native completion, the application shall fuzzy-match ordered characters case-insensitively across worktree, project, host, provider and address fields, require every space-separated term, and prefer exact names and addresses before fuzzy scores within each project-priority group.

**TEAM-15.19** When a user invokes Complete Worktree with the native Mac Cmd+Option+K menu shortcut in an input-eligible terminal, the application shall open fuzzy search independently of the cursor boundary, retain terminal focus through modifier release, favor the current project while offering other projects, and leave ordinary percent input unchanged.

**TEAM-15.20** While native Mac worktree search is open, the application shall support multiword queries, keep an empty query open on Backspace, preserve the query on repeated invocation, consume Enter when no candidate matches, and discard the query on Escape without inserting terminal text.

**TEAM-15.21** When a native Mac worktree search query or catalog changes, the application shall select the highest-ranked match while preserving a valid manual selection across catalog updates.

**TEAM-15.22** When a user searches for a worktree, the application shall match its sidebar name, branch and bare or prefixed PR or MR number and rank exact references ahead of fuzzy matches within a project.

**TEAM-15.23** When a worktree is dragged into a terminal on Mac or mobile, the application shall use its absolute path on the same host and a host-qualified team address across hosts, excluding opaque routes and control characters.

## INSTR — Agent Instruction Files

### INSTR-1.x

**INSTR-1.1** When instruction files are loaded for a worktree, the application shall discover them from `~/Library/Application Support/Graftty/.graftty`, the current worktree's `.graftty`, and the main checkout's `.graftty`, and shall resolve each relative path from the first readable regular file in that precedence order.

**INSTR-1.2** When an instruction file is created or edited in the current worktree filesystem, the application shall use those current bytes at the next session start without requiring the file to be staged or committed.

### INSTR-2.x

**INSTR-2.1** The application shall derive a worktree instruction key from its path relative to the repository worktrees directory, from the resolved default branch for the main checkout, and shall produce no key for worktrees outside that directory.

### INSTR-3.x

**INSTR-3.1** The application shall recognize hierarchical files named GRAFTTY.md and map each containing directory to the same worktree key and its descendants; if a root contains a legacy GRAFTTY.<leaf>.md file, then the application shall treat it as a fallback alias for the equivalent hierarchical path, prefer the hierarchical file when both exist in that root while emitting a diagnostic naming both files, and skip every other filename.

### INSTR-4.x

**INSTR-4.1** The application shall split an instruction file at the first heading whose text is exactly Private, treating text above it as shared with every agent and text below it as private to the matching worktrees, and shall treat a file with no such heading as entirely shared.

### INSTR-5.x

**INSTR-5.1** The application shall resolve a worktree instruction stack as the GRAFTTY.md file at the repository root and every directory component of the worktree key, ordered from root to the exact worktree.

### INSTR-6.x

**INSTR-6.1** The application shall render a session-start instructions section containing the viewer's own instruction stack, the shared portions of files applying to each other worktree, and the shared portions of files applying to no worktree, shall note in place of the shared text where a file has no shared portion, and shall omit any block that is empty and the whole section when nothing applies.

**INSTR-6.2** When rendering the session-start instructions section for a team member, the application shall resolve instruction content for that viewer from the filesystem overlay, omit unavailable files, and yield the empty string when no content can be read, so an instructions problem never blocks the session-start hook.

**INSTR-6.3** When rendering session-start hook output, the application shall emit instruction content as its own section after the Graftty skill guidance and before queued messages, and shall add no section for empty instructions.

**INSTR-6.4** The Graftty Team provider skill shall explain the repository-wide and hierarchical worktree instruction-file forms, per-path Application Support/current-worktree/main-checkout precedence, current-filesystem reads without a commit, peer-visible role descriptions above the private section, that agents create or modify instruction files only when authorized, and how to place an exact-worktree file where a new child's first session can see it.

**INSTR-6.5** When a child agent's session-start hook arrives while its worktree row is still creating, the application shall resolve the viewer's exact-worktree instruction file from that new checkout's filesystem so the child receives its role in the first session.

**INSTR-6.6** When instruction content exceeds a load limit, the application shall prioritize the viewer's instruction stack ahead of peer-only instruction content so the agent's own role is not displaced by the org chart.

### INSTR-7.x

**INSTR-7.1** The application shall bound one instruction load to at most 64 files, truncate any single file to 32768 bytes and the whole set to 131072 bytes, and mark every truncated file with a visible truncation marker.

**INSTR-7.2** When an instruction load exceeds the one-second response budget, the application shall produce no instruction set without awaiting late filesystem work.

### INSTR-8.x

**INSTR-8.1** When the user edits a keyed pinned agent's role instructions, the application shall open its effective exact-worktree instruction file using normal precedence and legacy aliases, or create an empty GRAFTTY.md in the main checkout when no such file exists.

**INSTR-8.2** When the user chooses Edit Role Instructions on a pinned local worktree, the application shall use the same configured editor routing as terminal file links, opening a CLI editor in a new pane in that worktree, and shall offer the action for the default checkout and externally located pinned worktrees.

**INSTR-8.3** If a pinned worktree has no instruction role key, then the application shall edit its local base GRAFTTY.md or create it when absent, reject Application Support overrides, and leave wider instruction scopes unchanged.

**INSTR-8.4** When role-file preparation finishes, the application shall revalidate the pinned worktree's identity, paths, and eligibility before selecting an editor destination, rejecting removed, relocated, or in-flight worktrees and using the default checkout for stale pinned roles.

## EDITOR — Editor Integration

### EDITOR-1.x

**EDITOR-1.1** When the user cmd-clicks a text file path in a terminal pane, the application shall open the file via the configured editor.

**EDITOR-1.2** If the configured editor is a known CLI editor, the application shall split the source pane to the right and run the editor in the new pane.

**EDITOR-1.3** If the configured editor is a GUI app, the application shall dispatch the file to the app via NSWorkspace, without creating a new pane.

**EDITOR-1.4** If the cmd-clicked target carries a `:line(:col)` suffix, the application shall strip the suffix before resolving the path, and shall pass the line number to known CLI editors using `+<line>`.

**EDITOR-1.5** When dispatching a terminal link to a URL handler, the application shall allow only HTTP, HTTPS and mailto schemes.

**EDITOR-1.6** If the cmd-clicked target resolves to a path that does not exist on disk, the application shall emit a system beep and not open anything.

**EDITOR-1.7** When no editor is explicitly configured in Settings, the application shall use the value of `$EDITOR` as defined by the user's login shell.

**EDITOR-1.8** If `$EDITOR` is unset, the application shall fall back to `vi`.

**EDITOR-1.9** When a terminal link targets a local binary document, the application shall route the document to its default app and reveal executable or active targets before default-app dispatch.

**EDITOR-1.10** When a native terminal restores a snapshot containing an OSC 7 working-directory URI, the application shall resolve local relative file links without aborting, preserve absolute and OSC8 link activation, and remain usable after repeated restoration.

**EDITOR-1.11** When login-shell rc files write more output than a pipe buffer holds, the application shall still return the probed value within the probe timeout rather than stall on the full pipe.

**EDITOR-1.12** When a login-shell rc file starts a background job that outlives the shell, the application shall return the probed value once the shell exits rather than wait for the background job.

**EDITOR-1.13** If the login-shell probe exceeds its timeout, then the application shall kill the shell with SIGKILL, because an interactive shell ignores SIGTERM.

**EDITOR-1.14** While login-shell rc files run, the application shall give them and the jobs they start /dev/null as stdout and write the probed value to a private result file only from the final command, so a profile background job can never hold or grow the result capture.

**EDITOR-1.15** While a terminal pane is relayed from another host, the application shall allow web and mail links and reject local paths before filesystem access.

## REMOTE — Secure Remote Access

### REMOTE-1.x — Identity and Pairing

**REMOTE-1.1** When a host starts remote access for the first time, the application shall generate and persist a host identity key before accepting pairing requests.

**REMOTE-1.7** When `HostStore.add` merges a newly-paired host into an existing same-URL entry, the store shall adopt the incoming `remoteDeviceID` rather than discarding it.

**REMOTE-1.8** When `HostStore.add` merges a same-URL host whose incoming record has no `remoteDeviceID`, the store shall preserve the existing entry's `remoteDeviceID`.

**REMOTE-1.11** On the protocol-v2 upgrade, the application shall discard every pre-v2 trusted peer, pinned host, paired saved-host, and Remote-Mac record and require a new pairing ceremony, while preserving host/client identity keys and manual unpaired mobile host records.

**REMOTE-1.12** If an earlier host identity load failed and a later load succeeds, the application shall retain the recovered key and use it for both the advertised fingerprint and the inbound host pool.

**REMOTE-1.13** The application shall construct one `HostIdentityStore` and one `TrustedPeerStore` per process and share them with the Tailcat host listener and the Settings paired-devices list.

**REMOTE-1.14** If the host device-ID store cannot load or persist the stable device ID, then the application shall surface the store error to the Mac caller rather than generate a replacement device ID.

**REMOTE-1.17** If paired-device access cannot start because the host device-ID store is unreadable, then the application shall report that the device ID could not be read rather than blame a port conflict.

### REMOTE-2.x — Authenticated Attach

**REMOTE-2.1** When a remote transport reconnects, the host shall require a fresh authenticated attach handshake before writing any bytes to the PTY.

**REMOTE-2.9** When preparing a LAN wake packet, the application shall encode six FF bytes followed by sixteen repetitions of a valid unicast hardware address and reject malformed, zero, or multicast addresses.

**REMOTE-2.10** If a host supplies wake addresses, then the client shall use them only after verifying a signature binding those addresses to the paired host identity.

**REMOTE-2.11** When a client sends a wake packet, the application shall broadcast only on active local IPv4 interfaces whose subnet contains the remembered host address.

**REMOTE-2.12** When connecting to a paired host with verified wake addresses on a reachable local subnet, the client shall attempt a wake and make at most three Tailcat dial attempts, while preserving authentication and cancellation.

**REMOTE-2.13** When the Mac application connects to a paired Mac host, it shall return the ready connection without blocking on wake-address discovery and shall asynchronously request the host's separately signed wake addresses and save them with the refreshed pin while the connection remains current.

**REMOTE-2.14** When a paired host supplies verified wake addresses, the client shall retain them across launches, while existing saved hosts without wake metadata shall continue to decode.

**REMOTE-2.15** When a host advertises wake addresses, the application shall include each eligible interface's valid active link-layer and permanent hardware addresses for its IPv4 address without duplicates.

**REMOTE-2.18** When a client on any supported platform sends a wake packet for a host on an active local subnet, the application shall transmit it rather than report the wake as unsupported.

**REMOTE-2.19** When the mobile client signals a paired Mac over Tailscale, the application shall permit HTTP signaling to Tailscale IPv4 and IPv6 ranges without disabling App Transport Security globally.

**REMOTE-2.20** While the user has enabled Keep Mac awake while Graftty is running, the application shall prevent idle system sleep without preventing display sleep, restore the preference on launch, and release its assertion when disabled or the controller is destroyed; the preference shall default to off.

**REMOTE-2.24** When a dial refreshes connection metadata after a concurrent pairing edit, the client shall preserve the current pairing fields and update only routes, last successful route, wake addresses, and connection time.

**REMOTE-2.25** If a pin is removed or its key changes during a dial, then the client shall reject the connection metadata refresh and leave the current pairing unchanged.

**REMOTE-2.26** When a mobile dial is invalidated before it becomes usable, the application shall discard its connection without saving refreshed connection metadata.

**REMOTE-2.27** If a mobile connection becomes terminal or loses registration during post-connect verification, then the client shall discard it without saving connection metadata.

**REMOTE-2.28** While multiple pinned-host store instances access the same file, the client shall serialize their read-modify-write operations so each completed update is retained.

**REMOTE-2.29** While a mobile dial awaits post-connect validation, concurrent callers shall await that attempt's final result rather than receive its provisional connection.

**REMOTE-2.31** When mobile access is suspended during a dial, the application shall synchronously invalidate the old connection and reject every awaiting caller even if access resumes before store teardown completes.

**REMOTE-2.32** When a mobile connection request spans an access suspension and resume before starting its dial, the application shall reject that stale request without evicting a newer connection and allow a fresh request to negotiate.

**REMOTE-2.33** While a client connects in the background, it shall not send a wake to the host; it shall send one only when an interaction needs that host.

**REMOTE-2.34** When an interaction needs a host inside its post-failure cooldown, the client shall dial immediately, while background connections keep honoring the cooldown.

**REMOTE-2.35** When removing a worktree needs a sleeping host, the application shall wake that host before sending the removal.

**REMOTE-2.36** When a mobile interaction fetches worktrees or sends a management request after a failed background dial, the application shall bypass the failure cooldown without replaying a management mutation.

**REMOTE-2.37** While a paired host has saved wake details but no live report, the application shall label its cached projects and worktrees as not connected without inferring that the host is asleep, and retain their reconnect actions.

**REMOTE-2.38** While mobile observes a paired host that cannot connect, the application shall retry failed dials with a per-host cooldown that doubles from one second to two minutes, resets on success and permits immediate user retries.

### REMOTE-3.x — Revocation

**REMOTE-3.1** If a trusted peer is revoked on the host, then all active secure channels from that peer shall close and future attach requests from that peer shall be rejected.

**REMOTE-3.2** When a superseded SSH connection's teardown completes after a newer connection for the same peer has already registered, the host shall not remove the newer registration.

**REMOTE-3.3** When a host operator removes a paired device from Settings, the application shall close that device's live session immediately rather than waiting for its next attach attempt to fail, and shall not close any session if the device could not be removed from the trust store.

### REMOTE-4.x — Port Tunnels

**REMOTE-4.1** If a paired client requests a port tunnel under the default ask-each-time policy, then the host shall require active approval for the exact destination and shall require host confirmation for a non-loopback address.

**REMOTE-4.2** While a paired client has loopback-only port-tunnel permission, the host shall require an approved loopback endpoint before connecting.

**REMOTE-4.3** When graftty open offers a URL to a mobile pane, the application shall grant an expiring tunnel approval only for the offered loopback host and port and the paired device owning the pane.

**REMOTE-4.4** When a paired device opens a discovered worktree port, the application shall approve only that device's connections to the advertised listening endpoint until the approval expires.

**REMOTE-4.5** If a browser tunnel targets a link-local or cloud metadata address, then the host shall deny the request even when the paired peer has destination approval.

**REMOTE-4.6** When an ask-each-time peer requests a LAN-bound listener, the host shall require an explicit approval for the advertised endpoint, including wildcard listeners advertised on loopback.

### REMOTE-5.x — Web Terminal Endpoint (`/ws`)

**REMOTE-5.1** When a private client requests a WebSocket upgrade to `/ws`, the application shall check Tailscale peer authorization even if the client has a valid WebSocket credential.

**REMOTE-5.2** While a session terminal is served over `/ws`, the application shall route its terminal and ownership traffic through the same `SessionDisplayOwnershipStore` instance used by SSH-attached clients, so a take-control transition originating from either transport is visible identically to the other.

### REMOTE-6.x — panes_state Channel

**REMOTE-6.1** A trusted peer with `terminalControl: .allowed` authenticates successfully.

**REMOTE-6.2** Immediately after accepting a `panes-state@graftty.dev` channel, the host shall send a `{"type":"snapshot","worktrees":[…]}` frame containing the current `[WorktreePanes]` array.

**REMOTE-6.3** While a `panes-state@graftty.dev` channel is open, on any change to the host's `AppState.repos[*].worktrees`, splittree, attention state, or PR status, the host shall send a fresh `{"type":"snapshot","worktrees":[…]}` frame.

**REMOTE-6.4** When the channel closes (channelInactive), the handler shall cancel the subscription so the snapshot pipeline stops firing.

**REMOTE-6.5** If open is called again on a panes-state client whose channel is already open, then the client shall reject that call without interrupting snapshot delivery on the open channel.

**REMOTE-6.6** While a panes-state channel is open, the client shall keep delivering snapshots and report the close even after its owner releases it.

**REMOTE-6.7** While a client waits for the first panes-state snapshot, it shall resume as soon as a snapshot or channel close is applied, report a close ahead of a snapshot, and report a timeout only when the deadline fires first.

**REMOTE-6.8** When a host rejects the origin-aware panes-state-v2 subsystem, the client shall open the V1 panes-state subsystem on the same connection and deliver its snapshots to the store and the owner.

**REMOTE-6.9** If opening the panes-state-v2 subsystem fails for any reason other than the host rejecting it, then the client shall report that failure without opening the V1 subsystem.

**REMOTE-6.10** If the panes-state channel closes before its open completes, then the client shall fail the subscription without opening another subsystem or reporting the close or any later snapshot to the owner, and shall report closes after a completed open to the owner.

**REMOTE-6.11** If the task opening a panes-state subscription is cancelled when the host rejects panes-state-v2, then the client shall stop without opening the V1 subsystem.

**REMOTE-6.12** When a client observes a changing value through a latest-value broadcast, the application shall first deliver the latest published value, then deliver only the newest value published while the observer was busy, and shall end every observation once the broadcast finishes.

**REMOTE-6.13** When a panes-state frame is applied, the client store shall publish its worktree rows and sidebar metadata together as one frame to every observer, and shall end those observations when the channel closes or the client unsubscribes.

**REMOTE-6.14** If a panes-state channel receives an undecodable snapshot or a framing error, then the client shall close the feed instead of silently retaining stale state.

**REMOTE-6.15** While a panes-state subscription remains open, the client shall renew only that subscription on the existing host connection 60 seconds after the previous fresh initial snapshot and apply its new initial snapshot, including empty or unchanged legacy snapshots, without treating a quiet feed as a failure.

**REMOTE-6.16** If a panes-state subscription has no initial snapshot within 30 seconds of initial subsystem acceptance or within a 30-second renewal attempt that includes channel opening and subsystem negotiation, then the shared client shall close the feed as unhealthy and end its observers while leaving the parent connection open.

**REMOTE-6.17** When a panes-state subscription is replaced, the client shall fence snapshots and close callbacks from earlier generations so they cannot overwrite or close the replacement.

**REMOTE-6.18** If a pane subscription is cancelled, manually unsubscribed, or released by its last owner, then the client shall cancel renewal and snapshot waits and close its host subscription without reconnecting or reporting a new failure.

**REMOTE-6.19** If a connected Mac's panes-state feed fails, then the application shall report the feed as unhealthy while retaining the host connection and its terminal, pane-control, and team channels.

**REMOTE-6.20** If a panes-state SSH child cannot open before its deadline, then the client shall fail only the pane feed and preserve the parent transport and its sibling channels.

**REMOTE-6.21** If a connected Mac's worktree feed becomes unhealthy, then the application shall expose that feed failure separately from transport status and exclude its cached rows from live relay snapshots while preserving the connected session.

**REMOTE-6.22** If the client observes a panes-state SSH child close after subsystem acceptance and before open completes, then open shall fail regardless of when the close callback runs.

**REMOTE-6.23** While a panes-state channel is unwritable, the host shall coalesce keepalive replies and send one pong when writability returns.

**REMOTE-6.24** If a connected host never answers the attempt to reopen its failed worktree feed, then the application shall close that connection and dial the host again. Other feed failures shall keep the connection.

### REMOTE-7.x — pane_control Channel

**REMOTE-7.1** When a client opens a channel with `channel_type: "pane_control"` over an authenticated `RemoteHostConnection`, the host shall accept the channel only when the requesting trusted peer holds the `terminal_control` capability.

**REMOTE-7.2** When the host receives a `pane_control` request `{"type":"split","target":<sessionName>,"direction":<right|down|left|up>}`, the host shall replace the leaf whose `sessionName == target` with a new split node placed to the requested side of the original leaf, applied on the main actor, and reply `{"ok":true}` on success.

**REMOTE-7.3** When the host receives a `pane_control` request `{"type":"close","target":<sessionName>}`, the host shall destroy the surface for the leaf whose `sessionName == target` and reply `{"ok":true}` on success.

**REMOTE-7.4** When two `pane_control` requests target the same leaf concurrently, the host shall immediately reply to the second request with `{"ok":false,"code":"conflict","message":<human-readable>}` and continue processing only the first request. The conflict window for a target leaf ends once the first request's resulting `panes_state` snapshot has been emitted.

**REMOTE-7.5** While the host services `pane_control` requests, the application shall route mutations through an injected mutator callback without giving `PaneControlHandler` a reference to `AppState`, enforcing per-client focus sovereignty by construction.

**REMOTE-7.6** If a trusted peer is revoked while a `pane_control` channel is open, the channel shall close and subsequent open requests from the revoked peer shall be rejected.

**REMOTE-7.7** When pane-control split requests are encoded, the right/down directions shall encode as the legacy horizontal/vertical wire tokens so hosts running released builds keep decoding them, left/up shall encode as their semantic tokens, and when legacy horizontal/vertical split directions are decoded, they shall decode as right/down.

### REMOTE-8.x — SSH session layer

**REMOTE-8.1** When both SSH peers support hybrid key exchange, the application shall prefer mlkem768x25519-sha256 and authenticate with the existing paired identities.

**REMOTE-8.2** When the host receives a userauth request, the host shall accept only the `publickey` method and reject `password` and `keyboard-interactive` immediately.

**REMOTE-8.3** When the host receives a userauth request, the host shall identify the peer solely by the offered public key against `TrustedPeerStore`, and the username field shall never select or change a trusted peer.

**REMOTE-8.4** When the client receives a host key during SSH KEX, the client shall verify the key against `PinnedHostStore` and abort the connection on mismatch.

**REMOTE-8.5** While accepting a remote attach, the host shall negotiate SSH transport protection from swift-nio-ssh's bundled AEAD ciphers (`aes256-gcm@openssh.com`, `aes128-gcm@openssh.com`) and shall not negotiate any weak or legacy cipher.

**REMOTE-8.6** When a paired connection starts with a classical SSH key exchange, the application shall keep the connection available and identify the classical exchange in its host list.

**REMOTE-8.7** When a connection reaches five authentication attempts rejected by the Graftty delegate, the host shall terminate its sign-in and reject subsequent requests.

**REMOTE-8.8** While SSH connections await authentication, the host shall track them under a separate limit and release a pending slot on authentication or disconnect.

### REMOTE-9.x

**REMOTE-9.1** When an SSH terminal session attaches via the control carrier, the host shall register the client in the display-ownership store with a display kind derived from the authenticated peer type and with the authenticated device identity. @spec OWN-1.10: When an authenticated visible interactive SSH client sends hello on opening a worktree with no explicit controller, the host shall acknowledge its automatic leadership and accept terminal input without a Take Control request.

**REMOTE-9.2** While an SSH terminal client is not the display owner, the host shall discard its terminal input bytes and rebroadcast the current ownership snapshot. @spec SSH-1.7: When SSH terminal input passes the display-owner gate, the host shall preserve its authorization through the ordered PTY writer while keeping legacy input and rejected follower input outside that authorized path.

**REMOTE-9.3** When an SSH terminal client issues a take-control request, the host shall apply the same owner-eligibility rules as the web transport.

**REMOTE-9.4** When the PTY size changes, the host shall push grid and ownership envelopes to SSH terminal clients over the control carrier.

**REMOTE-9.5** When two SSH clients attach to one session over the control carrier, the application shall grant display ownership to the first client that sends hello and takeControl — localized to that client's own clientID in its ownership envelopes — attach the second hello client as a follower whose envelopes never name it as owner, and answer a follower's terminal bytes with an ownership rebroadcast instead of a PTY echo.

**REMOTE-9.6** When an owner-eligible follower SSH client sends takeControl, the application shall transfer display ownership to it and bump the session epoch, observable by the new owner as a self-owned snapshot and by the former owner as a non-self owner in their next ownership envelopes.

**REMOTE-9.7** If an SSH client that is not the current display owner sends ownerResize, then the application shall reject it and leave the broadcast grid unchanged; while the current owner sends ownerResize at the current epoch, the application shall update the broadcast grid without bumping the epoch.

**REMOTE-9.8** If an SSH terminal's PTY input consumer stalls until the bounded write queue is full, the host shall close that terminal channel rather than retain input without limit or silently drop terminal bytes.

**REMOTE-9.9** When SSH terminal output accumulates before a receiver drains it, the application shall combine consecutive binary frames into batches of at most 256 KiB, preserve every byte and control-frame ordering, and deliver available output without waiting for more frames.

**REMOTE-9.10** When an SSH attachment reports its source grid, the host shall not replace that grid with the attaching client's initial PTY request.

**REMOTE-9.11** When an SSH terminal's source grid arrives before its ownership hello, the host shall announce that source grid after the hello enables the control carrier.

**REMOTE-9.12** When the host receives an owner resize carrying pixel dimensions, the application shall apply them to the attached PTY together with the grid, and shall treat absent or invalid pixel fields as unspecified so older clients keep grid-only behavior.

**REMOTE-9.13** If queued SSH terminal frames reach the receive budget, then the application shall reject further frames so the owning channel can disconnect explicitly instead of retaining output without limit.

**REMOTE-9.14** When an SSH terminal receiver cancels or disconnects, the application shall release its pending receive work and discarded output, reject output after closure, and preserve final output before a deliberate remote exit.

**REMOTE-9.15** When an SSH terminal attachment closes or is canceled before shell acknowledgement, the application shall fail the pending connection and close its child channel without disconnecting the shared transport.

**REMOTE-9.16** When consecutive small SSH terminal writes accumulate, the application shall coalesce them within bounded receive batches so packet fragmentation alone does not exhaust the frame budget and disconnect the pane.

**REMOTE-9.17** While an SSH terminal consumer has not taken its received output, the application shall stop reading that channel so SSH flow control pauses the host, keeping the terminal attached and delivering every byte in order once the consumer resumes.

**REMOTE-9.18** When a terminal exits while its output is paused, the application shall deliver all of that output before reporting the exit status.

**REMOTE-9.19** While a terminal client has negotiated an output window, the host shall hold back terminal bytes beyond that window of unconsumed output, so ownership, takeover and recovery messages reach the client behind no more than that window.

**REMOTE-9.20** If a terminal client does not negotiate an output window, then the host shall forward its output under SSH flow control alone.

**REMOTE-9.21** If a host does not support negotiated output windows, then a paused terminal client shall remain attached under SSH flow control and receive all of its output once it resumes.

**REMOTE-9.23** If adaptive terminal output pacing is explicitly enabled, then the client shall reduce credits for a slow consumer without acknowledging undelivered bytes or moving cumulative acknowledgements backward.

**REMOTE-9.24** While adaptive terminal output pacing measures consumer speed, the client shall exclude time spent awaiting network output and restore available credit when the consumer speeds up.

**REMOTE-9.25** When an adaptive terminal consumer speeds up with no buffered output, the client shall send newly available credit without waiting for another inbound frame.

**REMOTE-9.26** The application shall advertise a 256 KiB maximum SSH channel packet size on host and client connections, so each channel's receive window is the 16 MiB that terminal flow control is sized for.

**REMOTE-9.27** When an SSH terminal attachment starts, the host shall pass the attached display owner's grid to the terminal factory, or the requesting client's PTY grid when there is no owner, before the factory can create a zmx session.

**REMOTE-9.28** When a terminal client opens an SSH session with a known viewport, the application shall send that grid in the initial PTY request before shell startup, including after paging falls back to legacy attachment.

**REMOTE-9.29** When a paged-v3 terminal receives a control frame before its attach request, the host shall close the child channel.

**REMOTE-9.30** While a paged-v3 terminal attach is pending, the host shall accept at most sixteen trailing control frames and one MiB of trailing wire data.

**REMOTE-9.31** When a terminal client attaches, its hello may declare that it opens links addressed to its device; peers shall treat a hello or ownership snapshot without that field as undeclared, and an undeclared field shall not appear on the wire.

**REMOTE-9.32** While a remote client leads a pane, the host shall keep its declaration that it opens links through visibility changes, control claims and a returning leader, and shall treat the leader as undeclared once it disconnects, attaches again without the declaration, attaches as a preview or loses control to a client without it.

**REMOTE-9.33** When an SSH terminal hello declares that the client opens links, the host shall record the declaration for the authenticated device in every accepted hello form and shall ignore the client ID that the hello claims.

**REMOTE-9.34** If a paired device may not manage worktrees on the host, then the host shall ignore its declaration that it opens links, so that graftty open never stores an offer the device can't list.

### REMOTE-10.x

**REMOTE-10.1** When an engine's callback surface (`onPTYData`) is installed before `start()`, the application shall not yield PTY output chunks into `inboundBytes` — the unselected delivery surface must not retain bytes nobody will ever drain.

**REMOTE-10.2** While a legacy SSH terminal consumer is stalled, the application shall bound queued output and backpressure its attach reader without losing bytes, and shall release queued output when the attachment closes.

### REMOTE-11.x

**REMOTE-11.6** If a terminal or control SSH child channel cannot open before its deadline, then the client shall fail the open and close the stalled transport so a subsequent connection can retry.

**REMOTE-11.7** When a pending SSH child channel open is cancelled, the client shall resume the caller with cancellation while preserving the shared parent transport and sibling channels.

**REMOTE-11.9** If an SSH subsystem reply does not arrive before its deadline, then the client shall abort the wait using elapsed time independently of the transport event-loop clock.

**REMOTE-11.12** When signaling authenticates a connection for one paired device, the host shall reject SSH user authentication from a different device before it can open a subsystem channel.

**REMOTE-11.14** When the user retries a failed mobile worktree connection, the application shall bypass the failure cooldown and dial a fresh host connection.

**REMOTE-11.23** If a pane-control or worktree-management RPC response does not arrive before its deadline, then the client shall fail that RPC with a timeout using elapsed time independently of the transport event-loop clock.

**REMOTE-11.24** When an SSH reply deadline or cancellation wins, the client shall run its abort action before resuming the waiting caller, so a caller can never act on a channel that is about to be torn down.

**REMOTE-11.25** When a pane-control RPC times out, the client shall invalidate its channel before resuming the caller and send later mutations on a fresh channel so a late reply cannot answer another request.

**REMOTE-11.26** When a pane-control caller is cancelled while awaiting a reply, the client shall consume that reply before sending a later mutation so cancellation cannot shift reply pairing.

**REMOTE-11.29** The client shall allow thirty seconds for a signaling request to complete, an SSH child channel to open, and a panes-state initial snapshot to arrive, so a link with multi-second round trips is not torn down as stalled.

### REMOTE-12.x — Mac-to-Mac Remote Access

**REMOTE-12.1** If the saved Remote Macs file exists but cannot be decoded, the application shall move it to a timestamped corruption backup before allowing a later save to create a fresh file.

**REMOTE-12.4** When Mac-to-Mac pairing succeeds, the application shall persist a saved Remote Mac using the pinned host identity, fingerprint, display name, protocol version, and advertised LAN/Tailscale routes.

**REMOTE-12.5** When the user connects to a saved Remote Mac, the application shall dial its saved Tailcat endpoint, refresh its pin metadata, and open the remote pane-state and pane-control environment.

**REMOTE-12.6** While connection setup or a live connection already exists for a Remote Mac identity, repeated connect requests shall reuse that one connection rather than dial another transport.

**REMOTE-12.7** While a saved Remote Mac is connected, its latest panes-state snapshot shall project remote worktree and pane rows beneath that Mac in the sidebar.

**REMOTE-12.8** If the user disconnects a Remote Mac while connection setup is suspended, the late setup result shall not overwrite the explicit offline state.

**REMOTE-12.9** When a Remote Mac owns a terminal surface whose live grid differs from the host snapshot, it shall request one owner resize and stop requesting once the host snapshot acknowledges that grid.

**REMOTE-12.12** If a cached Remote Mac connection is already in a terminal state when connect is requested, the registry shall evict and close it before dialing a fresh transport.

**REMOTE-12.13** When an obsolete Remote Mac pane subscription emits after disconnect or replacement, the registry shall discard that snapshot instead of overwriting the current sidebar projection.

**REMOTE-12.14** If a saved Remote Mac presents a host key that does not match its pinned fingerprint, the application shall fail closed, transition the Mac to needs pairing, and preserve that state through connection failure callbacks rather than treating reachability as renewed trust.

**REMOTE-12.15** When `graftty remote reconnect <name-or-id>` identifies a saved Remote Mac by its exact name or device ID, the application shall request reconnect through its existing connection flow without requiring a current worktree, reject unknown or ambiguous targets and Macs needing pairing, and acknowledge the request without waiting for connection establishment.

**REMOTE-12.16** When `graftty remote reconnect-client <name-or-id>` runs on a host Mac, the application shall target one authenticated connected viewing Mac by exact name or device ID, obtain its reconnect acknowledgement before closing that control channel, and have the viewer reconnect only that host through its existing connection flow; unknown, ambiguous, disconnected, or unsupported clients shall produce an error without disconnecting another peer.

**REMOTE-12.17** When the user selects an offline saved Remote Mac, the application shall request a replacement dial; if a live local connection exists, it shall reuse that connection without starting another transport.

**REMOTE-12.18** When an explicit reconnect arrives during an ordinary connection attempt, the application shall replace the weaker attempt with one signed replacement attempt and shall deduplicate further reconnects while that replacement attempt remains pending.

**REMOTE-12.19** When a Remote Mac receives an ownership snapshot acknowledging its live terminal grid, the application shall suppress matching resize requests from layout and native resize callbacks so the ownership exchange terminates.

**REMOTE-12.21** If a saved Mac's fingerprint differs from its current pin, then the application shall report a host-key mismatch that requires pairing before any Tailcat or direct SSH connect.

**REMOTE-12.22** When a cached Mac connection's pane feed is replaced while its transport state is being read, the registry shall use the current pane environment when returning the connection or tearing it down.

**REMOTE-12.23** When the Mac launches, a saved remote host disconnects unexpectedly or a connection attempt fails, the application shall connect to each affected host independently without waking it, doubling the delay from one second up to two minutes until connected, explicitly disconnected, removed or needing pairing.

### REMOTE-13.x

**REMOTE-13.1** While a Mac shares worktrees from a directly connected Remote Mac, the application shall preserve the remote split layout, replace resource identifiers with opaque one-hop aliases, and exclude any row that was already relayed by the downstream Mac.

**REMOTE-13.2** When GrafttyMobile connects to a Mac that has a live direct Remote Mac connection, the application shall expose that Remote Mac's repositories and worktrees as depth-one rows whose repository aliases match across listing and creation routes.

**REMOTE-13.3** When a paired Mac or GrafttyMobile client manages a remote worktree or downstream Mac connection, the application shall round-trip host presentation, repository, connection status, reconnect, create, pull, open, rename, delete, and acknowledgement requests over the authenticated worktree-management channel using opaque resource identifiers.

**REMOTE-13.5** While a Remote Mac is connected, when a remote worktree receives a new user-notify or agent-stop attention transition, the application shall deliver a macOS notification targeting that exact worktree or pane, but shall not replay attention already present in the first snapshot after connection.

**REMOTE-13.6** When an existing paired-device capability record predates worktree-management permission, the application shall inherit management permission from terminal control so upgrades neither silently revoke trusted Macs nor grant management to disabled peers.

**REMOTE-13.7** When a paired client opens the authenticated worktree-management subsystem, the host shall install the management handler only if that peer has worktree-management permission and shall reject and close the channel otherwise.

**REMOTE-13.8** While a Remote Mac is connected and the project column is disabled, the sidebar shall render Mac → repository → worktree → pane hierarchy using the same WorktreeRow and status line presentation components as local worktrees. @spec LAYOUT-2.233 A list row's view identity: its host and worktree, never its path alone, because two hosts can have worktrees at the same path.

**REMOTE-13.9** When a Remote Mac connection becomes unavailable, the application shall remove its cached worktree and repository rows so offline remote worktrees are not displayed or relayed.

**REMOTE-13.10** When GrafttyMobile creates a worktree, the Add Worktree sheet shall ask for the project first, then the destination host, loading that host's branches after any confirmed project setup.

**REMOTE-13.11** When a Remote Mac reconnects with user-notify or agent-stop attention that was not present in its final connected snapshot, the application shall deliver one summary notification for all newly observed items, keep unchanged attention silent, and target the first affected worktree or pane when the summary is activated.

**REMOTE-13.12** When several panes in one remote layout request a connection concurrently, they shall share the same connection attempt rather than cancelling earlier pane opens.

**REMOTE-13.13** When a user selects a closed remote worktree or a relayed client opens one, the owning Mac shall start the worktree without changing the owner's selected worktree.

**REMOTE-13.14** While a Mac displays a remote worktree, pane control requests shall be serialized per owning Mac so repeated split resize and layout commands cannot overlap the single-request channel, and a disconnect shall invalidate every command queued for the old connection.

**REMOTE-13.15** While a remote worktree is selected, the application shall route split, close, focus, zoom, resize, and equalize commands through that worktree's host-managed pane command handler.

**REMOTE-13.16** When a remote client wins the race to create a pane's zmx daemon, the host shall start that daemon in the pane's owning worktree directory.

**REMOTE-13.17** When a remote terminal transport closes unexpectedly, its host-managed adapter shall report the closure exactly once so the viewer can recreate the proxy without closing the owner's pane.

**REMOTE-13.18** When GrafttyMobile selects a closed local or relayed worktree over an authenticated management connection, the application shall open the worktree before navigating to its running pane layout.

**REMOTE-13.19** When the device controlling a relayed terminal reports its size, the application shall request automatic control from the pane's own host and apply that size once granted, without overriding another device's explicit takeover there; input shall claim ownership when needed, ownership loss shall permit a later reclaim, and the downstream owner's authoritative grid shall be reported back through the outer session.

**REMOTE-13.20** When multiple mobile split commands complete, the application shall focus the newest split-created pane confirmed by the snapshot unless a newer explicit selection superseded it.

**REMOTE-13.21** Remote worktree snapshots shall preserve the source of worktree-scoped attention so direct and relayed rows and macOS notifications retain agent-stop versus user-notify semantics.

**REMOTE-13.22** A successful remote split shall return the exact created pane session through direct and relayed pane-control responses so rapid split focus never depends on coalesced snapshot leaf order.

**REMOTE-13.23** Remote resize requests shall carry the viewing window's axis extent so the owning Mac applies the same ratio change as a local worktree, while hosts shall still decode legacy requests that omit that optional extent.

**REMOTE-13.24** While GrafttyMobile views a paired host, the application shall show each saved downstream host's connection state and allow an unavailable downstream host to reconnect from the mobile list.

**REMOTE-13.25** While a mobile client follows a pane through one intermediary Mac, the application shall relay current-screen checkpoints with their source grid, live bytes, and history pages in order, and forward history and checkpoint requests to the source Mac.

**REMOTE-13.26** When a relayed session has never had a display owner, the application shall preserve its reported source grid rather than publish the ownerless hello's echoed client dimensions.

**REMOTE-13.27** While a relay's mobile receiver is stalled, the application shall stop taking output from the upstream terminal once the relay's bounded queue is full, without closing the attachment or dropping terminal events, and shall resume in order when the receiver drains the queue.

**REMOTE-13.28** When a paged relay receives process exit while its bounded output queue is full, the application shall retain and deliver the exit status after the queued terminal events.

**REMOTE-13.29** When a relayed terminal receives a burst of small output frames within its byte and event limits, the application shall preserve all output in order and shall keep the attachment open until the source ends.

**REMOTE-13.30** If a worktree snapshot carries an attention source or timestamp without attention text, then the application shall treat the worktree as having no worktree-scoped attention.

**REMOTE-13.31** When a client sends a worktree-management request over a remote host link, it shall open a dedicated worktree-management channel for that request and close the channel whether the open, the send, or neither fails.

**REMOTE-13.32** When a paged relay reports checkpoint or grid dimensions, the application shall publish the size callback only after earlier output events have been consumed.

**REMOTE-13.42** When a host publishes a project or worktree, the application shall carry its origin key, activity time, and ranks as optional fields, so payloads from older hosts decode with those fields absent.

**REMOTE-13.43** When a host's worktree is reachable both directly and through another host, the application shall list it once, using the direct route.

**REMOTE-13.44** When a client sets a rank on a relayed project or pinned worktree, the relaying Mac shall forward the write to the owning host using that host's identifiers.

**REMOTE-13.45** When the user adds a worktree, the application shall offer existing checkouts and paired hosts that need project setup, preferring a reachable existing checkout by default.

**REMOTE-13.46** When the user changes host in Add Worktree, the application shall keep the typed name and clear a selected branch that doesn't exist on the new host.

**REMOTE-13.47** While a paired host has saved wake addresses, the client shall keep its last reported projects and worktrees across launches, and shall delete them when the host is forgotten.

**REMOTE-13.48** While a host has no live report but has saved wake details, the application shall keep its cached rows visible and dim, label them not connected, and list other unreachable hosts on one offline line.

**REMOTE-13.49** While the Mac or mobile host manager is open, the application shall list each downstream host with its intermediary Mac and preserve separate routes to the same destination.

**REMOTE-13.50** When a user connects a downstream host from Mac or mobile, the application shall send its device ID and fingerprint through the selected intermediary, prevent duplicate pending requests on that route, and display rejected or unavailable replies.

**REMOTE-13.51** While a Mac receives a downstream host's worktrees through a paired Mac, the application shall show those worktrees in unified projects, prefer direct deliveries, and exclude rows owned by this Mac.

**REMOTE-13.52** When a Mac opens a downstream worktree, the application shall route terminal and management identifiers through the paired intermediary, retain the downstream owner, and keep its aliases out of paired-client snapshots and request handlers.

**REMOTE-13.53** When an intermediary disconnects after reporting downstream hosts, the application shall retain its known routes for an explicit reconnect, keep background polling quiet, and remove the routes when that intermediary is forgotten.

**REMOTE-13.54** When a Mac selects a worktree relayed by its paired intermediary, the viewer shall display its terminal layout and send pane commands using that intermediary's session identifiers.

**REMOTE-13.55** When a Mac opens a remote worktree or its viewer terminal on demand, the application shall make a user-selection connection attempt that may wake the saved host.

**REMOTE-13.64** When mobile saves a recent pane, the application shall retain its destination owner alongside the delivery host so reopening can resolve a different direct or relayed path.

**REMOTE-13.65** While the mobile host list is open, the application shall render each relay host as an indented row beneath its paired intermediary Mac and preserve a separate reconnect action for each route.

**REMOTE-13.66** While an explicitly selected remote worktree resolves its route, the application shall show a connecting screen, and shall remove that screen when the route resolves, when resolving fails for a pane, or when any other navigation supersedes the selection.

**REMOTE-13.67** When a Mac relays a worktree to a paired viewer, the application shall map live and retained agent sessions and their native previews to the same aliases as pane inventory.

**REMOTE-13.68** When the user picks another host in Add Worktree, the application shall replace the sheet with that host's sheet once its branches load, without waiting out a dismissal, and a sheet that finishes or cancels after being replaced shall not close its replacement.

**REMOTE-13.69** While another host loads its branches for an Add Worktree sheet, the application shall show that host as loading and disable the sheet's fields and Create, then present that host's sheet only if the loading sheet is still open, and if loading fails, keep the sheet with its input and show the failure in the sheet.

**REMOTE-13.70** When a paired client requests deletion of a pinned linked worktree, the host shall require the worktree to be unpinned before running Git, even for a forced deletion.

**REMOTE-13.71** While an Add Worktree sheet is open, the application shall leave it open when the user chooses Add Worktree from the menu or presses Command-T, rather than replace it and discard its input.

**REMOTE-13.72** When a user confirms project setup on a paired host, the host shall prepare the checkout, install only the selected missing agents, and return its registered repository for ordinary worktree creation.

**REMOTE-13.73** When a user finishes setting up an empty runner and creates a worktree, the runner shall start its pane in a linked worktree of the newly registered checkout.

**REMOTE-13.74** When a paired host prepares a checkout, it shall reuse the same origin across Git mirror rewrites and retries, and choose a separate checkout if another project or directory occupies the destination.

**REMOTE-13.75** If the selected project has a known Git origin, then paired host setup shall accept an equivalent clone URL and reject a different repository before changing the host.

**REMOTE-13.76** When a runner refreshes branches to list a repository, the application shall report worktree mounts discovered by that refresh.

**REMOTE-13.77** When a paired Mac sets up a project from an existing linked worktree, the application shall return the registered main checkout and its refreshed branches.

**REMOTE-13.78** When the user copies a project to a paired host, setup shall transfer committed local branches and tags over the paired connection and register the checkout without contacting its origin.

**REMOTE-13.79** When the user chooses an interactive origin clone, setup shall run Git on a host PTY and carry its prompts and the user's input over the authorized paired connection.

**REMOTE-13.80** When runner setup reports skipped configuration, the application shall show the total and each item's full name and reason. While the iPhone setup sheet awaits acknowledgment, the application shall let the user scroll through all skipped items and keep Continue and Cancel reachable at every supported text size.

**REMOTE-13.81** When a user runs graftty host cp with a paired host as either or both endpoints, the CLI shall copy one regular file through the selected connections and publish the destination only after receiving the complete file.

**REMOTE-13.82** When opening an SSH terminal, the host shall require a nonempty single-component session name without whitespace, NUL, a leading dash or a dot-directory name.

**REMOTE-13.83** When a preview names a recipient, the host shall disclose its offer and bytes only to that authenticated device or a local viewer.

**REMOTE-13.84** When the runner observes a changed authorization grant, it shall close the transport registered under the previous grant even if its key has not changed.

**REMOTE-13.85** When a remote terminal requests a local session name, the Mac shall require a registered pane session before preparing its launch.

**REMOTE-13.86** When copying a shallow repository or moving a branch from a shallow repository, the application shall preserve its shallow history boundaries without contacting origin, keep non-shallow destinations non-shallow when ancestor commits already exist, and tolerate an empty shallow file.

**REMOTE-13.87** When skipped skills include a destination skill collision and an overwrite handler is provided, SkippedSkillsNotice shall offer Overwrite Changed Skills, apply the overwrite, and continue once resolved.

**REMOTE-13.88** When WorktreeMigrationSheet opens for a specific worktree path, the application shall preselect that worktree's live entry rather than require picking it again.

**REMOTE-13.89** When the agent Mac sustains pressure, the application shall offer expansion once per busy period and stop dispatch after sustained recovery or stale measurements.

**REMOTE-13.90** When a user allows Compute Expansion, the application shall remember the paired identity and approved project across restarts and stop new transfers on revocation or unpairing.

**REMOTE-13.91** When an agent offers independent work, the application shall use a private verified working copy, preserve the relative directory and arguments, exclude ignored files, and leave subsequent edits untouched.

**REMOTE-13.92** While a paired host has a compute reservation, the application shall reject competing reservations and only return a job’s result to its authenticated owner.

**REMOTE-13.93** When local pressure changes, the application shall give supported agents temporary guidance at an existing hook without dropping inbox context or changing stop decisions.

**REMOTE-13.94** While a paired viewer is connected, the application shall include compute activity in host summaries and preserve compute requests and results across both control channels.

**REMOTE-13.95** When an agent offers work through remote run, the CLI shall preserve every argument after the separator and keep job status queries separate from submissions.

**REMOTE-13.96** When a directly paired computer submits a compute job, the host shall verify terminal and worktree access, require the matching project and commit, and reconcile repeated starts without running twice.

**REMOTE-13.97** When the agent Mac restarts with pending work, the application shall recover the original host, job, snapshot and assignment without replaying source or arguments.

**REMOTE-13.98** When Graftty first offers compute for a project and destination, the Mac shall explain automatic reuse, identify the project and computer, and allow deferring the offer.

**REMOTE-13.99** When a relaying Mac promotes a downstream repository for Add Worktree, the application shall preserve its default agent provider and installed agent list without exposing direct-only runner setup capabilities.

**REMOTE-13.100** When a Mac relays a terminal from another host, it shall attach there as itself without declaring that it opens links, bundling its hello, visibility and resume cursor into the attach.

**REMOTE-13.101** When a Mac relays a worktree's files, it shall omit and refuse to read every file that the owning host addressed to one device to open.

**REMOTE-13.102** When the user adds a worktree on Mac or mobile, the application shall use the destination's saved configuration unless the user explicitly selects a source to copy from.

**REMOTE-13.103** When the user changes the destination host in mobile Add Worktree, the application shall discard the configuration source and skill overwrite choices made for the previous host.

### REMOTE-14.x — Shared project navigation

**REMOTE-14.1** When a host publishes sidebar metadata, the application shall preserve the original worktree snapshot fields and decode older snapshots without navigation metadata.

**REMOTE-14.2** When a client requests a project move, worktree move, icon, or occurrence acknowledgement, the application shall round-trip stable ordering identities separately from opaque resource routes.

**REMOTE-14.3** When a snapshot supplies folder ancestry, the client shall preserve nested folders and sibling order without interpreting opaque worktree routes as filesystem paths.

**REMOTE-14.4** When attention crosses the authenticated wire, the application shall preserve subsecond occurrence identity so identical requests within one second cannot acknowledge each other.

**REMOTE-14.5** When a directly connected Mac omits sidebar metadata, the application shall namespace fallback project identities by the owning Mac and preserve them across one-hop routing.

**REMOTE-14.6** When folder metadata is published, the application shall retain native virtual-folder labels and identities, including separate folders with the same display name.

**REMOTE-14.7** When remote project metadata arrives during refresh, the application shall derive project contents and removal authority from the same per-owner snapshot.

**REMOTE-14.8** When sidebar metadata arrives before its worktree callback is applied, the application shall retain the previous complete snapshot and reject navigation reconciliation against rows from a different snapshot.

**REMOTE-14.10** When an attention target is opened on an owner without exact acknowledgement support, the application shall preserve host attention rather than acknowledge unrelated or newer requests.

**REMOTE-14.11** When a viewed agent stop is acknowledged remotely, the application shall clear only that stop occurrence and preserve newer stops and unrelated prompts.

### REMOTE-20.x

**REMOTE-20.1** When a saved remote host has no transport field or a legacy WebRTC transport, the application shall use Tailcat.

**REMOTE-20.2** When a remote host uses direct SSH, the application shall persist its explicit Graftty endpoint with default port 8801.

**REMOTE-20.3** When a paired peer connects over direct SSH, the application shall authenticate and dispatch existing Graftty subsystem channels over TCP.

**REMOTE-20.4** If a direct SSH host key is unpinned or a peer lacks trust or terminal control, then the application shall reject the connection.

**REMOTE-20.5** While distinct paired peers use direct SSH, the application shall keep their connections independent and close revoked peers before rejecting fresh authentication.

**REMOTE-20.7** When a paired peer reconnects over direct SSH, the application shall authenticate a fresh session and prevent stale teardown from closing the replacement.

**REMOTE-20.8** If direct SSH is selected without an explicit endpoint, then the application shall reject the connection before dialing a transport.

**REMOTE-20.9** When a saved direct SSH host connects or reconnects, the application shall dial its explicit endpoint and build the pane environment.

**REMOTE-20.10** While a peer is authenticated over direct SSH, the application shall enforce its worktree management and port tunnel capabilities for each channel.

**REMOTE-20.11** If direct SSH negotiation fails, then the application shall report the original connection error and retain it in the failed state even when the transport closes before the caller resumes.

**REMOTE-20.12** When a direct SSH hostname resolves to IPv4 and IPv6, the application shall authenticate the successful connection without failed address attempts closing its authentication waiter.

**REMOTE-20.14** When a Linux TCP tunnel receives EOF with forwarded writes pending, the application shall finish those writes before closing the destination.

**REMOTE-20.15** When a direct SSH connection dials its host, the application shall run the connection on NIO's shared event loop group rather than starting an event-loop thread per connection.

**REMOTE-20.16** If a direct SSH connection is closed while it is still waiting for authentication, then the pending connect shall fail and return rather than wait forever.

**REMOTE-20.17** When the direct SSH listener's bind host is a numeric IP address such as `::`, the application shall bind that address without name resolution, so the listener starts on a Linux host with no non-loopback IPv6 address.

**REMOTE-20.19** When the host accepts an SSH byte stream without a TCP listener, the application shall authenticate the paired client and dispatch the existing Graftty subsystem channels.

**REMOTE-20.20** If an SSH byte-stream connection presents an unpaired client key or an unpinned host key, then the application shall reject authentication before exposing Graftty subsystems.

**REMOTE-20.21** While a paired client uses an SSH byte stream, the application shall enforce its channel capabilities and close its active connection when its pairing is revoked.

**REMOTE-20.22** If SSH stream admission rejects an invalid input handle, then the application shall retain the caller's handles and accept a subsequent valid stream.

**REMOTE-20.23** When the host closes an SSH stream server, the application shall close its active streams and accept fresh authenticated streams after restarting.

**REMOTE-20.24** When a user renames a saved remote host, the application shall retain the chosen name across relaunch and rediscovery while preserving connection settings and trust identity.

### REMOTE-21.x

**REMOTE-21.1** When Linux setup receives an OpenSSH alias or user destination, the application shall preserve that destination and quote remote arguments without accepting SSH option injection.

**REMOTE-21.2** If the destination lacks a supported Linux CPU architecture or required capabilities, then the application shall stop setup with an actionable error without rejecting a distribution version alone.

**REMOTE-21.3** When Linux setup imports a project, the application shall preserve all local branch and tag history including unpushed commits, check out the selected branch, and exclude working changes, untracked files, and ignored files.

**REMOTE-21.4** When Linux setup retries a repository import, the application shall reuse only its own clean checkout at the imported commit and refuse unrelated, dirty, or advanced destination repositories.

**REMOTE-21.5** If OpenSSH rejects the host key or authentication, then the application shall explain how to resolve it with system SSH without disabling host-key verification.

**REMOTE-21.6** When Linux setup validates a plan, the application shall reject overlapping destination names, relative destination roots, origins containing private URL credentials, origins starting with a hyphen, and invalid SSH URL usernames.

**REMOTE-21.7** While Linux host setup is running, the application shall display its current step, prevent duplicate starts, and offer cancellation; after failure it shall retain the plan for retry.

**REMOTE-21.8** When Linux setup installs a release, the application shall use an explicit version and architecture archive, verify its SHA-256 checksum, install a user service, and exchange only public identity over authenticated OpenSSH.

**REMOTE-21.9** When a development archive is selected, the application shall transfer that archive over authenticated OpenSSH without fetching a release or transferring private credentials.

**REMOTE-21.10** When Linux setup is cancelled during an OpenSSH command, the application shall terminate the bootstrap process and stop subsequent setup commands before allowing a retry.

**REMOTE-21.11** When Linux setup completes, the application shall pin the public identity obtained over authenticated OpenSSH and use the resolved hostname with the Graftty SSH port; if that identity conflicts with a saved device or endpoint, then the application shall reject it without replacing trust.

**REMOTE-21.12** When a remote setup command fails, the application shall identify the operation and exit status, preserve available output, and explicitly report when no output was returned.

**REMOTE-21.13** When Linux setup stages an archive, the application shall verify its runner, CLI, and terminal binaries can execute before invoking the installer, and report incompatible binaries without changing the installed service.

**REMOTE-21.14** When Linux setup probes an archive, the application shall stage it privately on the configured installation data filesystem and remove only that staging directory after completion.

**REMOTE-21.15** When Linux setup installs a user service, the application shall enable and verify lingering for the authenticated user without interactive authorization, or stop before installation with an actionable administrator command.

**REMOTE-21.16** When an agent CLI already exists in the login shell PATH, Linux setup shall verify it without installing or replacing it.

**REMOTE-21.17** When a selected agent CLI is absent, Linux setup shall download its official installer with bounded commands and verify the installed executable before continuing.

**REMOTE-21.18** If agent discovery, download, installation, or verification fails, Linux setup shall report the provider and retry guidance without replacing an existing executable.

**REMOTE-21.19** When agent setup is retried or login profiles print output, Linux setup shall preserve PATH precedence, isolate profile output, and install only executables still missing.

**REMOTE-21.20** When CLI Linux auto-setup prepares a host, the application shall ensure Claude Code and Codex are available before pairing, and stop with a provider-specific error if installation fails.

**REMOTE-21.21** When a Linux host launches panes or provider plugin commands, the application shall retain the configured login shell's provider paths and make user-local native installs available without replacing earlier PATH entries.

**REMOTE-21.22** When graftty remote setup-linux runs, the CLI shall require an explicit release or archive, resolve selected repositories and branches, and reuse Linux setup with the running Mac app's public identity.

**REMOTE-21.23** When the local CLI provisions a Linux host, the socket protocol shall carry only the public client identity and the complete setup result, rejecting invalid SSH destinations.

**REMOTE-21.24** When Linux setup is completed through the CLI or UI, the shared save operation shall persist its direct endpoint and reject changed device or endpoint identities before mutating trust.

**REMOTE-21.25** When CLI Linux setup is cancelled while resolving a project, the application shall stop before subsequent Git probes or remote setup commands.

**REMOTE-21.26** When Linux setup reports agent tool outcomes, the application shall bound failure diagnostics and emit concise success messages before serializing the setup result.

**REMOTE-21.27** When the application runs a command on an installed Linux runner, the application shall invoke graftty-runner, or the graftty-host command of an install that predates the rename.

**REMOTE-21.28** The CLI shall accept graftty remote add-runner as another name for graftty remote setup-linux.

**REMOTE-21.29** If a staged Linux archive has no graftty-runner executable, then the application shall report that the archive predates the runner rename, rather than a CPU or library incompatibility, without changing the installed service.

**REMOTE-21.30** When setting up a new runner whose archive listens on Tailcat, the application shall bind its SSH and HTTP listeners to loopback; if the archive predates Tailcat, then the application shall bind them to all interfaces so the Mac can reach them directly.

**REMOTE-21.31** When graftty remote add or its add-runner alias receives an invite, the CLI shall redeem it through the running app instead of installing over SSH.

**REMOTE-21.32** When graftty remote setup-linux prints its JSON result, the CLI shall omit the runner's Tailcat endpoint.

**REMOTE-21.33** When a Mac without a timeout utility installs an agent, setup shall pass the login PATH to the installer and find the installed executable in the user's local bin directory.

**REMOTE-21.34** When a non-root runner prepares its bundled agent plugins, the application shall create user-owned, writable snapshots without requiring ownership of the installed resources.

**REMOTE-21.35** When OpenSSH setup prepares an agent tool, the application shall transfer the local user plugin inventory and its enabled and disabled choices to the installed runner.

**REMOTE-21.36** When Linux setup is asked for the latest published release, the application shall install the newest stable release that publishes an archive and checksum for the host architecture, and name that version in its progress.

**REMOTE-21.37** When the Linux setup sheet opens in a development, nightly, or CI build, the application shall leave the release version blank so setup installs the latest published release, and prefill the app version otherwise.

**REMOTE-21.38** If a release archive download fails, then the application shall report that the version may have no published Linux archive for the host architecture and suggest the latest release.

**REMOTE-21.39** When Linux setup imports a shallow repository, the application shall preserve its committed local branches, tags, and shallow boundaries without requiring full history beforehand.

### REMOTE-22.x

**REMOTE-22.1** When a headless host opens a worktree, the application shall start and persist its zmx pane without waiting for a visible client.

**REMOTE-22.2** When a headless host restarts, the application shall retain saved pane session IDs and reuse surviving zmx sessions without rerunning startup commands.

**REMOTE-22.3** When a headless host splits, resizes, or closes a pane, the application shall persist the layout and terminate only the explicitly closed zmx session.

**REMOTE-22.4** If headless pane startup fails, then the application shall preserve the prior persisted layout and return an error.

**REMOTE-22.5** When a headless host receives local team messages and agent hooks, the application shall persist inbox messages, publish a reported brief immediately, and expose its completion attention on the next stopped turn.

**REMOTE-22.6** When a headless host registers a repository, the application shall discover its Git worktrees and persist one canonical registration.

**REMOTE-22.7** When a headless host shuts down, the application shall detach clients while preserving zmx sessions for restart.

**REMOTE-22.8** When a headless host consumes a file-based stopped-turn recap, the application shall persist the recap and clear it only after matching provider progress.

**REMOTE-22.9** When Git worktree membership or branches change externally, the headless host shall reconcile saved worktrees and publish branch choices for the remote client.

**REMOTE-22.10** When a headless host creates or deletes a linked worktree, the application shall mutate Git, persist registration, and start or terminate its pane sessions.

**REMOTE-22.11** When the headless host receives an administration request on its private Unix socket, the application shall return the live runtime state.

**REMOTE-22.12** When a headless host chooses storage and socket paths, the application shall honor absolute state and XDG overrides and keep fallback CLI socket discovery consistent.

**REMOTE-22.13** When headless agent setup is requested for one provider, the application shall install only that provider's Graftty plugin, migrate its legacy plugin after verifying the replacement, and report actionable errors for a missing provider CLI.

**REMOTE-22.14** While the headless host owns its process lease, explicit agent-plugin setup shall remain available without changing host configuration or identity, and plain setup shall remain exclusive.

**REMOTE-22.15** When the headless host service starts its direct SSH listener, the application shall immediately serve authenticated team roster requests through the configured runtime handler.

**REMOTE-22.16** If the headless SSH listener cannot bind, then the application shall keep its readiness administration socket unavailable and clean up local control sockets.

**REMOTE-22.17** When notifications, pin changes, or attention acknowledgements arrive while a headless pane starts, the application shall preserve those updates when publishing the opened or split pane.

**REMOTE-22.18** When a headless host has a project image, the application shall advertise its revision and serve its bytes only for the registered repository and matching revision.

**REMOTE-22.19** When a headless host sends a bounded source image, the application shall verify its revision and cache a thumbnail no larger than 64 pixels while rejecting invalid or oversized images.

**REMOTE-22.20** When host maintenance selects a Graftty release, the application shall choose the newest published release with both the host architecture archive and checksum, independently of the Mac bundle version.

**REMOTE-22.21** When an older saved remote host lacks maintenance metadata, the application shall preserve its pairing and leave the system SSH destination unset rather than reuse the Graftty listener.

**REMOTE-22.22** If maintenance discovers a different Graftty identity at the system SSH destination, then the application shall reject it before changing tools, service, pairing, or repositories.

**REMOTE-22.23** When a selected maintenance component fails, the application shall retain other component outcomes and report partial failure without claiming every component succeeded.

**REMOTE-22.24** When maintenance is cancelled, the application shall stop subsequent components and describe an interrupted component's remote outcome as unknown.

**REMOTE-22.25** When selected agent tools are installed on Linux, the application shall use bounded official native installers, verify their executable versions in the user's local bin directory, and keep authentication separate.

**REMOTE-22.26** While a trusted Linux runner is connected, the application shall offer Update Runner; direct SSH transport alone shall not identify a host as a Linux runner.

**REMOTE-22.27** When Linux host maintenance restarts Graftty, the installer shall preserve the existing service options and require effective KillMode=process without rerunning setup or importing projects.

**REMOTE-22.28** When rediscovery or repeat pairing saves an existing host without maintenance metadata, the application shall preserve its validated system SSH destination; an explicit update shall allow clearing it.

**REMOTE-22.29** When maintenance verifies an existing Linux identity, the application shall compare its exact public key and device ID without transferring private identity data or interpreting identity text as executable code.

**REMOTE-22.30** If the installed Graftty build is newer than the available release or cannot be compared with it, then the application shall require explicit replacement selection before installing that release.

**REMOTE-22.31** When maintenance reconnection is cancelled during teardown, the application shall clear the cancelled connection attempt so a later Connect can recover.

**REMOTE-22.32** When maintenance installs Graftty before agent tools, the application shall verify the reviewed identity and version under the installer lock and continue later components against the installed release without repeating pairing or imports.

**REMOTE-22.33** When fresh Linux setup installs selected missing agent tools, the application shall report each tool outcome before later identity or project setup failures, preserving existing installations and keeping sign-in separate.

**REMOTE-22.34** If the installed Linux service does not own the inspected paired host's state lease, then the application shall reject Graftty maintenance before stopping or replacing that service.

**REMOTE-22.35** When maintenance updates a valid service with whitespace around its executable assignment, the application shall replace exactly one host executable path before restarting and preserve unrelated settings.

**REMOTE-22.36** When maintenance reconnection is cancelled after dialing begins, the application shall cancel that dial, reject connected publication, and allow a later connection to recover.

**REMOTE-22.37** When a caller cancels while sharing another caller's connection attempt, the application shall reject the cancelled caller without cancelling the shared connection.

**REMOTE-22.38** When a headless runtime receives an explicit agent installer, automatic provider setup shall retain its CLI hook path.

**REMOTE-22.39** When a headless host advertises agent prompt staging, the application shall replace bare agent fallback commands with a staged structured or bootstrap prompt, preserve legacy explicit commands without structured prompts, and deliver the selected prompt unchanged to the provider.

**REMOTE-22.40** When a headless host publishes a pane that has not reported a title, the application shall send an empty title, as Mac hosts do, so clients apply their own untitled-pane fallback (IOS-4.10) instead of a host-supplied placeholder.

**REMOTE-22.41** If a headless host worktree has no on-disk checkout, then the application shall omit its cached divergence stats from the published row.

**REMOTE-22.42** When a headless host receives an attention-only provider hook, the application shall answer an empty hook output without consulting the team inbox, even for an untracked worktree.

**REMOTE-22.43** When a headless host receives a provider hook for a pane in the caller's worktree, the application shall publish that pane busy from prompt submission through tool use and idle at a stop, a session start, or a blocking attention reason, and shall ignore panes outside the caller's worktree.

**REMOTE-22.44** When a headless host renders session-start instructions for the main checkout, the application shall key them by the repository's refreshed default branch, falling back to the saved hint.

**REMOTE-22.45** When a headless host records a provider's stopped turn, the application shall label it with the provider's display name and drop a stop older than that session's recorded progress.

**REMOTE-22.46** When a headless host receives provider hooks for a session that raised blocking attention, the application shall keep that attention through PreToolUse and clear it on PostToolUseFailure.

**REMOTE-22.47** When a headless host receives a notification with an auto-clear duration, the application shall store the normalized duration on the attention it persists.

**REMOTE-22.48** When a headless host receives a team send or message for a graftty-mac address, the application shall forward it to the paired peer only for a tracked caller.

**REMOTE-22.49** When a headless host receives a provider hook without a caller agent ID, the application shall resolve the agent from the provider session's presence record before delivering its targeted messages.

**REMOTE-22.50** If a headless host receives a worktree creation request from an untracked caller, with an invalid worktree name, with an agent prompt but no agent runtime, or with an obsolete prompt loader, then the application shall reject it with the Mac app's message before acknowledging an operation.

**REMOTE-22.51** When a headless host receives a worktree creation request with an explicit base, the application shall resolve the base in the caller's worktree before acknowledging the operation, and shall reject a base that does not resolve.

**REMOTE-22.52** When a headless host accepts a worktree creation request, the application shall show a creating row for the destination before acknowledging it, and shall reject a destination that is already tracked or an existing branch that is already checked out.

**REMOTE-22.53** When a headless host creates a new branch without an explicit base, the application shall start it from the branch that origin names as its default rather than from the main checkout's current HEAD, as the Mac app does.

**REMOTE-22.54** If a headless host is polled for a worktree creation or removal that it does not retain, then the application shall answer with the Mac app's unknown-or-expired message, and launch rendezvous results shall expire after the retention period while creation diagnostics remain on the worktree row.

**REMOTE-22.55** When paired Macs create or poll worktrees on a headless host with the same operation ID, the application shall retain independent operations for each peer and the local CLI, and shall reject a stranger's status poll.

**REMOTE-22.56** When a headless host creates or removes a linked worktree, the application shall send the team's member-joined or member-left event to the main checkout, as the Mac app does.

**REMOTE-22.57** If a headless host receives a worktree removal request for an unknown worktree, the main checkout, a pinned worktree without --pinned, or a worktree whose removal is already pending, then the application shall reject it with the Mac app's message before acknowledging, and shall recheck the pin before Git runs.

**REMOTE-22.58** If Git refuses to remove a headless worktree because of local changes, then the application shall report Git's message with the worktree's `git status --short` output and allow a forced retry.

**REMOTE-22.59** While a headless host removes a worktree, the application shall show it as deleting, and if Git refuses the removal, the application shall restore the worktree's prior state.

**REMOTE-22.60** If a paired client asks a headless host to delete a worktree that is still being created or removed, then the application shall reject the request and leave the row to the operation that owns it.

**REMOTE-22.61** If a headless host cannot save a new worktree's initial agent task, then the application shall reject the creation and drop its creating row from saved state as well as from the live model.

**REMOTE-22.62** When a headless host removes a worktree, the application shall drop the worktree's cached diff statistics, so a worktree created later at the same path starts without them.

**REMOTE-22.63** If Git refuses a headless worktree creation, then the application shall report Git's message as the operation's error, as the Mac app does.

**REMOTE-22.64** When a paired client creates or deletes a worktree on a headless host, the application shall use the Mac's create-failed, not-found, invalid, and git-failed error codes, report Git creation failures with the Mac's message, and include short status only when forceAllowed is true.

**REMOTE-22.65** When a headless host answers agent-completion or remote-team requests that read presence, the application shall decode presence files off the main actor while preserving responses and request errors.

**REMOTE-22.66** While a headless host publishes its projects, the application shall give each an id unique to that host, so two hosts with the same checkout path stay separate members of a merged project.

**REMOTE-22.67** When maintenance checks which service owns the paired state, the application shall query graftty-runner.service, or graftty-host.service on an install that predates the rename.

**REMOTE-22.68** When Linux setup installs a selected missing Antigravity, the application shall run the official Antigravity installer for the agy command and report an Antigravity outcome, without installing another provider in its place.

**REMOTE-22.69** When maintenance replaces a custom Antigravity linked from the user's local bin directory, the application shall install the native agy executable in place of that link rather than report the custom build as replaced.

**REMOTE-22.70** If Git refuses to remove a vanished worktree on a paired runner, then the application shall dismiss its row without overriding Git's lock.

**REMOTE-22.71** While the host administration socket is at its client limit, the application shall promptly reject new clients and release idle or stalled connections at their I/O deadlines.

**REMOTE-22.72** When Update Runner syncs agent tools with skill overwrite enabled, the application shall transfer each selected provider's local user skills and plugins with overwrite requested after verifying the runner's identity.

**REMOTE-22.73** If another process already holds the host lease, then the application shall report the host as busy and close only its own lock file descriptor.

### REMOTE-23.x

**REMOTE-23.1** When reading Linux process identity, the application shall parse process names containing spaces and closing parentheses without shifting the parent PID or start time fields.

**REMOTE-23.2** If Linux process metadata is missing or malformed, then the application shall report no process identity.

**REMOTE-23.3** When querying a running host process, the application shall return a stable start identity, its parent PID, its process name, and its current working directory.

**REMOTE-23.4** When writing host control data, the application shall support both Unix sockets and regular file descriptors.

**REMOTE-23.5** When a local host peer connects over a Unix socket, the application shall obtain its operating-system user ID.

**REMOTE-23.6** When opening instructions beneath an approved directory, the application shall reject symlinks in every path component and parent-directory traversal.

**REMOTE-23.7** While running on Linux, the application shall place the Attention handoff under a private XDG runtime directory or a private directory in the user's home.

**REMOTE-23.8** When the host ignores termination signals for its event loop, the application shall restore normal termination signals in spawned terminal processes.

**REMOTE-23.9** When a host consumes Attention events, the application shall retain events for worktrees owned by another host.

**REMOTE-23.10** If an Attention event handler cannot persist its result, then the application shall retain the event for retry.

**REMOTE-23.11** When Linux panes allocate PTYs concurrently, the application shall resolve each master's own slave path without sharing mutable lookup storage.

### REMOTE-24.x — Mac remote worktree viewer

**REMOTE-24.1** While a split request for a remote worktree is in flight, the application shall send later split and close requests for that worktree in order after the first split resolves.

**REMOTE-24.2** When a queued remote split completes with its created session, the application shall retarget later mutations queued against the split source under the same focus intent to the created pane.

**REMOTE-24.3** If the user explicitly focuses or selects a pane while a remote split is in flight, then the viewer shall neither move focus to the pane that split creates nor retarget commands queued after that intent.

**REMOTE-24.4** If a remote split fails with a cancelled or downstream-unavailable code, then the viewer shall drop every queued mutation for that worktree, alerting only for downstream-unavailable; for any other error the viewer shall continue with the next queued mutation and show the error unless its code is no-matching-split.

**REMOTE-24.5** When a host answers a remote split with a bare ok, the viewer shall keep that split in flight until a snapshot shows a new pane and shall then send the next queued mutation; if ten seconds elapse first, the viewer shall cancel that worktree's queued mutations and report the timeout.

**REMOTE-24.6** When a remote close succeeds, the Mac viewer shall remove the closed terminal surface and focus an available replacement before the next snapshot arrives, and shall ignore commands from the final closed pane until a snapshot catches up.

**REMOTE-24.8** When a remote surface closes unexpectedly or fails to open, the viewer shall wait 750 ms before retrying, double successive retry delays up to thirty seconds, reset the delay after a surface survives thirty seconds, and retry only while its worktree is selected and the host still lists the pane.

**REMOTE-24.9** When the window disappears, the viewer shall destroy every remote surface while keeping the worktree selection, so that the next snapshot recreates the surfaces; the panes' registered command handlers shall not keep the viewer alive.

**REMOTE-24.11** When the user selects a closed remote worktree, the viewer shall ask the host to open it and show it as opening until a snapshot shows it no longer closed; if the open fails, the viewer shall show the error and stop showing it as opening.

**REMOTE-24.12** When a snapshot shows the pane a remote split created before the split response arrives, and no explicit intent intervened, the viewer shall focus the created pane once the response arrives.

**REMOTE-24.13** While remote pane mutations are queued or in flight, the viewer shall publish a change only when its selection, workspace, terminal slots, or opening state changes, so queue bookkeeping alone does not re-evaluate the window.

**REMOTE-24.14** If a dispatched remote split or close has no reply after thirty seconds, then the Mac viewer shall report the timeout, cancel that worktree's queued mutations, and ignore the expired dispatch's late result.

**REMOTE-24.15** When a snapshot reveals a split-created pane after the split response, the viewer shall focus the created pane unless a newer user intent superseded the split.

**REMOTE-24.16** When the viewer returns to a remote worktree without naming a pane, it shall focus the session last selected in that worktree's workspace rather than the worktree's first pane.

**REMOTE-24.17** If a remote terminal surface cannot be created, then the viewer shall close the newly opened socket before scheduling a retry.

**REMOTE-24.18** While a legacy split waits for a pane snapshot, the viewer shall continue sending pane mutations for other worktrees.

**REMOTE-24.19** When a remote workspace disappears after another worktree registers its pane commands, the viewer shall retain the newer worktree's command handler.

**REMOTE-24.20** When the Mac viewer tears down its surfaces, the application shall cancel outstanding pane RPCs and their deadlines.

**REMOTE-24.21** While a pane RPC occupies a host's control channel, the application shall queue other requests for that host and start their reply deadlines when dispatched.

**REMOTE-24.22** If a remote close succeeds before the split-created target first appears in the feed, then the application shall exclude that target from an intermediate snapshot that still contains it.

**REMOTE-24.23** If a close removes the focused pane before a split-created replacement appears in the feed, then the application shall offer that replacement when the snapshot confirms it.

**REMOTE-24.24** If a terminal open finishes after its viewer is released, then the application shall close the socket without retaining the viewer or creating a surface.

**REMOTE-24.25** When a viewer closes a remote pane, it shall ask the host to refuse if the pane is running something, and shall close the pane after the user confirms; hosts and viewers without this support shall close as before.

**REMOTE-24.26** When a viewer asks a headless host to close a pane only if it is idle, the host shall name the running process or agent and keep the pane, and shall close it when the viewer repeats the request without that condition.

**REMOTE-24.27** When the user splits a shell in a remote worktree's terminal drawer, the viewing Mac shall show the new shell beside it in the same tab, and shall add a tab for New Terminal.

**REMOTE-24.28** When the user invokes Close Pane on a remote tab, the Mac viewer shall ask the host to close the pane of a terminal or a live agent, including an agent that shows Chat, and shall remove an ended agent's tab from this Mac's layout.

### REMOTE-25.x — Dev Container environments

**REMOTE-25.1** When preparing a remote project environment, the application shall use its selected Dev Container configuration through the existing Dev Container CLI.

**REMOTE-25.2** When a project first receives a worktree on a host, the application shall transfer the required repository history and prepare its environment on demand while allowing other projects on the same host.

**REMOTE-25.3** When preparing worktrees with different environment definitions, the application shall preserve their selected revisions and prevent accidental sharing of mutable environment state.

**REMOTE-25.4** If container setup, required lifecycle commands, or agent readiness checks fail, then the application shall report the failed stage without claiming the agent is ready.

**REMOTE-25.5** When remote preparation state changes, the application shall expose consistent progress and failures to the CLI, Mac, and GrafttyMobile.

**REMOTE-25.6** When creating a worktree for the upstream Dev Container common-directory mount, the application shall request relative Git metadata without rewriting existing worktrees and shall report unsupported Git versions as a creation failure.

**REMOTE-25.7** When a parent requests Dev Container placement, the host shall prepare the selected configuration before pane startup, retain its container identity for later panes, stop and remove that container when deleting the worktree, and restore a previously running container if stopping or Git removal fails even when the caller cancels.

**REMOTE-25.8** When worktree deletion suspends for container cleanup, the host shall resolve the worktree by its current path before changing its state so concurrent deletion or reordering cannot affect another worktree.

### REMOTE-26.x — Git replication and authenticated parent publication

**REMOTE-26.1** While a delegated host is reachable, the initiating Mac shall regularly fetch its committed work independently of publication to origin or creation of a PR or MR.

**REMOTE-26.2** When an agent pushes work to its recorded parent, the application shall transfer ordinary Git objects and refs over the authenticated Graftty connection without replacing the parent's active checkout.

**REMOTE-26.3** When a remote host can authenticate to origin using independently configured credentials, the application shall permit direct publication without requiring the parent route.

**REMOTE-26.4** When a remote agent cannot authenticate or connect to origin, the remote-host workflow shall support pushing to the parent and requesting publication of an exact received commit.

**REMOTE-26.5** When the parent receives Git work, the application shall derive sender identity from the authenticated connection and match it to the active host and worktree delegation.

**REMOTE-26.6** If an incoming Git update targets a repository or ref outside its active delegation, then the parent shall reject the update before changing refs.

**REMOTE-26.7** When the parent publishes delegated work, the application shall verify the received commit's association with the authenticated delegation and resolve the authorized destination from parent-owned configuration.

**REMOTE-26.8** When a transfer or publication request is retried, the application shall bind its identity to the sender, delegation generation, destination, and commit, rejecting changed contents and reconciling unknown outcomes.

**REMOTE-26.9** When remote hosts are provisioned or work is transferred, the application shall retain private keys and authentication stores on their existing devices without automatically copying or forwarding credentials.

**REMOTE-26.10** When a parent records a Git delegation, the application shall persist its expected host identity, repository, worktree, exact allowed refs, generation, and expiry, and reject authentication or scope mismatches.

**REMOTE-26.11** When a Git delegation is reassigned or revoked, the application shall reject prior generations and changed retries, retain revocation across restart, and serialize updates from separate parent processes.

**REMOTE-26.12** When a delegated Git receive hook validates a push, the application shall recheck the authenticated assignment and every proposed ref before Git updates any ref, and reject deletions and non-commit targets.

**REMOTE-26.13** When preparing a delegated Git receiver, the parent shall authenticate its scope before creating storage, isolate each assignment generation in a bare repository, and require its own receive hook without inheriting caller Git configuration.

**REMOTE-26.14** When a peer opens the Git control subsystem, the host shall require replication permission, derive the device and key fingerprint from SSH authentication, and keep bidirectional requests on that authenticated connection.

**REMOTE-26.15** When a delegated host starts or loses its parent connection, the host shall initiate and retry an authenticated connection to each recorded parent without copying private keys or requiring a publicly reachable SSH port on the Mac.

**REMOTE-26.16** While a parent is unreachable, the host shall retain unacknowledged work locally while it survives, retry with bounded backoff, and report Git and session progress as saved only after their respective parent acknowledgements.

**REMOTE-26.17** When a parent prepares a Git transfer, the application shall issue a bounded, short-lived, single-use receive token, bind it to the authenticated host and current delegation, and recheck authority before releasing its receive command.

**REMOTE-26.18** When a host has only replication permission, the parent shall allow authenticated delegated Git requests without granting terminal, worktree-management, browser, or team access, and shall reject replication after its permission is revoked.

**REMOTE-26.19** When a delegated host cannot reach its parent and an authorized wake path is available, the host shall attempt Wake-on-LAN and retry authenticated connection within the remaining operation deadline, without treating a sent wake packet as a receipt or delaying transfers to other reachable parents.

**REMOTE-26.20** When enrolling an AWS host, the parent shall bind the host's locally generated public identity to the recorded account, region, instance, and pending launch operation through authenticated provider command results before accepting SSH-authenticated callbacks, and shall reject unsolicited or changed-key enrollment without copying private keys.

**REMOTE-26.21** When enrolling an existing AWS instance through the CLI, the application shall require an explicit account, instance, operation UUID, and development-user paths and use the running parent's public identity.

**REMOTE-26.22** When SSH uses a provider proxy's standard streams, the application shall retain host-key pinning, public-key client authentication, and bidirectional control without exposing a local TCP listener.

**REMOTE-26.23** When a provider proxy stops, fails, or loses its owner, the application shall serialize concurrent shutdown, close its streams, stop its process group and reap its child without callback deadlocks, and retain only bounded diagnostic output.

**REMOTE-26.24** When connecting through AWS Session Manager, the application shall use the completed enrollment's exact instance and SSH port, recheck its account and current parent and worker identities, and reject revoked or incomplete enrollment without restoring trust.

**REMOTE-26.25** When probing an AWS host through the CLI, the application shall require a saved enrollment operation and report its pinned identity and authenticated resource observation without accepting endpoint overrides.

**REMOTE-26.26** When a host resource probe receives its first authenticated sidebar snapshot, the application shall timestamp the observation locally, preserve unknown metrics, and fail on timeout or disconnect.

**REMOTE-26.27** When relaying replication bytes, the application shall drain writes before forwarding input EOF, preserve the reverse stream, and close both endpoints on cancellation, deadline, failed authorization, or oversized input.

**REMOTE-26.28** When a Dev Container command exits while a background descendant remains running, the application shall return the command's output and exit status without waiting for the descendant.

**REMOTE-26.29** When preparing or reopening a relative Git worktree in a Dev Container, the application shall enable both upstream Git-root and common-directory mounting so Git metadata remains reachable inside the container.

**REMOTE-26.30** When a Linux Dev Container command is canceled or times out, the application shall stop its isolated process group, including descendants that ignore graceful termination, before reporting cancellation or timeout.

**REMOTE-26.31** When a host without its own Git sign-in fetches or pushes a project launched from a Mac, the application shall carry the Git connection to that Mac, which shall reach the upstream repository with its own sign-in and report a push as successful only after the upstream repository accepts it.

**REMOTE-26.32** If a host pushes through a Mac to the default branch, to a branch the Mac did not launch there, or with a deletion or non-fast-forward update, then the Mac shall reject the whole push before contacting the upstream repository or shall leave its refs unchanged.

**REMOTE-26.33** If a host requests Git access for a project that the Mac did not launch there, or its access was revoked, then the Mac shall refuse the transfer and end any that is running, and shall never offer commits that exist only in the Mac's checkout.

**REMOTE-26.34** When a relayed Git request is repeated because its reply was lost, the application shall return or accept the same bytes once, and shall hold further input while its bounded queue is full.

**REMOTE-26.35** When a Mac offers Git access to a host, the host shall send only pushes through the Mac if it can read origin by itself, all origin traffic if it cannot, and nothing if a trial push shows that its own sign-in works, and shall leave the user's own push address in place.

**REMOTE-26.36** When an approved remote launch matches the caller's Git origin and the host creates the worktree, the Mac shall share Git access for that project and branch and offer it to the host, but shall share nothing for an explicit project or a failed creation, and hosts shall send Git requests only to a Mac that connected to them.

**REMOTE-26.37** If a launch that added Git access for a branch later fails on the host, then the Mac shall withdraw that branch's access without waiting for the caller to check the launch.

### REMOTE-27.x — Native session replication and restore

**REMOTE-27.1** While a delegated host is reachable, the application shall regularly copy worktree-associated native Claude and Codex session data to the recorded parent, excluding authentication files.

**REMOTE-27.2** When receiving native session data, the application shall validate a consistent transfer before replacing a previously usable copy and report session and Git replication progress separately.

**REMOTE-27.3** When restoring work on another host, the application shall prepare a compatible environment, restore the selected Git and native session data, and invoke the supported native resume mechanism.

**REMOTE-27.4** If native session data, paths, runtime versions, or destination authentication prevent resumption, then the application shall preserve the copied data and report the incompatibility without claiming successful resume.

**REMOTE-27.5** When a worktree moves, the application shall inventory each current and retained conversation independently, including unsupported providers.

**REMOTE-27.6** When a conversation backup or live migration requests an append-only suffix transfer with `fromOffset` and `prefixSHA256`, the host shall transfer only the trailing bytes after `fromOffset` whenever the prefix SHA-256 and `NativeConversationStore.suffix(after:in:)` match, and shall transparently fall back to a full offset-0 transfer for older peers or non-matching prefixes.

### REMOTE-28.x — Remote development skills

**REMOTE-28.1** When an agent uses the project-setup skill, the skill shall guide creation or repair of version-controlled Dev Container configuration, verification of project commands, and documentation of resource and authentication prerequisites without embedding credentials.

**REMOTE-28.2** When an agent uses the remote-host skill, the skill shall explain its recorded parent and direct or parent-mediated publication workflow without treating skill instructions as authentication or authorization enforcement.

**REMOTE-28.3** When preparing a managed remote agent environment, the application shall install the parent's compatible user-level skills and plugins for the selected agent runtime before launch, preserve each plugin's enabled or disabled state, and exclude keys and authentication stores.

**REMOTE-28.4** When preparing a project or worktree on a remote host, the application shall make its project-level and worktree-local skills available in the agent's execution environment while preserving runtime discovery precedence and isolation from other projects and parents.

**REMOTE-28.5** When launching or resuming a managed remote agent, the application shall reconcile its installed skill and plugin revision with the parent snapshot and report missing or incompatible dependencies without silently claiming configuration parity.

**REMOTE-28.6** When refreshing remote agent configuration, the application shall stage a complete revision before activating it for a new launch, preserve running agents' configuration, and remove obsolete Graftty-managed entries without deleting unrelated remote configuration.

**REMOTE-28.7** When capturing remote skills, the application shall retain user and project scope, supporting file bytes and executable flags in a deterministic runtime-specific snapshot without exporting the rest of the agent home.

**REMOTE-28.8** When capturing or decoding a remote skill snapshot, the application shall reject escaping links, special files, credential-file paths, duplicate or traversing destinations, and excessive content before installing any files.

**REMOTE-28.9** When staging a remote skill snapshot, the application shall validate all content before publishing a complete revision isolated by parent, project, and runtime, retaining earlier revisions for running agents.

**REMOTE-28.10** When exporting or staging remote skills through the CLI, the application shall require explicit source and destination selections, verify the requested revision before staging, and report staged paths without activating an agent or copying authentication stores.

**REMOTE-28.11** When receiving remote skills, the application shall bind bounded chunks and their retained acknowledgements to the authenticated parent identity and registered repository, reject conflicting retries, and publish only a complete snapshot matching the declared runtime and revision.

**REMOTE-28.12** While receiving remote skill snapshots, the application shall bound active transfers, reserved bytes, chunk size, and retention time, and release incomplete content on cancellation or expiry without activating it.

**REMOTE-28.13** When a peer transfers agent skills over SSH, the host shall derive its device and fingerprint from authentication and recheck current pairing and worktree-management permission before each request.

**REMOTE-28.14** When sending remote skills, the application shall pin the destination identity, resume the same snapshot and operation from a matching retained offset, bound each request, and accept completion only from a matching staged acknowledgement.

**REMOTE-28.15** When a placement selects staged skills, the application shall load and verify each exact revision from the authenticated parent's repository namespace before admitting work, including after a host restart.

**REMOTE-28.16** When a Dev Container placement selects verified skill revisions, the application shall install their user skills into an isolated writable agent home and project skills into the container worktree before opening its shell, rejecting conflicting project content without overwriting it.

**REMOTE-28.17** When a skill-bearing container placement selects an agent, the application shall require a matching runtime revision, check the agent executable in that container, and launch with the retained isolated skill home without claiming authentication readiness.

**REMOTE-28.18** When a managed placement installs agent skills, the application shall bind-mount a private placement directory at the same host and container path, verify its visibility and matching user identity before launch, and retain native profile files when the container is removed.

**REMOTE-28.19** When a runtime home mirrors the user's native skill directory inside their home, the application shall capture that directory through the alias while rejecting project-root escapes and aliases to unrelated directories.

**REMOTE-28.20** When publishing selected project skills, the application shall reject conflicting late-created or changed destinations, recheck path types and executable flags, and verify the final content before reporting a prepared profile.

**REMOTE-28.21** If safe project-directory publication is unavailable, then the application shall reject missing project skills with an actionable prerequisite while allowing user-only skills and identical existing project skills.

**REMOTE-28.22** When a no-clobber mover returns exit status one, the application shall accept a skipped publication only after verifying its preserved source and identical destination, and reject unsupported movers or incomplete moves.

**REMOTE-28.23** When a paired runner prepares Claude for a project, the application shall provide the source's portable Claude preferences, instructions, and user skills to new project panes while keeping authentication and native session storage on the runner.

**REMOTE-28.24** When a Claude user skill is a link into the user's shared ~/.agents/skills store inside the home, the application shall capture it under .claude/skills, while rejecting Claude skill links to any other directory and ignoring a store that is dangling or resolves outside the home.

**REMOTE-28.25** If a Claude user skill cannot be copied to a runner, then the application shall leave that whole skill out of the profile and list its name with a short reason that names no source path, while copying every other skill.

**REMOTE-28.26** When copying a Claude profile to a runner, the application shall return the source's list of skipped skills to the client and send the runner only the profile size and digest.

**REMOTE-28.27** When preparing a remote checkout from a source project, the application shall copy its configured Git author name and email into that checkout so linked worktrees inherit them.

**REMOTE-28.28** When a user selects a provider for remote plugin setup, the application shall install its user plugins with their source enabled or disabled state, preserve unrelated installations, and report plugins it cannot reproduce.

**REMOTE-28.29** When preparing a remote provider configuration, the application shall install the source's compatible user-level skills in the provider's native discovery locations before launch and report skills it cannot copy.

**REMOTE-28.30** When applying Git author configuration to a remote checkout, the application shall reject author names and email addresses that begin with a hyphen.

**REMOTE-28.31** When the user types or resizes an idle clone terminal, the application shall wake the next poll without overlapping terminal requests.

**REMOTE-28.32** When a local user skill changes on the source host, the application shall keep the destination skill and report a collision by default, and replace the destination skill with the new version (including removed files) when overwriting existing skills is enabled, while preserving unrelated destination skills.

**REMOTE-28.33** When copying Codex configuration between hosts, the application shall query installed plugins without fetching the full catalog and fall back to the CLI inventory if the installed-only API is unavailable.

### REMOTE-29.x — AWS Spot evacuation

**REMOTE-29.1** When configuring AWS compute, the application shall support Spot instances in the initial AWS provider implementation.

**REMOTE-29.2** While a managed Spot host runs, the host service shall monitor interruption notices independently of agent turns and initiate evacuation using the reported deadline.

**REMOTE-29.3** When a Spot interruption notice is detected, the host shall immediately stop accepting new placements and start one drain operation covering every managed worktree and its associated sessions.

**REMOTE-29.4** When draining a Spot host, the host service shall coordinate writers and attempt ordinary WIP commits and parent transfers for outstanding source changes without waiting for tests, PR creation, or an agent response.

**REMOTE-29.5** When draining a Spot host, the application shall transfer native session data to each worktree's recorded parent and track Git and session acknowledgements independently.

**REMOTE-29.6** If an evacuation operation fails or a parent is unreachable, then the host shall continue other worktree transfers within the deadline and report per-worktree partial or failed results without claiming unacknowledged work is saved.

**REMOTE-29.7** When repeated Spot warnings arrive, the host shall join the existing drain operation and bound retries and transfer concurrency by the remaining interruption deadline.

**REMOTE-29.8** When the AWS interruption adapter polls instance metadata, it shall use IMDSv2 without redirects or proxies, distinguish an absent notice from failed observation, and translate valid action deadlines into provider-independent interruption notices.

**REMOTE-29.9** When a host begins draining for a provider interruption, it shall durably retain one operation and its managed placements, reject new admission across restarts, preserve existing retries, and never extend the earliest observed deadline.

**REMOTE-29.10** When a host starts draining during environment preparation, the application shall retain the created worktree and refuse to start its new pane or agent after preparation finishes.

### REMOTE-30.x — MCP access through the parent

**REMOTE-30.1** When a managed Linux agent uses a granted parent MCP server, the application shall proxy standard MCP messages over the authenticated parent connection while retaining upstream authentication and refresh on the parent.

**REMOTE-30.2** When forwarding a worker MCP request, the parent shall require a current grant bound to the authenticated worker, repository, worktree, assignment generation, server ID, and expiry without accepting worker-supplied upstream commands, URLs, or credential configuration.

**REMOTE-30.3** When an MCP grant expires, is revoked, or is superseded by reassignment, the application shall reject new calls and close its sessions without transferring that authority through copied session data.

**REMOTE-30.4** While proxying MCP sessions, the application shall isolate messages and negotiated capabilities by delegation and enforce bounded messages, queues, concurrency, and deadlines.

**REMOTE-30.5** If the parent connection is lost during an MCP call, then the application shall report unavailable or unknown outcome without automatically replaying the call, copying credentials, or falling back to an unconfigured direct connection.

**REMOTE-30.6** If an existing MCP authentication source lacks a supported parent integration, then the application shall report authentication required or unsupported without scraping or exporting private authentication stores.

**REMOTE-30.7** When presenting MCP access in the CLI, Mac, or Mobile, the application shall identify the server, execution location, delegation, and readiness without exposing authentication material or recording tool payloads by default.

**REMOTE-30.8** When preparing or recovering a worktree, the application shall generate scoped MCP bridge configuration from current parent grants and check MCP readiness separately from container readiness and agent-runtime authentication.

**REMOTE-30.9** When configuring granted MCP servers for a remote agent, the application shall preserve their logical server names and upstream tool definitions through separate Graftty bridge entries without requiring an agent-facing forwarding tool.

**REMOTE-30.10** When an MCP bridge forwards protocol messages, the application shall preserve request IDs, notifications and callbacks within one authorized session without replaying a call after a transport failure.

**REMOTE-30.11** When a parent opens the MCP subsystem on a managed host, the application shall authenticate both peers and carry standard MCP tool calls back to the parent without granting the worker terminal access to the parent.

**REMOTE-30.12** While proxying MCP, the application shall bound outstanding requests in each direction and expire each unanswered call even if other messages continue arriving.

**REMOTE-30.13** While serving a managed profile MCP socket, the application shall reject general host commands, other parents, unselected grants and sessions opened through another profile, and close its sessions when the endpoint stops.

**REMOTE-30.14** When a managed container installs MCP configuration, the application shall generate native entries in its fresh private profile, preserve existing files, and mount only its dedicated socket directory and the bridge runtime read-only.

**REMOTE-30.15** When a managed MCP endpoint stops, the application shall remove its socket while retaining the mount directory, and shall recreate the endpoint only from host-supplied assignment configuration.

**REMOTE-30.16** When preparing MCP mounts through Dev Container CLI, the application shall preserve project configuration and relative path resolution, supply read-only mounts through a private configuration override, and remove that override after success or failure.

**REMOTE-30.17** When the parent owns an MCP connection, the application shall persist its provider binding and policy path, reuse an identical start, reconnect with fresh sessions after transport loss, and stop reconnecting after explicit removal or shutdown.

**REMOTE-30.18** If an app-owned MCP connection fails local enrollment, parent identity, or policy-file validation, then the application shall retain a sanitized blocked status without retrying, and shall reject conflicting configuration until the saved connection is removed.

**REMOTE-30.19** When the local CLI starts, stops, or lists parent MCP connections, the application shall exchange saved connection intent and sanitized lifecycle status over the control socket.

**REMOTE-30.20** When an app-owned parent MCP transport disconnects, the application shall authenticate a fresh connection, invalidate old worker sessions without replay, and stop reconnecting if provider authorization is revoked.

**REMOTE-30.21** When the parent app terminates, the application shall synchronously stop and reap its tracked MCP and provider proxy process groups and reject subprocess creation after shutdown.

**REMOTE-30.22** When launching MCP servers or provider proxies, the application shall pass only their standard streams and shall close unrelated inherited file descriptors so child processes cannot retain parent connections.

**REMOTE-30.23** While an authenticated interactive connection to the enrolled worker exists, the parent MCP service shall reuse that connection and shall leave its terminal and control channels open when MCP stops.

**REMOTE-30.24** When an upstream MCP transport ends after delivering complete messages, the application shall reject further sends, allow still-authorized receives to drain those messages once before reporting the terminal error, and discard them immediately on authority changes, teardown, or protocol-limit failures.

**REMOTE-30.25** When launching MCP servers or provider proxies from a thread with blocked signals, the application shall give the child an empty signal mask and default signal dispositions, preserve the launching thread's mask, and allow the child to receive SIGTERM and SIGCHLD.

**REMOTE-30.26** When the host loads an MCP proxy policy, it shall read a private, single-link regular file of at most 1 MiB from a user-owned directory that only the owner can write.

**REMOTE-30.27** When a grant specifies allowed tools, the broker shall expose only those tools on each list page and reject calls to all other names before forwarding.

**REMOTE-30.28** When launching a stdio MCP upstream, the parent shall exclude dynamic linker variables even when the policy requests them.

**REMOTE-30.29** When the worker receives an MCP bridge request on its shared control socket, it shall reject it and reserve MCP forwarding for profile sockets.

### REMOTE-31.x — Provider preferences and placement

**REMOTE-31.1** When a user configures the aws compute provider, the CLI shall persist the selected existing AWS profile and placement preferences without copying AWS credentials.

**REMOTE-31.2** When a user configures an instance pool or preferred instance type, the CLI shall persist, display, update, and clear those per-user settings without hard-coding a universal preferred instance type.

**REMOTE-31.3** When resolving placement preferences, the application shall report effective values and their sources without silently relaxing configured spending or host-count limits.

**REMOTE-31.4** When an agent lists remote hosts, the CLI shall report host identity, readiness, architecture, CPU capacity and utilization, available memory, free disk, pending placements, and observation timestamps.

**REMOTE-31.5** When placing a worktree, the application shall evaluate compatible existing hosts using current resource headroom and pending reservations before allocating another instance.

**REMOTE-31.6** When selecting new AWS Spot capacity, the application shall compare eligible instance-type and Availability Zone prices with timestamps, compatibility, configured preferences, and limits.

**REMOTE-31.7** If host telemetry or price observations are stale or absent, then the application shall expose the uncertainty rather than treating unknown capacity as idle or unknown prices as zero.

**REMOTE-31.8** When concurrent or retried placement requests are accepted, the application shall reserve capacity and reuse operation identities to avoid duplicate allocations.

**REMOTE-31.9** When an AWS instance starts, the application shall verify trusted Graftty connectivity and project readiness before reporting the requested worktree ready.

**REMOTE-31.10** When querying AWS Spot offers, the CLI shall compare the latest effective Linux prices for the configured pool by region and Availability Zone, filter architecture and resource requirements, use the preferred type only to break equal-price ties, and distinguish observed prices from verified capacity.

**REMOTE-31.11** When listing AWS provider instances, the CLI shall report account-scoped instance identity, lifecycle state, available hardware metadata, and observation time across configured regions, default to Graftty-tagged instances, and expose readiness and unmeasured load as unknown without treating tags as authenticated host ownership.

**REMOTE-31.12** When a host publishes resource observations on its authenticated panes-state channel, the protocol shall preserve optional CPU, memory, disk, and workload measurements with a sample timestamp while accepting legacy snapshots without telemetry.

**REMOTE-31.13** While a Linux host runs, the host shall periodically measure CPU utilization from successive kernel counters, available memory from MemAvailable, and unprivileged filesystem headroom, reporting unreadable or invalid measurements as unknown rather than zero.

**REMOTE-31.14** When an authenticated host sample is received, the client shall assign its own receipt time, avoid refreshing replayed samples, and invalidate telemetry on disconnect so stale or absent measurements cannot imply idle capacity.

**REMOTE-31.15** When an agent requests a read-only placement plan, the CLI shall rank connected compatible hosts using fresh measured CPU, memory, and disk headroom, explain rejections and unknown reservation state, and require admission before starting work.

**REMOTE-31.16** When a peer submits a placement request, the host shall bind the request to the SSH-authenticated device and key fingerprint and recheck current pairing and worktree-management permission before each request.

**REMOTE-31.17** When a host admits a placement, the application shall persist the parent-bound operation before creating its worktree, return the retained result on retries, and expose uncertain creation without starting it again.

**REMOTE-31.18** When an agent creates or queries a remote placement, the CLI shall require a stable operation UUID and an unambiguous connected paired host and send its pinned identity with the request.

**REMOTE-31.19** When a placement is admitted, the host shall return its preparing status without waiting for setup, continue independently of the request lifetime, and finish canceling owned jobs before shutdown returns.

**REMOTE-31.20** When connecting through a registered compute provider, the application shall select the adapter by provider identifier, preserve the enrollment operation and pinned host identity, and recheck adapter authorization without requiring AWS-specific identifiers in shared connection code.

### REMOTE-32.x — Windows WSLC runner updates

**REMOTE-32.19** When automatic WSLC updates are enabled, the updater shall replace an idle standard runner only on a changed stable image, reuse its home volume and attempt rollback if the replacement fails to restore the repository count or a previously available Tailcat listener.

### REMOTE-33.x

**REMOTE-33.1** When the runner is built for Linux, the application shall carry a Tailcat byte stream between a server and a client peer in the runner process.

**REMOTE-33.2** When the runner saves its Tailcat listener state, the application shall write it to a file readable only by its owner.

**REMOTE-33.3** When the Tailcat listener restarts with saved state, the application shall keep the same Tailcat address.

**REMOTE-33.4** While the runner is serving, the application shall accept paired SSH sessions over Tailcat.

**REMOTE-33.5** When a worktree-management client asks a runner for its Tailcat endpoint, the application shall return the endpoint it is listening on.

**REMOTE-33.6** The runner status output shall report whether Tailcat is listening without including its address.

**REMOTE-33.7** When a runner invite is encoded and parsed, the application shall recover the runner identity, Tailcat endpoint, secret, and expiry.

**REMOTE-33.8** When a Mac presents an unexpired invite secret while signing with its key, the runner shall trust that key and accept the session.

**REMOTE-33.9** If an invite secret was already redeemed or has expired, then the runner shall refuse enrollment and leave its trusted peers unchanged.

**REMOTE-33.10** If an enrollment request is not a signed public-key request, then the runner shall not enroll its key.

**REMOTE-33.11** When asked for an invite, the runner shall print one invite line and nothing else.

**REMOTE-33.12** When GRAFTTY_PRINT_INVITE is 1 and no peer is trusted, the runner shall print one invite at start.

**REMOTE-33.13** When a saved runner uses Tailcat, the application shall dial its saved Tailcat endpoint and pin the runner key over that stream.

**REMOTE-33.14** If a Tailcat runner cannot be dialed, then the application shall report it unreachable without trying another transport.

**REMOTE-33.15** When a direct-SSH runner reports a Tailcat endpoint, the application shall save it asynchronously after registering the connection and use Tailcat for later connections.

**REMOTE-33.16** When SSH setup finishes on a runner that reports a Tailcat endpoint, the application shall save the runner with the Tailcat transport and keep its OpenSSH destination for updates.

**REMOTE-33.17** When SSH setup finishes on a runner that reports no Tailcat endpoint, the application shall save it with direct SSH.

**REMOTE-33.18** When the user adds a runner with an invite, the application shall pin the invite key and save the runner with the Tailcat transport and no OpenSSH destination.

**REMOTE-33.19** When an invite names a runner already saved with the same key, the application shall replace the saved entry; if the key differs, then the application shall refuse it.

**REMOTE-33.20** If the runner presents a key other than the invite key, then the application shall abort enrollment without trusting anything.

**REMOTE-33.21** If an invite redeemer names a device already trusted with a different key, then the runner shall refuse enrollment and leave that peer unchanged.

**REMOTE-33.22** If a Tailcat runner presents a key other than its pinned key, then the application shall report the key mismatch rather than an unreachable runner.

**REMOTE-33.23** If the application cannot save the Tailcat endpoint a direct-SSH runner reports, then it shall keep using direct SSH for that runner.

**REMOTE-33.24** If a runner that supports Tailcat reports no Tailcat endpoint at setup, then the application shall fail setup without saving the runner.

**REMOTE-33.25** When a paired client opens the agent-chat SSH subsystem on DirectSSHHostServer, including after team messaging is configured, the server shall forward the channel to agentChatOpener.

**REMOTE-33.26** When the Mac Tailcat listener fails or the Mac wakes from sleep or regains network connectivity, TailcatMacHost shall retry with exponential backoff (resetting delay after coming up) and restart immediately on wake or network recovery.

**REMOTE-33.27** When a Mac host issues a one-time Tailcat invite and a peer redeems it, the Mac shall trust the peer with its declared device kind and refuse secret reuse or conflicting key takeover for an existing device ID.

**REMOTE-33.28** When a client redeems a HostInvite from either a Mac or Linux host, TailcatInviteClient shall enroll with the client's device kind, pin the host with effectiveHostKind and tailcat: pairing URL, save the Tailcat endpoint, and refuse conflicting saved identities before dialing.

**REMOTE-33.30** When a mobile client forgets a paired host, RemoteConnectionCoordinator.forget shall clear that host's cached Tailcat endpoint alongside its trust pin.

**REMOTE-33.31** When the user adds a Mac with an invite, the application shall pin and save it as a Mac rather than as a Linux runner.

**REMOTE-33.34** If an invite names an iPhone or iPad as its host, then the application shall reject the invite as malformed.

**REMOTE-33.35** When an invite names a Mac or Linux host, the application shall accept it and keep that host kind.

**REMOTE-33.36** When a client redeems an invite for a host it already paired, the application shall keep the saved routes and wake-on-LAN details.

**REMOTE-33.37** If a client redeems an invite that a person entered and that has expired, then the application shall report that the invite expired without dialing the host.

**REMOTE-33.38** If a host refuses an invite, then the application shall report a readable error and pin nothing.

**REMOTE-33.39** When graftty remote add-runner fails to redeem an invite, the application shall name the host as a Mac or a runner according to the invite.

**REMOTE-33.40** When the Mac's network is already available as its Tailcat listener starts, the application shall not restart that listener.

**REMOTE-33.41** When the user pastes a Mac's invite into Add Remote Host, the application shall enroll this Mac with the host over Tailcat, then save the host as a Mac reached over Tailcat.

**REMOTE-33.42** If reading a host's saved Tailcat endpoint from Keychain fails, then TailcatHostDialer.dial shall treat it as missing and fail with missingEndpoint.

**REMOTE-33.43** If a paired host has no saved Tailcat endpoint, then the dial error shown to the user shall tell them to pair again with a new invite from that host.

**REMOTE-33.44** When a client displays a paired host, the application shall identify Linux runners and Macs by their paired device kind, including after reload and through a relay, and use a generic host icon when the kind is unknown.

**REMOTE-33.45** If deleting a saved host's trust pin or saved record fails, then the application shall keep the host saved and report the error.

**REMOTE-33.46** While another saved host record has the same device ID, removing one record shall keep the shared trust pin.

**REMOTE-33.47** When the saved host a window is showing is removed, the application shall clear that window's remote selection and return it to local content.

**REMOTE-33.48** The Mac Settings window shall present the tabs General, Devices, Agents and Advanced, in that order.

**REMOTE-33.49** When the user asks for an invite before the Tailcat host is listening or after it failed to start, the application shall copy nothing and show the reason.

**REMOTE-33.50** When the user removes a saved Mac, the confirmation shall say its terminals close here and that the other Mac still trusts this Mac until removed there.

**REMOTE-33.51** When the user removes a saved Linux runner, the confirmation shall say the runner keeps this Mac's key and that Update Runner is lost even if the runner is added again.

**REMOTE-33.52** While an invite was just copied, the Devices pane shall show Copied on the Copy Invite button for 3 seconds.

**REMOTE-33.53** When the Settings window becomes key, the application shall reload the list of devices that can connect to this Mac.

**REMOTE-33.54** When Settings is opened with no main window, the application shall load saved hosts so the Devices pane lists them.

**REMOTE-33.55** The Devices pane shall show each saved host's connection status without a Connect or Retry control, and shall offer Update Runner only while that runner can be maintained.

**REMOTE-33.56** If removing a saved host fails, then the Devices pane shall keep that host's row and show the error for that host until its removal is retried or succeeds.

**REMOTE-33.57** When the user removes a saved host, the application shall disconnect it and delete its saved record, trust pin, saved Tailcat endpoint and cached snapshot.

**REMOTE-33.58** When the Mac Devices pane lists a paired device, the application shall show the first eight fingerprint characters in its row and the full fingerprint in its details.

**REMOTE-33.59** When a paired Mac sets automatic updates on a supported container runner, the runner shall persist the opt-in independently of manual update requests and report its current setting and version.

**REMOTE-33.60** When the Mac receives a runner update capability, the Devices pane shall offer automatic updates and an immediate update check for that runner only.

**REMOTE-33.61** Before the host sends a chat reply or update to a device, the application shall check again that the device is paired, and otherwise send nothing from the conversation.

### REMOTE-34.x

**REMOTE-34.1** The pairing verification code shall be six digits derived from the host key, the device key, the invite secret and the device nonce.

**REMOTE-34.2** While an invite sign-in waits for approval, the host shall keep that connection open for the approval window and shall keep the ordinary sign-in deadline for every other connection.

**REMOTE-34.3** When a device the Mac does not trust redeems an invite, the application shall enroll it only after a person accepts the request on the Devices pane.

**REMOTE-34.4** If a pairing request is declined, then the application shall spend its invite, and if it times out or the Devices pane stops accepting requests, then the application shall leave the invite usable.

**REMOTE-34.5** While a request for an invite is waiting, the application shall refuse another sign-in presenting the same invite without spending it.

**REMOTE-34.6** While a pairing request is shown, the application shall hold at most four more waiting requests and shall refuse any beyond that.

**REMOTE-34.7** While the Settings window is on screen with the Devices pane selected, the screen is unlocked and the pane was used within the idle limit, the application shall accept pairing requests, and shall refuse them at every other time.

**REMOTE-34.8** If an invite is presented by a device ID already trusted with another key, by a token without a nonce, or after the invite was spent or expired, then the application shall refuse it without asking anyone and without spending an invite.

**REMOTE-34.9** While a pairing request is waiting, the Devices pane shall show the requesting device's name and its verification code with Accept and Decline.

**REMOTE-34.10** When redeeming a Mac host's invite, the application shall show the verification code and wait for the host to accept, and when redeeming a runner's invite it shall do neither.

**REMOTE-34.11** If a Mac host does not accept an invite, then the application shall say the host did not accept and how to retry.

**REMOTE-34.12** If the requesting connection ends before a person answers, then the application shall enroll nobody and leave the invite usable, even if Accept is clicked afterwards.

**REMOTE-34.13** While the Devices pane is not accepting requests, the application shall refuse an invite sign-in at once, without asking anyone, without spending the invite and without giving the connection longer to wait.

**REMOTE-34.14** When a pairing request appears, the application shall ignore Accept for a moment, and shall accept only the request that is shown.

**REMOTE-34.15** When a pairing request carries a long, multi-line or blank device name, the Devices pane shall show the name as one short line, or as an unnamed device.

**REMOTE-34.16** When the shown pairing request ends without an answer from a person after the idle limit has passed, the application shall refuse the requests still waiting instead of showing the next one.

**REMOTE-34.17** While a sign-in on a connection waits for approval, the host shall refuse every other sign-in on that connection without asking anyone.

**REMOTE-34.18** When the person cancels on the device while it waits for the host to accept, the application shall end the attempt at once and the host shall withdraw its request.

**REMOTE-34.19** When the Devices tab is selected in a window on screen, the application shall report the pane as accepting requests, and when another tab is selected or the window closes it shall report it as not accepting.

### REMOTE-35.x

**REMOTE-35.1** When a device and a host complete the nearby exchange, the application shall show both the same six-digit code derived from every field of the four messages.

**REMOTE-35.2** If a revealed nonce does not match the commitment sent before it, then the application shall end the nearby exchange without raising a request.

**REMOTE-35.3** If a nearby pairing message is oversized, malformed, out of order or repeated, then the application shall reject it.

**REMOTE-35.4** When a host accepts a nearby request, the application shall seal the invite so that only the device whose key agreement key and exchange produced the accepted code can open it.

**REMOTE-35.5** When the device a nearby request was accepted for presents its approved invite, the application shall enroll it once without asking again, whether or not the Devices pane is still accepting requests.

**REMOTE-35.6** If an approved invite is presented by another key or another device ID, or more than 120 seconds after it was issued, then the application shall refuse it without enrolling or asking anyone.

**REMOTE-35.7** When three nearby requests have reached the code and not ended in Accept, the application shall turn nearby pairing off until a person clicks Make Visible.

**REMOTE-35.8** While the Devices pane is shown, the application shall hold at most eight nearby pairing connections, and shall ignore a declined device key and its address until the pane is next shown.

**REMOTE-35.9** While this Mac cannot yet issue an invite, the application shall not offer nearby pairing and shall report that it is starting, and while the Devices pane is not accepting requests it shall report nearby pairing as off.

**REMOTE-35.10** When a device completes the nearby exchange while the Devices pane is accepting requests, the application shall show its request with the code that device derived, and on Accept shall send it an invite only that device can open and redeem.

**REMOTE-35.11** When the Devices pane stops accepting requests, the application shall stop advertising, close its nearby pairing listener and every open connection, and end the nearby request it was showing.

**REMOTE-35.12** If a nearby connection has not completed the exchange within the message deadline, or sends malformed or oversized input, then the application shall close it without showing a request.

**REMOTE-35.13** The nearby pairing advertisement shall carry the protocol version, device ID, display name, device kind and identity key fingerprint of the host, and nothing else.

**REMOTE-35.14** When a nearby host accepts this device, the application shall show the code that host derived and receive an invite for the host that answered.

**REMOTE-35.15** If a nearby host declines, answers with a key other than the one it advertised, or sends an invite for another host, then the application shall save nothing and report why.

**REMOTE-35.16** The Devices pane shall say whether this Mac is visible to nearby devices, and when it is not it shall say why and offer the action that restores it.

**REMOTE-35.17** The Nearby list shall offer Connect for each host found, shall mark a host that is already saved as already added with no button, and shall leave out the device it is shown on.

**REMOTE-35.18** When a nearby host accepts this device, the application shall redeem the invite it sent and save that host, showing no code other than the one already compared.

**REMOTE-35.19** When a nearby pairing message arrives in any encoding of the same fields, the application shall derive the same code, so that no one can steer a code by re-encoding a message.

**REMOTE-35.20** If one device ID is advertised nearby with more than one identity key fingerprint, then the application shall list none of them.

**REMOTE-35.21** If the invite a nearby host has just sent reads as expired by this device's clock, then the application shall redeem it all the same and leave its lifetime to the host.

**REMOTE-35.22** When this Mac leaves the Devices pane or closes the Settings window while it is asking a nearby host to pair, the application shall stop asking.

**REMOTE-35.23** If the search for nearby hosts fails, then the application shall report the failure and search again shortly afterwards, until it is told to stop.

**REMOTE-35.24** When a nearby host accepts this device, the application shall redeem its invite and save that host only after a person confirms on this device that the host shows the same code.

### REMOTE-36.x

**REMOTE-36.1** When wire compression encodes JSON, terminal, or snapshot payloads, it shall round-trip losslessly, avoid expanding incompressible payloads, and reject decompressed outputs exceeding the caller's maximum byte limit.

**REMOTE-36.2** When streaming terminal output uses persistent deflate compression, each flushed chunk shall decompress immediately in order while retaining the sliding dictionary across chunks.

**REMOTE-36.3** When TeamRPCEnvelope encodes in binary mode, the wire frame shall avoid base64 JSON expansion while decodeAuto accepts both binary and legacy JSON envelopes, and shared JSON encoding shall omit slash escaping.

**REMOTE-36.4** When panes-state carries lightweight host resource telemetry or keepalive probes on v2z channels, PanesStateMessage shall round-trip resources, ping, and pong frames independently of full snapshots.

**REMOTE-36.5** While a headless runner samples hostResources periodically without worktree changes, HeadlessPanesStateFeed shall emit compact resource frames to v2z viewers and throttle full snapshots to legacy viewers rather than rebroadcasting the entire worktree list every tick.

**REMOTE-36.6** When a remote skill snapshot revision is already staged for the authenticated owner and repository, RemoteSkillTransferReceiver shall immediately acknowledge it as staged on begin so the sender skips chunk uploads.

**REMOTE-36.7** When updated peers connect over SSH, they shall negotiate compressed panes-state-v2z with ping/pong keepalives and lightweight resource updates, multiplex concurrent worktree-management-v2 RPCs over one persistent compressed channel, and exchange compressed binary frames on chrome-tabs-v2, agent-chat-v2, and team-v2.

**REMOTE-36.8** When peers negotiate terminal-paged-v2, live terminal output shall stream through persistent deflate compression and checkpoints and pages shall transfer in binary-v2 compressed form.

**REMOTE-36.9** When a client reconnects to a host over Tailcat within the warm peer grace window, the application shall reuse the shared persistent TailcatPeer without cold-booting a new peer, close only individual TCP streams on disconnect, self-heal on stale dial failure, and evict peers on explicit invalidation or idle expiry.

**REMOTE-36.10** When opening a paged terminal session against a Phase 4 host, the client shall negotiate `terminal-paged-v3@graftty.dev` with a single-RTT `TerminalAttachRequest` carrying session, viewport, credit window, paging encoding, visibility, optional resume cursor, and bundled ownership `.hello`, while falling back transparently to `terminal-paged-v2` / `v1` on older hosts.

**REMOTE-36.11** When a client sends `pause` and later sends `resume(incarnation, mutationEpoch, lastSeq)` either on the same channel or across a brief reconnect via `TerminalAttachRequest`, the host shall replay only the missed PTY bytes when `(incarnation, mutationEpoch)` matches within the delta buffer without re-sending a full checkpoint.

**REMOTE-36.12** Before feeding `WireDeflateStream`, the terminal host shall flush leading-edge and recent-input PTY output immediately, coalesce rapid follow-up writes over a 12–16 ms window (and use a zero coalesce window on relayed streams), and flush immediately upon synchronized-output ESU (`\x1b[?2026l`), reaching 32 KiB, or hitting an ordering barrier, reducing packet count by at least 5x during high-frequency spinner bursts.

**REMOTE-36.13** When a Mac relay forwards compressed `PagedTerminalBinary` checkpoints and pages between peers sharing the same binary paging version, `RelayedPagedTerminalStream` and `TerminalSessionHandler` shall forward the opaque compressed wire bytes without inflating or re-encoding the payload.

**REMOTE-36.14** When `TerminalSessionClient.closeAfterPause(flushTimeout:)` runs immediately before the parent SSH connection closes, the client shall flush `.pause` ahead of channel close within the bounded timeout so the host parks the warm stream in `TerminalWarmSessionStore` and replays only missed delta bytes on reconnect.

**REMOTE-36.15** When a Mac viewer opens a remote terminal with a bundled hello, RemoteTerminalSurfaceBackend shall skip redundant sendHello, recognize ownership for the bundled client ID, track streamSync and resumeAck stream cursors, and call closeAfterPause when suspending for fast-resume.

**REMOTE-36.16** When a Mac selects a remote worktree, the viewer shall attach SSH terminal sessions lazily for visible panes rather than unmounted gallery tabs or closed-drawer shells, and shall thread initial bundled hello, which declares that this Mac opens links, and visibility into each remote terminal open.

**REMOTE-36.17** While switching between remote worktrees or to local worktrees on Mac, the viewer shall retain a bounded LRU of recent remote worktree surfaces transitioned to hidden visibility instead of destroying them immediately, and on eviction or sleep shall call closeAfterPause and retain each pane's resume cursor for fast reattachment.

**REMOTE-36.18** When a Mac connects to a remote host, RemoteMacPaneEnvironment.build shall open PanesStateSubscription and PaneControlClient concurrently and clean up any opened channel if its sibling fails.

**REMOTE-36.19** While the main thread is busy, RemoteTerminalSurfaceBackend shall keep delivering remote paged binary output off the main actor straight to the surface without waiting for a main-actor turn, and RelayedPagedEventBuffer shall enqueue and dequeue relay items in O(1) time via a circular buffer.

**REMOTE-36.20** When TailcatPipe creates its internal AF_UNIX socketpair, the application shall configure SO_SNDBUF and SO_RCVBUF to 262,144 bytes on both ends and use at least a 64 KiB SocketBridge staging buffer.

**REMOTE-36.21** When a cached warm Tailcat peer stalls on dial, the pool shall time out within the short warm-peer timeout and replace it with a fresh peer; concurrent cold dials for the same address shall deduplicate makePeer; and network path transitions or system wake shall evict cached warm peers without evicting on the initial path snapshot.

**REMOTE-36.22** When TailcatHostDialer sends Wake-on-LAN packets before dialing, it shall bypass cached warm peers and apply progressive per-attempt dial timeouts across Wake-on-LAN retries.

**REMOTE-36.23** When CompressedFrameCodec encodes and decodes frames on a channel, it shall reuse per-channel deflate and inflate z_stream instances across frames, operate directly on ByteBuffers, and fast-bypass deflate for payloads starting with pre-compressed binary magic headers.

**REMOTE-36.24** When opening chat v2, the viewer shall send its read-only open request with subsystem selection and retain the first live update even if the snapshot arrives immediately.

**REMOTE-36.25** When copying between paired file endpoints, the CLI shall overlap one next read with the pending append and commit only after the last acknowledgement.

**REMOTE-36.26** When the headless runtime changes pane state, the feed shall coalesce a burst into one refresh for legacy and v3 viewers without waiting for a polling tick.

**REMOTE-36.27** When adaptive terminal pacing is enabled, the viewer shall allow for the measured SSH round trip and credit batching without exceeding the negotiated window.

**REMOTE-36.28** While copying project history between paired hosts, the application shall read ahead one chunk while awaiting the previous append and report progress only for acknowledged bytes.

**REMOTE-36.29** While receiving chat replies, the viewer shall queue a bounded number of bytes and frames for ordered decoding off the SSH event loop and drain accepted frames before a peer close.

**REMOTE-36.30** When pane state changes during the first v3 subscription, the headless runner shall publish the change after the initial snapshot without waiting for a polling tick.

**REMOTE-36.31** If a destination rejects an append, then the transfer shall drain the outstanding read without cancelling the shared source channel.

**REMOTE-36.32** If an SSH subsystem accepts selection but its pipelined initial frame stalls, then the client shall enforce a write deadline and close the child channel.

**REMOTE-36.33** When a host revokes a peer, it shall evict warm streams registered while closing that peer's transport.

**REMOTE-36.34** When a peer resumes a parked terminal, the host shall require the pane or outward relay alias to remain registered.

**REMOTE-36.35** When a peer sends an in-channel resume cursor behind the host's last sent sequence on an open terminal channel, the host shall clamp replay to the last sent sequence so in-flight bytes are not duplicated, and if the cursor exceeds the last sent sequence, the host shall request a fresh checkpoint or close a non-paged channel.

**REMOTE-36.36** When an upstream host sends streamSync after advancing its mutation epoch ahead of a Mac relay, the relay shall adopt the upstream stream cursor and propagate streamSync downstream so subsequent fast-resumes remain aligned.

**REMOTE-36.37** When RemoteTerminalSurfaceBackend closes for fast-resume while a terminal output write is executing on the surface, it shall wait for the in-flight write and include those committed bytes in the returned resume cursor so fast-resume does not replay them.

**REMOTE-36.38** When a Mac viewer opens a direct paged remote terminal session over SSH, the client shall enable RTT-aware adaptive output pacing so control frames do not stall behind a full fixed output window, while relayed pass-through streams retain fixed credit.

**REMOTE-36.39** When GrafttyMobile receives terminal output over SSH, the client shall enable RTT-aware adaptive output pacing with completion-driven credit, acknowledging each output chunk only after Ghostty finishes parsing it (or immediately without distorting parse timing when no surface is attached or a checkpoint supersedes queued output), while keeping control and history-page frames decoupled from parser backpressure.

### REMOTE-37.x

**REMOTE-37.1** When panes-state-v3 projects a worktree for the wire, it shall omit cold detail fields and strip host-internal historyReceipts, consumedLaunchInputIDs, and launchExpectations from both hot frames and on-demand WorktreeDetail payloads, while applying the fetched detail shall restore full context and timeline state.

**REMOTE-37.2** When panes-state-v3 diffs and applies snapshots, single-worktree updates, additions, removals, reorders, and unchanged resumes shall converge identically while mismatched base revisions are rejected and v3 wire envelopes round-trip cleanly.

**REMOTE-37.3** When a panes-state-v3 client advertises directly-connected directDeviceIDs, RemoteRelayExclusion shall omit relayed worktrees and projects owned by those devices while preserving local relayDepth-zero rows and non-direct relayed origins.

**REMOTE-37.4** When a worktree detail or context view displays a hot panes-state-v3 row, WorktreeDetailCache shall fetch cold detail on demand by detailRevision, skip redundant RPCs when the revision is already cached, retain prior detail while a newer revision loads, and hydrate the row without regressions.

**REMOTE-37.5** While a headless runner serves panes-state-v3 viewers, HeadlessPanesStateFeed shall emit hot-projected snapshots, single-worktree delta frames on localized changes, 0-worktree deltas on matching revision resume, and resyncRequired followed by a full snapshot on unknown revisions.

**REMOTE-37.6** When updated peers connect over SSH, panes-state-v3 shall negotiate with automatic fallback to panes-state-v2z, stream single-worktree deltas, resume unchanged reconnects from HostSnapshotCache with zero worktree bytes, resync on unknown revisions, serve on-demand WorktreeDetail RPCs, and exclude directly-connected peer origins from relayed feeds.

**REMOTE-37.7** When RemoteWorktreeRelayRouter promotes snapshots with excludingDeviceIDs and updateRoutes disabled, it shall omit excluded remote Macs without clobbering existing alias routes, and MultiHostFeedState shall report live directly-connected device IDs.

**REMOTE-37.8** When `PanesStateChannelClient.open()` opens a `panes-state-v3` channel, the client shall pipeline `.hello` on the same event-loop turn as `SubsystemRequest` while still surfacing `subsystemRejected` on older hosts, and `DirectSSHHostConnection` shall cache negotiated capability tiers for `panesState`, `agentChatV2`, and `chromeTabs` so subsequent opens skip rejected subsystems.

**REMOTE-37.9** When a viewer advertises peer IDs absent from host relay data, the broker shall omit them from shared snapshot fetch exclusions.

## CHROME — Dedicated Chrome tabs

### CHROME-1.x — Host profiles and ownership

**CHROME-1.1** If a Chrome request lacks live pane ownership or browser tunnel permission for its authenticated peer, then the application shall reject it before accessing a dedicated profile.

**CHROME-1.2** When an authorized viewer reconnects to a running Chrome profile, the application shall list its existing host tabs without relaunching Chrome.

**CHROME-1.3** If a viewer sends an unsupported launch URL or oversized input, then the application shall reject it before calling Chrome.

**CHROME-1.4** While an authorized phone controls a dedicated Chrome tab, the application shall stream bounded selected-tab screencast frames, dispatch tap, scroll, text and keyboard input on the host, and retain tab state across viewer reconnects.

**CHROME-1.5** When a viewer loses pane ownership, the application shall stop its screencast and release its Chrome viewer lease before another owner attaches.

**CHROME-1.6** If an OAuth offer launch reply is lost, then the application shall bind its identity to the original URL and host tab, return that tab on retry, and refuse an ambiguous launch replay.

**CHROME-1.7** When a host Chrome OAuth launch succeeds but its viewer reply is lost, the application shall preserve the original state and callback URL and select the same host tab if the viewer reconnects to the running profile.

**CHROME-1.8** If pane ownership changes while an OAuth dispatch receipt is persisted, then the application shall recheck ownership before Chrome navigation and release the unsent receipt for a later authorized retry.

**CHROME-1.9** While host Chrome retains OAuth launch receipts, the application shall persist and restore the maximum bounded history and reject new offers or unreadable history without evicting dispatched identities.

**CHROME-1.10** When an authorized viewer requests back, forward, or reload for its selected host tab, the application shall navigate that tab's existing history or reload its document and report available history without creating another tab.

**CHROME-1.11** If a navigation command names a nonselected host tab or pane ownership changes before dispatch, then the application shall reject back, forward, and reload before changing the selected tab's document or history.

**CHROME-1.12** When an authorized viewer resizes its selected host tab, the application shall restart capture with bounded CSS dimensions and a new viewport identity, retain those dimensions on each JPEG, and dispatch normalized input in the new viewport.

**CHROME-1.13** If pane ownership changes during a resize or a viewport frame's capture session, CSS dimensions, or JPEG dimensions differ from the selected viewport, then the application shall discard stale frames and reject input until that viewport has a fresh authorized frame.

**CHROME-1.14** If navigation availability fails because the CDP transport disconnects, times out, or reports an error other than a document-swap attachment gap on the same live session, then the application shall return the failure instead of stale navigation success.

**CHROME-1.15** When a selected host tab exposes a navigable URL of at most 8192 UTF8 bytes, the application shall preserve that exact URL in tab metadata and flag longer URLs as truncated without exceeding the Chrome response limit.

**CHROME-1.16** While a selected host tab exposes an exact navigable URL, the application shall bound other tab URLs to 2048 UTF8 bytes and flag shortened metadata so that JSON escaping and a maximum-size JPEG fit within the Chrome response limit.

**CHROME-1.17** When a high-entropy page produces an oversized JPEG at an allowed host viewport, the application shall provide a frame within 512 KiB without changing its CSS dimensions and allow input after that fresh frame.

**CHROME-1.18** When a dedicated Chrome process is still starting, the application shall allow up to fifteen seconds for the DevTools pipe to respond while honoring cancellation and detecting process exit.

**CHROME-1.19** When a dedicated Chrome profile has no viewer for its idle interval or its worktree is deleted, the application shall shut down and release the backend.

**CHROME-1.20** When dedicated Chrome follows an HTTP redirect, the application shall enforce the same destination policy used for its initial connection.

**CHROME-1.21** If the dedicated Chrome child does not exit after the debugging pipe closes, then the application shall terminate and reap that child.

### CHROME-2.x — Phone controls

**CHROME-2.1** When a phone taps a fitted Chrome frame, the application shall map only image pixels to normalized browser coordinates and reject letterbox taps.

**CHROME-2.2** When a phone tap and text arrive during a frame request, the application shall queue bounded input and dispatch the tap before text on the same tab.

**CHROME-2.3** When a Chrome viewer closes, the application shall cancel queued input before it can reach a replacement connection.

**CHROME-2.4** When an OAuth offer awaits ownership, connection or presentation, the application shall retain its exact original URL and identity until it appears on the device, host Chrome opens it, or the user dismisses it.

**CHROME-2.5** When a Chrome sign-in viewer reconnects after launch acknowledgment, the application shall select its retained host tab without navigating the OAuth URL again.

**CHROME-2.6** If an initial OAuth launch has an ambiguous result, then the application shall preserve working host tab selection and an explicit launch error without navigating again.

**CHROME-2.7** While a Chrome sign-in sheet is closing, the application shall retain its presentation identity, defer automatic offers across scene interruptions, and complete only the dismissed offer before accepting another.

**CHROME-2.8** When a sign-in viewer resumes after scene suspension, the application shall reconnect its retained presentation and select the acknowledged host tab without sending another launch URL.

**CHROME-2.9** While the remote browser page is displayed, the application shall use compact browser controls and keep address and keyboard text fields hidden until the user explicitly opens them.

**CHROME-2.10** When the user explicitly chooses the device in host Chrome, the application shall request the selected page on the device once without choosing the device automatically when host Chrome appears.

**CHROME-2.11** When browser geometry changes, the application shall block image input immediately and accept only a fresh frame matching the acknowledged viewport and selected tab.

**CHROME-2.12** While a viewport resize is in flight, the application shall retain only the latest requested geometry without canceling the connection, and shall discard pending resize work when the viewer closes.

**CHROME-2.13** When the user requests the browser keyboard, the application shall expose keyboard input through observable presentation state and hide it when the viewer closes.

**CHROME-2.14** While a host Chrome tab selection or navigation awaits acknowledgment, the application shall prevent choosing the device and use the acknowledged selected tab's URL when the device is chosen afterward.

**CHROME-2.15** When a terminal link is activated, the application shall retain its exact URL and user-request identity, open on the device, or on the host when the user chose it, only from its active originating owned pane, and reject stale host, worktree, session or owner scope.

**CHROME-2.16** When a mobile user selects an identified browser offer, the application shall reject another pane or paired device's offer instead of launching it in the currently focused pane, and shall retain explicit ordinary browsing for legacy offers without identities.

**CHROME-2.17** If the host, worktree, pane or owner changes while a browser offer list awaits refresh, then the application shall hide the old list instead of opening its URLs in the replacement scope.

**CHROME-2.18** While the terminal browser control is visible, the application shall use the same primary glyph and plain button styling as Back, with Liquid Glass on iOS 26 and newer and translucent material on earlier versions while preserving its available-resource badge, busy indication and accessibility.

**CHROME-2.19** When a browser presentation is canceled before its sheet mounts, the application shall release its reservation and defer the same offer for an authorized retry without requiring a dismissal callback.

**CHROME-2.20** If an abandoned browser sheet sends a late mount or dismissal callback, then the application shall ignore that callback without releasing or consuming its replacement presentation.

**CHROME-2.21** If a manual browser action is rejected for unavailable presentation or stale pane authorization, then the application shall display actionable feedback instead of silently ignoring the tap.

**CHROME-2.22** When the badged browser control has an abandoned presentation reservation, the application shall allow an authorized retry to present the originating browser after foreground or follower-to-owner transitions.

**CHROME-2.23** When the user taps the globe or its visible available-resource badge, the application shall invoke the same browser action.

**CHROME-2.24** When tab selection changes during a pending viewport resize, the application shall resize only the selected tab, apply the latest requested geometry without duplicate requests, and cancel remaining resize work on close.

**CHROME-2.25** While the selected remote HTTP(S) page has no rendered frame or a current remote browser error, the application shall hide the toggle between the device and the host; when that page renders successfully, the application shall offer the device only through the toggle, naming each side after the device and the host.

**CHROME-2.26** When the mobile remote browser reconnects after suspension, the application shall restore its selected tab if it still exists and shall not repeat a successfully acknowledged initial URL launch.

**CHROME-2.27** When a mounted mobile browser backgrounds and its ownership snapshot clears during transport suspension, the application shall retain the browser sheet until explicit dismissal or confirmed ownership loss.

**CHROME-2.28** While a retained mobile browser sheet's biometric gate is locked, the application shall hide its page, address, tab metadata, and browser controls until the gate unlocks.

**CHROME-2.29** While multiple terminal overlay actions appear on the right, the application shall join their backgrounds into one capsule, using Liquid Glass on iOS 26 and newer, while preserving separate accessible touch targets.

### CHROME-3.x — Authenticated transport

**CHROME-3.1** When a paired peer opens the Chrome subsystem, the application shall await host acceptance, enforce its management capability, pass its authenticated identity, and carry bounded JPEG responses over framed SSH.

**CHROME-3.2** While Graftty owns a Chrome debug endpoint, the application shall reject its port through the general browser tunnel even for a paired peer with loopback permission.

**CHROME-3.3** When a paired client requests a protected Chrome port through direct-tcpip, the application shall refuse the connection and shall restore ordinary listener access after protection ends.

**CHROME-3.4** When browser navigation crosses the Chrome channel, the application shall encode typed back, forward, and reload actions with their selected-tab identity, reject invalid tab identities, and decode state from hosts without navigation availability.

**CHROME-3.5** When a viewer requests a typed selected-tab viewport, the application shall accept widths from 320 through 1024 and heights from 240 through 1600 within 1500000 pixels and reject other dimensions or invalid tab identities.

**CHROME-3.6** When viewport metadata crosses the Chrome channel, the application shall preserve each frame's CSS width, height, and viewport identity and decode legacy frames and state without that metadata.

**CHROME-3.7** When a host tab URL exceeds its metadata budget, the application shall preserve an optional truncation flag across the Chrome channel and decode legacy tabs without that flag.

**CHROME-3.8** When a Chrome response contains a selected-tab URL bounded to 8192 bytes, 31 other URLs bounded to 2048 bytes, and a maximum-size JPEG, the application shall encode JSON-escaped metadata within the one-megabyte response limit.

**CHROME-3.9** When Chrome frames cross chrome-tabs-v2, binary encoding shall transmit raw JPEG bytes without base64 expansion, decodeAuto shall accept both binary and legacy JSON responses, and frame polls with matching lastSequence shall preserve frameUnchanged compatibility.

**CHROME-3.10** When a client opens `chrome-tabs-v3@graftty.dev`, the host shall push binary JPEG frames (`\x89GCF`) immediately upon CDP `screencastFrame` arrival with latest-frame-wins backpressure, while older clients and hosts continue to interoperate via `chrome-tabs-v2` / `v1` polling.

### CHROME-4.x

**CHROME-4.1** When a page opens on the device, the application shall authorize and prepare the retained original URL before presenting it and shall reject any changed URL.

**CHROME-4.2** If the originating browser scope loses ownership or is dismissed during authorization or listener preparation, then the application shall cancel the device page, release callback listeners and require another explicit open.

**CHROME-4.3** When a sign-in open in the device's Safari redirects to the unchanged localhost callback, the application shall keep its foreground callback leases alive and forward the original request to the authorized host.

**CHROME-4.4** If a canceled device attempt resumes after another explicit attempt opens its callback, then the application shall preserve the replacement listener and ignore the obsolete transport result.

**CHROME-4.5** When the user moves from host Chrome to the device, the application shall use the retained original OAuth offer for sign-in, otherwise use the current selected HTTP(S) page, and reject an authorization page without its originating offer.

**CHROME-4.6** When a page open on the device backgrounds or waits for foreground transport reconnection, the application shall retain the same Safari presentation and callback listener, resume callbacks through the current host connection when ready, and cancel unfinished preparation until the pane is ready again.

**CHROME-4.7** While multiple device browsers share a Mac callback endpoint, the application shall skip a suspended browser's retained connector and forward through an active browser before writing socket data.

**CHROME-4.8** When a device page's preparation finishes before its presenting view has appeared, the application shall defer Safari presentation until that view has appeared.

**CHROME-4.9** While a page can open on the user's device or on its host, the application shall name each choice after the device or host whose browser it uses, describe a page loaded through the host as localhost via that host, and call a host without a name Host.

**CHROME-4.10** When a link opens on the phone, the application shall start in the phone's browser and shall use host Chrome only after the user chooses the host, passing it the original URL and request identity.

**CHROME-4.11** If the phone cannot open a link, then the application shall show the reason and offer to try the phone again or, while the user controls the pane, to open the link on the host, and shall not switch to the host automatically.

**CHROME-4.12** If the pane becomes unavailable while a page is still being prepared on the device, then the application shall discard that attempt and prepare the page again when the pane is ready.

**CHROME-4.13** While a page is open in the device's Safari and the user controls the pane, the application shall offer the host in the share menu; when the user chooses it, the application shall close Safari and send the original URL to host Chrome.

**CHROME-4.14** When the user taps Done in the device's Safari or opens its page in the browser app, the application shall close the whole browser and return to the terminal.

**CHROME-4.15** If Graftty locks while a page is open on the device, then the application shall close the page and shall not load it again until the user asks after unlocking.

**CHROME-4.16** While the pane's Browser menu or list shows web pages, the application shall offer each page on the device and on the host, naming each, offer the host's Chrome tabs, and enable host choices only while the user controls the pane.

**CHROME-4.17** If the host refuses to prepare a sign-in on the device, then the application shall show the host's reason.

**CHROME-4.18** When a localhost page with a localhost sign-in callback opens on the device, the application shall forward both the page's port and the callback's port without requesting sign-in approval, and name only the port that it cannot use.

**CHROME-4.19** If a server on the host refuses one connection from a page open on the device, then the application shall fail only that connection and keep the page open.

**CHROME-4.20** When a link opens in the browser of the user's device, the application shall load a localhost page through the host, ask the host to approve a public sign-in page that returns to localhost, open other public pages directly, and refuse a localhost return address it cannot identify, an address or return address that means something else on each machine, such as 0.0.0.0, and any link that is not HTTP or HTTPS.

**CHROME-4.21** When the user moves a page between the device and host Chrome, the application shall keep the page open in the place the user chose last, however quickly the choices follow each other.

**CHROME-4.22** If something else covers the browser when a page is ready on the device, then the application shall open the page when the cover closes, or after five seconds say why it could not open and offer to try again.

### CHROME-5.x

**CHROME-5.1** When the iOS project is regenerated, the application shall place Chrome rendering tests only in the foreground browser test host and retain ordinary session tests in the unhosted unit bundle.

**CHROME-5.2** When the browser test host metadata is regenerated, the application shall retain its launch-screen declaration so native keyboard and viewport tests use modern scene geometry.

## URL — Worktree URL Handler

### URL-1.x

**URL-1.0** A deep-link target parsed from a `graftty://open` URL: either a specific pane session (which implies its worktree and pane) or a repo+worktree pair (worktree-level, pane-agnostic).

**URL-1.1** The application shall parse a graftty://open URL into a worktree-or-session deep-link target, accepting a session name, a repo+worktree pair, and preferring the session when both are present.

**URL-1.2** Given a worktree-panes snapshot, the application shall resolve a deep-link target to a worktree path (and, for a session target, the matching pane session name), or report which part was unknown.

**URL-1.3** Given the tracked repos, the application shall resolve a deep-link target to a worktree path (and, for a session target, the owning pane slot), or report which part was unknown.

### URL-2.x

**URL-2.1** When the macOS app opens a `graftty://open` URL that resolves to a tracked worktree, the application shall select that worktree, focus the resolved pane when one is present and the worktree is running, and bring the app to the foreground.

**URL-2.2** When a macOS deep link selects a running worktree, the application shall restore any missing terminal surfaces using the worktree's existing pane sessions before bringing the app to the foreground.

### URL-3.x

**URL-3.1** When the iOS app opens a graftty://open URL that resolves against the connected host's worktree-panes snapshot, the application shall select that worktree and focus the resolved pane session.

## IMAGE — Native Image Preview

### IMAGE-1.x

**IMAGE-1.1** When graftty preview runs without a terminal, the CLI shall send ordered absolute file paths and the originating pane session through app IPC without emitting image bytes, terminal escapes, or padding, and shall propagate rejection and transport failures.

**IMAGE-1.2** When graftty image receives legacy width and pad options, the CLI shall accept them without reserving terminal rows, and shall encode a response-bearing native preview request.

**IMAGE-1.3** When a pane requests a native image preview, the application shall replace only that pane's preview, retain a bounded number of previews, and dismiss only the requested pane.

**IMAGE-1.4** When a native image tray renders, the application shall initially overlay at most 45 percent of the pane height and 360 points without resizing the terminal, and delegate file rendering, page navigation and zoom to Quick Look.

**IMAGE-1.6** When Graftty installs the graftty-preview skill, the skill shall describe the movable and resizable macOS tray and the owning Mobile pane's Preview control for native Quick Look, explain collection navigation and automatic mobile opening, and acknowledge requests without claiming the user saw the image.

**IMAGE-1.7** When an image tray arrives or closes, the application shall preserve terminal focus, and shall dismiss on Escape only when the preview owns focus, restoring its previous responder.

**IMAGE-1.8** While panes are split or worktrees are switched, the native tray shall show only the focused or visible zoomed pane's image and retain inactive previews without replacing it.

**IMAGE-1.9** When preview file loading finishes after a newer request or dismissal, the application shall discard the older result instead of replacing or resurrecting the pane preview.

**IMAGE-1.10** When graftty image identifies its originating pane, the application shall use registered session membership after directory changes, route iOS leadership to native mobile offers, and decline automatic delivery for unsupported or other Mac leaders without opening on the host Mac.

**IMAGE-1.11** While the native image tray is visible, the application shall keep terminal content below it clickable and at its original size.

**IMAGE-1.12** When a mobile leader receives an image request, the application shall offer the validated file snapshot for its originating pane, replacing that pane's previous image offer without rereading a changed file.

**IMAGE-1.13** When an image request reaches the application, it shall offer validated bytes with explicit file preview intent and recipient metadata to its iOS pane leader and leave the host tray unchanged, retain previews without an available leader for manual worktree browsing, and reject unmappable recipients and invalid origins before publication.

**IMAGE-1.14** While the native preview tray toolbar is visible, the application shall hide single-file navigation and keep available file selection, Open and Close controls legible and reachable in both wide and narrow panes.

**IMAGE-1.15** When the user selects Open from a native preview tray, the application shall open a permitted snapshot in its default application, block executable content and downloaded HTML, and display launch errors without dismissing the collection.

**IMAGE-1.16** When the user drags the image tray header, corner grip, or bottom edge, the application shall move or resize the tray within the terminal content bounds while retaining usable controls and an unobscured terminal region, without resizing the terminal grid.

**IMAGE-1.17** While a user moves or resizes the image tray through pointer input, the application shall keep its native controls operable and allow clicks outside the tray to reach the unchanged terminal surface.

**IMAGE-1.18** When the user clicks the native preview tray navigation or Close controls, the application shall perform that action without starting a header drag, and restore terminal focus when closing a focused preview.

### IMAGE-2.x

**IMAGE-2.1** When a native preview offer crosses a host connection, the application shall preserve optional native preview intent, collection identity and recipient metadata while decoding absent or unknown intent without treating it as a native preview request.

**IMAGE-2.2** When image offers arrive for a focused owned mobile pane, the application shall expose only the latest image intended for that pane and device through Images and retain absent or unknown intent in Browser resources.

**IMAGE-2.3** If an image download or presentation loses its original host, worktree, pane, device, focus, ownership or latest offer, then the application shall reject its completion and cancel the stale preview.

**IMAGE-2.4** When a mobile preview request arrives for the focused owning pane, the application shall automatically present the file preview once and retain a Preview action for manual reopening after dismissal.

**IMAGE-2.5** If the latest mobile image changes during download or viewing, then the application shall discard stale bytes, close the old preview and automatically open the replacement when the pane remains focused and owned.

**IMAGE-2.6** If a mobile image is unavailable or cannot be downloaded or natively previewed, then the application shall show an actionable image error and allow a later retry.

**IMAGE-2.7** When validated image snapshots are offered to mobile, the application shall attach explicit image intent and recipient metadata, preserve revision ordering and replace only older image snapshots in the same worktree and pane.

**IMAGE-2.8** When a mobile image opens, the application shall use a native Quick Look controller in a navigation container with a Done action and the system image zoom and sharing interface.

**IMAGE-2.9** If an image transfer fails or is cancelled after receiving bytes, then the application shall remove its temporary download directory; when its preview closes, the application shall remove the completed local file.

**IMAGE-2.10** While a mobile image preview is mounted, the application shall retain its local file and presentation across temporary scene pauses and system sharing, until actual pane, ownership or offer changes or dismissal.

**IMAGE-2.11** When the mobile pane lacks horizontal room for Preview and Browser, the application shall stack their existing minimum 44-point targets vertically, scroll the column if pane height is insufficient, and keep each action reachable within the clipped pane while retaining horizontal controls in wider panes.

**IMAGE-2.12** When files are previewed in a worktree, the host shall retain their collections for all authorized clients of that worktree, independently of the originating pane, display owner, and temporary delivery expiry.

**IMAGE-2.13** When a preview's automatic delivery expires or is withdrawn, the host shall retain it in the worktree library without automatically reopening it on a device.

**IMAGE-2.14** When a client browses worktree previews, the application shall show the newest collection first, preserve file order within each collection, and include previews from other panes and devices without including ordinary browser offers.

## PREVIEW — Native File Preview

### PREVIEW-1.x

**PREVIEW-1.1** When graftty preview receives a local file path, the CLI shall request a native preview through the same pane-scoped IPC as the legacy image alias.

**PREVIEW-1.2** When files are requested for native preview, the application shall snapshot readable regular files of any type in order and reject empty collections, more than 20 files, files over 20 MB, or collections over 50 MB.

**PREVIEW-1.3** When a native file preview collection opens on macOS, the application shall use Quick Look for files without a selectable text renderer, navigate files in request order, reset selection on replacement, and retain its private snapshot files until the tray releases them.

**PREVIEW-1.4** When a preview file snapshot is released, the application shall remove its private temporary directory without deleting the original file.

**PREVIEW-1.5** When a native macOS preview is dismantled before attachment, after window closure, or more than once, the application shall close Quick Look safely, reject subsequent preview updates, and retain its snapshots until native teardown completes.

**PREVIEW-1.6** When a Mac preview arrives, the application shall retain the latest 32 requests as session history grouped by worktree, including replaced and closed previews, whose snapshots change only as PREVIEW-1.17 follows a latest preview.

**PREVIEW-1.7** When a Mac preview arrives, the application shall reuse one resizable standard window per worktree without taking terminal focus, and closing that window shall retain its history for reopening.

**PREVIEW-1.8** While the selected local worktree has a preview or preview history, the application shall expose a top-right Preview control that reopens its latest request and lists earlier requests from that worktree only.

**PREVIEW-1.9** When a user shows a preview inside its terminal or pops it into a window, the application shall transfer the same snapshot collection without adding history entries and select its worktree and pane when returning to the terminal.

**PREVIEW-1.10** When returning a preview to a registered pane whose renderer has been evicted, the application shall allow terminal navigation to wake that pane rather than require an existing renderer.

**PREVIEW-1.11** When a pane with a preview moves to another worktree, the application shall resolve active preview controls and return navigation against its current worktree while retaining the original request's history grouping.

**PREVIEW-1.12** While a Mac preview window is open, the application shall use one path bar for worktree, files and history, and disallow automatic system tabs.

**PREVIEW-1.13** While preview chrome follows the Ghostty theme, the application shall update its window and tray colors without changing Quick Look's system document appearance.

**PREVIEW-1.14** While a preview has earlier requests or multiple files, the application shall combine file selection and deduplicated worktree history in one menu, show collection navigation only for multiple files, and raise an existing worktree window without replacing its selection.

**PREVIEW-1.15** When a remote preview window is hidden or closed and reopened, the application shall retain its remote catalog transport for browsing and downloading history.

**PREVIEW-1.16** When a library download is superseded before task cancellation is observed, the application shall discard its result without changing the selected preview or appending discarded history.

**PREVIEW-1.17** When a source file of the latest preview from a pane changes, whether written in place or atomically replaced, the application shall update that preview and its stored collection without adding a history entry.

**PREVIEW-1.18** When a newer preview replaces a pane's latest preview, the application shall stop following the earlier preview so that it remains an unchanged snapshot in history.

**PREVIEW-1.19** If a followed source file is removed, unreadable, or too large, then the application shall keep showing the last good content and resume updating when the file becomes readable again.

**PREVIEW-1.20** When a preview revision reaches an open native preview, the application shall show the new content in the same preview, keeping the selected file of its collection and the retained old snapshot until the renderer has switched.

**PREVIEW-1.21** When a remote host's catalog reports a newer revision of a displayed preview, the application shall download it and update that preview in place.

**PREVIEW-1.22** When a macOS preview window is resized, hidden, or updated, the application shall preserve its requested size without repeated titlebar-height growth or constraint exceptions.

**PREVIEW-1.23** While a macOS preview file menu is visible, the application shall fit its width to its menu items up to 360 points and the available header space, leaving unused header space available for dragging.

**PREVIEW-1.24** When a Mac preview displays HTML or plain text, the application shall allow the user to select and copy the displayed text in the window or inline tray.

**PREVIEW-1.25** While a preview's theme, navigation data and control visibility are unchanged, the Mac shall retain its menus and layout and use the latest actions.

**PREVIEW-1.26** When a Mac preview displays a Markdown file, the application shall render it as a selectable document using the active Ghostty theme.

**PREVIEW-1.27** When a Mac preview renders Markdown, the application shall use Ghostty's configured font size for proportional prose, use the configured terminal font families for fenced code, and highlight syntax for recognized language tags.

**PREVIEW-1.28** When a pane previews files or reloads their contents, the host shall restrict reads to regular files inside the originating worktree and exclude Graftty private state.

**PREVIEW-1.29** When the Mac stores a downloaded preview, it shall quarantine the file and block external launch of active content.

**PREVIEW-1.30** When a tracked pane on a headless runner requests a file preview, the runner shall publish the ordered collection for paired clients to list and read in that worktree and address automatic delivery to its mobile owner.

**PREVIEW-1.31** When a Mac preview displays HTML, the application shall run inline JavaScript in a sandbox that blocks external scripts, network requests and shared storage.

**PREVIEW-1.32** When the user clicks Preview for an open Mac preview window, the application shall hide it only if it was in front at the start of the click and otherwise bring the same window forward without changing its selection.

**PREVIEW-1.33** When the user activates a web link in a Markdown preview on Mac or mobile, the application shall open it externally and keep the preview in place.

**PREVIEW-1.34** While a Mac preview window or focused inline tray displays text, the application shall zoom the document with Command-plus and Command-minus without resizing terminal text.

**PREVIEW-1.35** When a Markdown file is selected, the application shall offer to open its themed HTML rendering in the default browser without exposing the source file.

**PREVIEW-1.36** While a worktree question is waiting, its Mac preview window shall show the question, choices, reply field and Send beside the document, or below it when the window is narrower than 640 points, and keep them in place while the user changes files.

**PREVIEW-1.37** If a file named by a question cannot be previewed, then the Mac preview window shall name that file and keep the question answerable.

**PREVIEW-1.38** When the user clicks Go to worktree in a Mac preview window, the application shall bring Graftty forward on that preview's worktree, local or remote, and leave the preview open.

**PREVIEW-1.39** If a document loads in a visible Mac preview but WebKit does not draw it, then the application shall load it again in a new web view, and after two replacements also fail it shall report that the document could not be previewed.

### PREVIEW-2.x

**PREVIEW-2.1** When file preview offers arrive on mobile, the application shall select the latest preview for its owning pane and device, recognize legacy image intent, and exclude both from Browser resources.

**PREVIEW-2.2** When a mobile preview collection is offered, the host shall publish all files atomically with a shared collection identity, preserve their order and recipient, and replace only older previews from that pane.

**PREVIEW-2.3** When a new preview is available on the focused mobile pane the user controls, the application shall open it once when presentation is available, defer while another resource is open, retry after cancellation before presentation, and retain consumption after presentation or failure across navigation and reconnect.

**PREVIEW-2.4** When a mobile preview collection uses Quick Look for every file, the application shall provide all files to one native Quick Look controller in request order with a Done action.

**PREVIEW-2.5** When multiple files share a native preview collection identity, mobile shall retain request order and exclude files from other collections, panes or devices.

**PREVIEW-2.6** If any file in a preview collection fails to download, then mobile shall remove previously downloaded files from that collection and present no partial collection.

**PREVIEW-2.7** When the host evicts or withdraws a preview collection, the application shall remove the whole collection so mobile cannot receive a partial set of files.

**PREVIEW-2.8** When a multi-file preview arrives for the focused owning mobile pane, the application shall automatically download and present the complete collection in order and retain the downloaded snapshots after dismissal for reopening during the session.

**PREVIEW-2.9** When a downloaded mobile preview is dismissed, the application shall retain session-scoped access to its snapshots after host offers expire and pane views are recreated, without downloading again or automatically reopening it.

**PREVIEW-2.10** While a native preview covers a mobile terminal, the application shall preserve its live terminal channel and mounted session through presentation and dismissal, and perform normal pane cleanup only when the pane is actually removed.

**PREVIEW-2.11** When clients browse preview history, the application shall use the first filename and remaining file count as the collection title, preserve optional creation times across connections, and omit unknown times from legacy offers.

**PREVIEW-2.12** When a followed preview's source files change, the host shall revise its stored collection in place, keeping its collection and offer identities and raising its content revision so that clients can refresh without treating it as a new request.

**PREVIEW-2.13** When the host revises a mobile preview being viewed, the application shall download the new content and show it in the open preview without closing it, and shall not reopen a preview the user dismissed.

**PREVIEW-2.14** When a mobile preview displays HTML, the application shall allow the user to select a word in the rendered document and copy it.

**PREVIEW-2.15** When a mobile preview collection includes a Markdown file, the application shall render it as a selectable document using the host's Ghostty colors and font size, use the configured terminal font families for fenced code, and highlight syntax for recognized language tags.

**PREVIEW-2.16** When retaining preview history, the host shall expire collections after seven days, retain at most 32 per worktree and 128 globally within 256 MiB, and remove a deleted worktree's offers and files.

**PREVIEW-2.17** While an iPad preview is open, the application shall offer controls to expand the selected file to full screen, return to the sheet, and open HTML and rendered Markdown in the default browser or use a compatible app for other file types.

**PREVIEW-2.18** When a mobile preview displays HTML, the application shall run inline JavaScript in a sandbox with an opaque origin.

**PREVIEW-2.19** When a mobile agent question has a linked document, names a preview file, or asks to review a preview, the application shall open the matching collection first and keep other questions directly accessible.

**PREVIEW-2.20** While reviewing a preview for a mobile decision, the application shall keep the question at the bottom, compact it as the document scrolls, and let the user switch between the answer and the same document without losing their place.

**PREVIEW-2.21** When the user chooses Open in Browser for a mobile Markdown preview, the application shall send the rendered document to the default browser.

**PREVIEW-2.22** While a mobile Markdown or HTML preview is displayed, the application shall support Command-plus and Command-minus from a hardware keyboard.

### PREVIEW-3.x

**PREVIEW-3.1** When an agent session starts, the application shall instruct agents to explain visually useful material with self-contained HTML and deliver it through graftty preview.

**PREVIEW-3.2** When an agent session starts, the application shall instruct agents to run graftty preview on every document they create for the user to review and to name it in the files of any question about it.

### PREVIEW-4.x

**PREVIEW-4.1** While several controls show one worktree's open resources, such as a preview button and a preview window, or each mobile pane's browser button and the worktree preview menu, the application shall poll the host for that worktree's resources once per interval, listing at once when another control appears, and shall stop polling when the last control goes away.

## CHAT — Chat

### CHAT-1.x — Conversation Model

**CHAT-1.1** If a conversation record has a kind this version does not know, then the application shall decode it as unknown and keep the records around it.

**CHAT-1.2** When the user sends a message during the agent's turn, the application shall add it to the request of that turn.

**CHAT-1.3** When the user sends a message after the agent's turn ended, the application shall start a new request, also while a background task still runs.

**CHAT-1.4** When an automatic turn names the task, tool or message that caused it, the application shall add it to the request of that cause.

**CHAT-1.5** If an automatic turn has no known cause, then the application shall show it under a line of its own and leave the state of every request unchanged.

**CHAT-1.6** When the agent follows a text of at most 200 characters in one plain paragraph with another step, the application shall treat the text as a note that folds with the steps.

**CHAT-1.7** While a task that a finished request started still runs, the application shall call the request replied and name the task, and shall call it done when the task ends.

**CHAT-1.8** While the agent waits for an answer, the application shall call its request one that needs the user.

**CHAT-1.9** If a turn is cut off, then the application shall call its request stopped and never working.

**CHAT-1.10** The application shall never show launch text as the user's words, or a command that only reports to Graftty as a step.

**CHAT-1.11** The application shall say that steps changed nothing only when the worktree was compared and no file had changed.

**CHAT-1.12** The application shall derive the same conversation from the same events however they are grouped.

**CHAT-1.13** When something changes in a long conversation, the application shall send only the request it belongs to.

**CHAT-1.14** While a request has thousands of steps, the application shall send only the text or the step that changed.

**CHAT-1.15** If a change does not fit the conversation a device holds, then the application shall load the conversation again.

**CHAT-1.16** When the user holds a message for the agent's next turn, the application shall show it as a request of its own that waits to start, and give that request the turn that takes the message.

**CHAT-1.17** When a message is taken back, the application shall remove it, and its request if that holds nothing else.

**CHAT-1.20** When a device asks for the new conversation and the host is older, the application shall show today's Chat.

**CHAT-1.21** While a viewer has not asked for the new conversation, the host shall never send it one.

**CHAT-1.22** The application shall read and answer a running helper of any earlier version through a message format that never changes.

**CHAT-1.23** When a device opens a conversation again and the host still holds every update it missed, the application shall keep what it shows and load only those updates.

**CHAT-1.30** While the theme's own colors have too little contrast, the application shall adjust conversation text to at least 4.5 to 1.

**CHAT-1.31** While the window has no room for a 380 point conversation beside a 480 point panel, the application shall use the iPhone arrangement.

**CHAT-1.32** While a message waits for the user to send it again, the application shall show it as a request of its own that waits to start, and no turn shall take it.

### CHAT-2.x

**CHAT-2.1** If a process other than the Graftty app connects to the helper, then the helper shall close the connection without reading a request.

**CHAT-2.2** If the files of a copy of the Graftty app differ from the original when the copy connects, then the helper shall refuse it, even when the copy was signed again.

**CHAT-2.3** If a process connects to the helper and then turns into the Graftty app, then the helper shall ignore every request made through that connection.

**CHAT-2.4** When the helper decides whether a process is the Graftty app, it shall use nothing that an agent receives through its environment, arguments or files.

**CHAT-2.5** While the helper belongs to a build signed by a team, the helper shall refuse an app that the team did not sign.

**CHAT-2.6** While the helper runs, its socket shall be readable and writable only by its user, in a folder only that user can open.

**CHAT-2.7** If the Graftty app connects to the helper and another program then runs in its process, then the helper shall ignore every request that program makes.

**CHAT-2.8** If the path of the helper's socket is too long for the system, then the helper shall report the length instead of starting.

**CHAT-2.9** If the helper cannot read its own code signature, then the helper shall report it instead of starting.

## AGENT — AGENT

### AGENT-1.x

**AGENT-1.0** Liveness of a claude agent session as reported by `claude agents --json`. The JSON exposes exactly two states; richer "needs input"/"completed" states live only in the interactive Agent View, not the JSON.

**AGENT-1.1** When the registry refreshes, the application shall key each claude session's busy/idle status by the `ZMX_SESSION` it inherited from its Graftty pane.

**AGENT-1.2** If a claude session reports no `ZMX_SESSION` (it is not running inside a Graftty pane), then the application shall omit it from the liveness map.

**AGENT-1.3** paneSlot(forSessionName:) resolves a zmx session name to its pane slot or nil when unmatched.

**AGENT-1.4** When multiple claude sessions resolve to the same pane, the application shall report that pane as busy if any of its sessions is busy.

### AGENT-2.x

**AGENT-2.1** While a pane has a live notify attention ping, the application shall render that ping in preference to any derived busy/idle status.

**AGENT-2.2** While a pane has no live attention ping, the application shall surface a busy agent session by rendering the pane title in italic (not a capsule), and render the title upright when idle.

**AGENT-2.3** If the `claude agents --json` invocation fails or returns unparseable output, then the application shall produce an empty Claude polling result without crashing.

**AGENT-2.4** When a slow poll is superseded by a newer refresh, the application shall drop the stale poll's late write so the newer result wins.

**AGENT-2.5** When Codex or Claude hooks report turn activity, the application shall include their working panes in Running and project working counts, remove stopped or waiting panes, and clear activity when the pane's command ends.

**AGENT-2.6** The application shall bound each `claude agents --json` and `ps` liveness-poll subprocess with a 5-second timeout, and if that timeout expires, then the application shall produce an empty Claude polling result so the next tick can poll again.

**AGENT-2.7** While a running agent has a liveness registry, the application shall treat observed busy turns as working and missing entries as idle. Without a registry, unknown activity shall count as working.

**AGENT-2.8** While an agent is working, the application shall omit the running status spinner from its tab and sidebar row.

**AGENT-2.9** When provider activity arrives through the durable file handoff, the application shall update the tracked pane's busy state using the original hook event and attention reason while leaving legacy progress without hook metadata unchanged.

**AGENT-2.10** While a registered Codex session has a live app-server and an observed active thread, the application shall include its pane in sidebar working activity even when provider hooks are absent, and shall discard polled activity when the provider no longer confirms it.

**AGENT-2.11** While the Mac application is inactive and memory pressure is below critical, the application shall continue polling provider activity so Mobile receives current Working status.

**AGENT-2.12** When a Claude Stop hook reports a background subagent still in flight, the application shall keep the pane in Running until a later Stop reports no running subagents or a different Claude session starts in that pane.

**AGENT-2.13** While a Claude session's turn is over and only a background shell command is still running, the application shall report its pane as idle.

**AGENT-2.14** When Claude reports that its session is idle after the last activity its hooks reported, the application shall report the pane as idle, unless the session waits for a background subagent.

**AGENT-2.15** When the application polls Claude sessions, it shall parse the process list off the main thread, because every agent's environment and launch prompt appears in it.

### AGENT-3.x

**AGENT-3.1** When an explicit provider attention event carries a `paneSessionName` resolving to a live pane, the application shall attach the needs-input attention to that pane rather than the worktree.

**AGENT-3.2** If an explicit provider attention event has no pane session resolving to a live Graftty pane, then the application shall attach needs-input attention at worktree scope.

**AGENT-3.3** When the user activates an agent-stop desktop notification, the application shall focus the pane whose session produced it, falling back to the worktree's first pane when the session no longer resolves.

**AGENT-3.4** When a provider reports SessionStart, UserPromptSubmit, PostToolUse, or PostToolUseFailure, the application shall clear that session's stopped-turn attention and the prompts that AGENT-3.68 says are over, and older unowned legacy attention, while preserving other identified sessions, user notifications, and command-finished markers.

**AGENT-3.5** When a top-level provider hook reports a bare turn Stop, the application shall record an unseen stopped turn for the worktree without creating a needs-input prompt or a waiting-for-you notification.

**AGENT-3.6** When a provider hook explicitly reports a surfaced permission request, user question, or plan-review prompt, the application shall create the corresponding needs-input attention for that agent.

**AGENT-3.7** While provider-owned needs-input attention remains unacknowledged at a pane or worktree target, repeated signals from the same stable provider session shall keep that attention and its time, name the most recent request, and post no other desktop notification.

**AGENT-3.8** When Codex emits PermissionRequest before its approval reviewer decides whether user input is required, the application shall not create needs-input attention.

**AGENT-3.9** When an agent reports a recap with a task-specific emoji, the application shall retain it for the current turn and attach it to completion attention once without requesting another turn.

**AGENT-3.10** When an agent stops without a required recap, the application shall request a recap as a fallback and allow completion if that correction turn also fails.

**AGENT-3.11** While several agents share a worktree, the application shall accept only a recap from the agent whose stopped turn is being handled.

**AGENT-3.12** When a legacy socket client sends an Attention report message, the protocol shall preserve its structured recap, calling worktree, and agent identity.

**AGENT-3.13** When a sandboxed agent reports a recap and then stops, the application shall consume one durable stopped-turn file containing that recap without requiring control-socket access.

**AGENT-3.14** When a sandboxed agent stops without a required recap, the Stop hook shall request a recap as a fallback and allow completion if that correction turn also fails.

**AGENT-3.15** When stopped-turn files exist before or arrive after the Attention watcher starts, the application shall process both through directory events with a periodic scan as backup.

**AGENT-3.16** When duplicate Stop hooks run for the same provider turn, the application shall queue one stopped card and shall not request another recap after the first hook consumes it.

**AGENT-3.17** When an agent reports task context, the application shall validate and retain it while decoding older recaps without a context field.

**AGENT-3.18** When an agent reports an emoji for its worktree, the application shall accept one emoji and up to three distinct alternatives while decoding older recaps without emoji fields.

**AGENT-3.19** When a tracked agent has no Graftty wrapper identity, its recap shall publish immediately under its native identity, and its matching Stop hook shall create completion attention once.

**AGENT-3.20** When a tracked Codex session has no wrapper registration, the CLI shall derive a stable report identity from the first non-empty thread ID or native session ID.

**AGENT-3.21** When an agent resumes in a sandbox after a stopped turn, the application shall consume its durable progress event and clear only an older stopped card from that session.

**AGENT-3.22** When a new Attention report omits its task-specific emoji, the CLI shall reject it with an actionable error before staging it, while older saved recaps remain decodable.

**AGENT-3.23** When a staged recap lacks an emoji, the Stop hook shall preserve the legacy recap without requesting a correction turn.

**AGENT-3.24** When a user turn starts, the application shall explain when to report and allow silent conversation with fresh context without requesting another final response or acknowledging routine team notifications.

**AGENT-3.25** When an absolute GRAFTTY_ATTENTION_DIR is configured, the application shall use that directory for Attention handoff so isolated provider tests cannot publish into the user's notification queue.

**AGENT-3.26** When an agent reports from a sandbox that cannot inspect its delivery socket, the application shall resolve its registered identity using current process identity and worktree and pane ownership without requiring socket reachability.

**AGENT-3.27** When a new user turn starts, the application shall discard that agent's report and completion receipts so a later Stop cannot reuse an earlier turn's report.

**AGENT-3.29** When a registered agent reports its recap, the CLI shall publish its brief immediately through the private file handoff before Stop runs.

**AGENT-3.30** When the app receives an Attention recap, it shall persist the brief immediately while reserving stopped attention and its notification for the actual Stop hook.

**AGENT-3.31** When a report recovers after completion through another delivery path, the application shall ignore duplicate completion and record newer provider turns without reusing the consumed recap.

**AGENT-3.32** When a Claude session exports only CLAUDE_CODE_SESSION_ID, the application shall derive the same canonical report identity from it that a registered presence record carries, so a recap files under the identity the app already consumes.

**AGENT-3.33** When an agent submits a worktree drawing, the application shall accept only a 96-by-64 or 64-unit SVG of at most 16384 bytes built from allowlisted shapes, gradients and text whose paints are palette tokens or local gradient references, and reject scripts, event handlers, external references, embedded images and foreign content.

**AGENT-3.34** When a valid recap newer than the worktree's brief carries a drawing for a linked worktree, the application shall adopt it if the worktree has none, replace it only for a purpose change or a one-time redraw, keep its assigned hue across redraws, and ignore drawings for the home checkout.

**AGENT-3.35** When the application records a recap that carried a worktree icon, it shall store and broadcast that recap without the icon SVG.

**AGENT-3.36** When the application renders agent recap guidance, it shall explain the optional worktree drawing, varied compositions, its palette tokens and the redraw rule while retaining assigned identity between updates.

**AGENT-3.37** When an Attention report carries a drawing that fails validation, the CLI shall reject the report with the specific reason before staging it.

**AGENT-3.38** When an agent reports a recap carrying a valid drawing of up to 16384 bytes, the application shall deliver that recap and its stopped turn through the file handoff.

**AGENT-3.39** When an agent reports a need with a catch-up, the application shall retain the catch-up, limited to 600 characters and allowing line breaks, while decoding older recaps without one.

**AGENT-3.40** When a client asks a host to explain a stopped agent's question, the host shall type the catch-up prompt into that agent's pane and submit it, and shall refuse a pane it cannot find or one waiting at its harness's own prompt.

**AGENT-3.41** When the application renders context-update guidance, it shall request sparse updates with a summary in one plain sentence, short history headlines, and asks with background and brief costs, show structured options for decisions including yes/no questions, and reserve text-only replies for open-ended questions within the existing per-turn guidance limit.

**AGENT-3.42** When an agent submits a worktree drawing, the application shall accept a wide 96-by-64 canvas as well as the older 64-unit square, reject any other canvas, and know which canvas a stored drawing uses.

**AGENT-3.43** When a worktree's adopted drawing uses the older square canvas, the application shall replace it with the first wide drawing a valid recap carries, even without purposeChanged, and keep its hue.

**AGENT-3.44** While a worktree's drawing uses the older square canvas, the application shall ask that worktree's agent at turn start to redraw it on the wide canvas.

**AGENT-3.45** When the application adopts a recap's drawing, it shall store the recap's iconDescription of at most 120 characters with that drawing, keep the description of a drawing it does not adopt out of the worktree, keep saved drawings without a description decodable, and reject a recap whose iconDescription is longer.

**AGENT-3.46** While a linked worktree needs a first drawing or a one-time redraw, the application shall list at turn start the descriptions of up to eight of the most recently adopted other drawings in its repository and ask for a different subject and composition.

**AGENT-3.47** When a linked worktree has a saved wide drawing from before varied compositions, the application shall request a new composition at turn start and adopt the first different wide drawing from a valid recap while keeping the worktree's assigned hue.

**AGENT-3.48** When a host supplies resolved Ghostty theme colors, the application shall include them in each agent turn's drawing guidance as a contrast reference while requiring SVG palette tokens.

**AGENT-3.49** When an agent reports a question with options, the application shall accept two to four options with distinct labels of at most 40 characters, optional costs of at most 80 characters, and at most one suggested option, reject options without a question or with a label that begins with an exclamation mark or a slash, which an agent's input would run as a command, and decode older recaps without options.

**AGENT-3.50** When a client answers a stopped agent's question, the host shall type the answer as one line without control characters into that agent's pane and submit it, and shall refuse when the question has changed or cleared, the answer is empty, the pane is gone or belongs to another agent or shell, or the pane is waiting at its harness's own prompt.

**AGENT-3.51** While a linked worktree has no drawing, the application shall ask that worktree's agent at turn start to draw one on the wide canvas, leaving the home checkout without a request.

**AGENT-3.52** While a linked worktree has no drawing, the application shall adopt the first valid drawing any agent in that worktree reports, while only the context owner may replace an existing drawing or change the rest of the retained context.

**AGENT-3.53** When any agent in a worktree reports a role, the application shall retain it on that agent with the roles it replaced, whether or not the agent owns the worktree's context, and shall send each agent's role, the agent that started it and what started it to every client, using the first sentence of a launch prompt as the role until the agent reports one.

**AGENT-3.54** When an Antigravity session exports ANTIGRAVITY_CONVERSATION_ID, the application shall derive the same canonical report identity from it that a registered presence record carries and scope pane ownership to that conversation.

**AGENT-3.55** When the application reads an Attention event, report, or context snapshot, it shall accept only a bounded regular file opened beneath its private handoff directory.

**AGENT-3.56** When validating a worktree drawing, the application shall limit it to 256 elements, 16 levels, eight nested transparency layers, a single root canvas and bounded geometry and dash patterns.

**AGENT-3.57** When a worktree created with an automatic name receives its first valid drawing from the context owner, the application shall adopt an available short task name supplied with that drawing for display only, preserving manual names, the branch and the checkout path.

**AGENT-3.58** When Needs Attention submits an answer or explanation request to a stopped Claude or Codex pane through the terminal, the host shall send the text as bracketed paste followed by one Return.

**AGENT-3.59** When Needs Attention submits text longer than 500 UTF-16 units or with more than two line breaks to a stopped Claude pane, the host shall split it between characters into consecutive bracketed pastes of at most 500 units and two line breaks each before the one Return, so that Claude does not mark the answer as pasted content.

**AGENT-3.60** When text that Needs Attention submits to a stopped Claude pane contains a PNG, JPEG, GIF or WebP file extension, the host shall start a new bracketed paste before the extension's last letter, so that Claude submits the file name as text instead of looking for an image.

**AGENT-3.61** When a permission prompt surfaces inside a Claude subagent, the application shall raise needs-input attention on the parent session's pane and show that pane as waiting, keep the attention while the parent, another subagent, or another of that subagent's tool calls makes progress or raises and clears attention of its own, and clear it when the prompted tool call, its batch of tool calls, or its subagent finishes, the parent stops with no subagent, teammate, or workflow running, a different Claude session starts in that pane, or the pane's shell reports a finished command.

**AGENT-3.62** When a notification arrives at a pane or worktree where an agent's prompt is unanswered, the application shall show the notification, keep treating the pane as waiting at a prompt, and show the prompt again once the notification clears.

**AGENT-3.63** When a covered permission becomes visible again, the application shall order it after the previous display while preserving its original time for cleanup and notifications.

**AGENT-3.64** When the host is unavailable during a subagent permission hook, the host shall recover requests and completions in event order without updating parent activity.

**AGENT-3.65** When a provider asks permission for an action it names, the application shall show the provider and the requested command or action, on one line and shortened, as that pane's needs-input text in the sidebar, the banner, and the agent card on Mac and GrafttyMobile, and shall say only that the provider needs permission when no action is known.

**AGENT-3.66** When a pane send targets a pane with a recorded open prompt, the application shall refuse it and type nothing.

**AGENT-3.67** When a pane send on a headless host targets a pane with a recorded open prompt, the host shall refuse it and type nothing.

**AGENT-3.68** While an agent's own prompt is open, the application shall keep the prompt in Needs Attention and treat its pane as waiting through progress from the agent's other tool calls, its subagents, and other agents, and shall end both when the prompted tool call finishes, the agent's batch of tool calls or turn ends, the agent starts a turn, or the pane's shell reports a finished command.

**AGENT-3.69** When Claude reports that an agent's batch of tool calls is over, the application shall end that agent's own open prompts, including one the user declined, and keep its subagents' prompts and its stopped-turn card.

**AGENT-3.70** When an agent's hooks report a worktree other than the one that owns its pane, the application shall record the agent's prompt on its pane and end it there.

**AGENT-3.71** When a provider's prompt hook cannot reach the host, the host shall recover the agent's prompt from the hook's waiting event, count a prompt that arrives both ways once, and end it only through an event that AGENT-3.68 or AGENT-3.69 names.

**AGENT-3.72** While a Claude prompt is open, when the readable session status of the same Claude process changed after the prompt was asked and has shown no open dialog for one second, the application shall end that agent's own prompts and keep its subagents' prompts.

**AGENT-3.73** If Claude's session status is missing, damaged, unknown, older than the prompt, or belongs to another session or process, then the application shall keep the prompt open.

**AGENT-3.74** When the process of an agent with an open prompt ends, the application shall end the prompts of that agent and its subagents, on the Mac and on a headless host.

**AGENT-3.81** If a waiting agent event file cannot be read when a pane send arrives, then the application shall type nothing and name the file to repair or remove, and shall send again once that file is readable or removed.

**AGENT-3.82** If the application read and applied every waiting agent event but could not save its state, then it shall still check a pane send against the recorded prompts, and shall type the text when none is open.

### AGENT-4.x

**AGENT-4.1** When `graftty notify` is given `--session <zmx-session>`, the application shall target that pane's attention overlay.

**AGENT-4.2** When `graftty notify` is given no target and `$ZMX_SESSION` is set, the application shall target the caller's pane.

**AGENT-4.3** When `graftty notify` is given no target and `$ZMX_SESSION` is unset, the application shall target the current worktree (unchanged behavior).

**AGENT-4.4** If `graftty notify` is given both `--session` and `--worktree`, then the application shall reject the invocation with a validation error.

### AGENT-5.x

**AGENT-5.1** When `graftty worktree add <name> --wait` is invoked, the application shall create a linked worktree under the destination repository, open its first terminal pane, and wait for that pane's backend to start its shell and accept any optional launch command before reporting success, even when the worktree is not selected in the Mac UI. A zmx-backed explicit launch using zsh or bash shall run from shell startup after initialization and first-prompt environment hooks, independently of the Mac renderer. Other shells with integration readiness shall wait for the first shell-ready signal; remaining shells shall use bounded spawn-time injection. Each path shall deliver exactly once and keep the creation operation pending until the backend accepts it. `--existing` shall verify and reuse an exact local branch ref. Before mutating an agent worktree, the CLI shall verify that the running app supports app-owned prompt staging, and the app shall reject obsolete file-owning prompt loaders. `--agent codex|claude|antigravity` shall accept an initial prompt of at most 131072 UTF-8 bytes, send the prompt to the app, and queue that runtime as the pane's explicit initial command after the app stages the prompt outside the PTY; the loader shall run in a known POSIX shell even when the interactive shell is not POSIX. `--command` shall accept a generic initial command; `--agent` and `--command` are mutually exclusive.

**AGENT-5.2** While a CLI worktree-creation operation is retained, the application shall expose exactly one pending, ready, or failed state by operation ID, together with the canonical worktree path used as its stable messaging address.

**AGENT-5.3** When Codex or Claude starts in a team-enabled worktree, the application shall inject context that directs the agent to the Graftty skills, states that Graftty keeps one implementer per worktree, names `graftty agent add --provider --prompt-stdin` as the way to delegate work into a new worktree and `graftty agent add --worktree --provider --prompt-stdin` as the way to add a reviewer or pair to an existing one, and delivers queued messages before normal work begins. When multiple live sessions share the same worktree and runtime, only the selected automatic-delivery owner shall render and advance that queued inbox; non-owner sessions shall still receive the team instructions without consuming the owner's messages.

**AGENT-5.4** When `graftty worktree add --agent` has no non-empty user prompt, the application shall give the runtime a built-in initial task that reviews provenance-tagged session-start team context, completes one turn, and thereby establishes the runtime's idle-message wake path.

**AGENT-5.5** Once the app accepts an agent worktree-creation request, it shall own the staged prompt until the terminal backend accepts the loader; if creation fails before then, the app shall remove the prompt. At startup it shall snapshot crash leftovers, prune expired files immediately, and remove the remaining snapshot after the recovery grace period without touching prompts created by current live operations.

**AGENT-5.6** When `graftty worktree add <name> --base <ref>` is invoked for a new branch, the application shall create that branch from the exact locally available Git-resolvable revision without fetching, reject `--base` with `--existing`, and document the option in CLI help and the built-in team session template. Before mutation, the application shall resolve the ref to an immutable commit ID. For local creation without `--project`, the application shall resolve worktree-local revisions such as `HEAD`, `@`, `HEAD~1`, and reflog selectors in the caller's worktree.

**AGENT-5.7** `graftty worktree remove <worktree>` shall resolve a tracked worktree name, absolute path, or `.` for the current worktree; reject ambiguous names and the repository's main checkout; and route removal through the same application flow as the native Delete Worktree action so successful removal tears down its panes, removes it from the UI and per-path stores, emits team departure state, and preserves its Git branch. A normal removal shall fail when Git reports modified, staged, or untracked files, include `git status --short` in the CLI error, and instruct the user to rerun with `--force`; `--force` shall mirror the UI's Force Delete action. The CLI shall poll an asynchronous operation status so slow removal does not exceed the control socket request timeout.

**AGENT-5.8** Every `graftty worktree add` request shall carry a client-generated operation ID. If a socket response is lost or times out, the CLI shall retry with the same ID and the application shall return the retained pending, ready, or failed operation instead of starting a second Git worktree mutation.

**AGENT-5.9** When `graftty worktree add --agent` reports a ready worktree, the CLI shall identify the delegated worktree's stable message address and tell the parent to pause that scope until it confirms the child is reachable, then relinquish the scope and continue only separate work.

**AGENT-5.10** When `graftty worktree add --remote <Mac>` is invoked, the CLI shall accept a connected Mac name or device ID and an optional destination project, alongside the existing branch and agent launch options.

**AGENT-5.11** When remote worktree creation omits a project, the application shall match the caller's Git origin on the destination regardless of project names or checkout paths, treating equivalent GitHub and GitLab SSH and HTTPS origins as the same repository; an explicit project shall match an exact destination name or absolute repository path, and unknown explicit projects or ambiguous matches shall fail before mutation.

**AGENT-5.12** When a CLI requests a worktree on a connected Mac, the application shall route creation and status over either an outgoing or incoming authenticated connection, preserve the operation ID across retries, and return a device-qualified message address.

**AGENT-5.13** If a remote worktree request has an unknown or ambiguous Mac target, then the application shall reject it; once dispatched, retries shall remain pinned to that device even if its label is reused.

**AGENT-5.14** When an authenticated peer creates or polls a worktree, the destination shall scope its operation ID to that peer, stage launch inputs through local creation, and return retained pending, ready, or failed results without repeating the mutation.

**AGENT-5.15** If a remote worktree RPC exceeds its transport deadline, then the application shall tell the CLI to retry the same operation within its requested timeout rather than report a terminal creation failure.

**AGENT-5.16** When remote worktree creation is requested, the CLI shall verify local app support before sending the mutation and shall bound compatibility-probe retries separately from the worktree creation timeout.

**AGENT-5.17** When `graftty worktree add` is accepted, the CLI shall default to asynchronous creation and return the pending operation ID and stable worktree address without waiting for Git or agent launch, for local and remote creation; `--wait` shall retain blocking completion and `--async` shall explicitly select the default.

**AGENT-5.18** While worktree creation is pending after the CLI disconnects or times out, the application shall retain the operation and staged launch command, wait for creation to finish, and then launch the agent without another CLI request.

**AGENT-5.19** When an agent worktree creation includes a non-empty initial prompt, the application shall save the exact prompt in the destination runtime's durable inbox before starting Git, preserve it if launch fails, and label its delivered context as the saved initial task. When a new initial task is saved for the same worktree and runtime, the application shall supersede older pending initial tasks while preserving their history and unrelated messages.

**AGENT-5.20** When worktree creation specifies an explicit base, the application shall capture its immutable commit in the checkout selected for revision lookup before accepting asynchronous creation and shall share that capture across retries of the same operation.

**AGENT-5.21** When graftty worktree pin or unpin is invoked, the application shall resolve the caller's worktree by default or a supplied tracked name or absolute path, reject ambiguous or unavailable targets and in-flight changes, persist idempotent pin state through the sidebar model without changing panes or instructions, and keep the default-branch checkout always pinned.

**AGENT-5.22** When a fresh zsh or bash session has an initial command, the application shall run it once after shell initialization and first-prompt environment hooks without waiting for a terminal renderer's PWD callback, preserve a user's custom ZDOTDIR, support zsh with line editing disabled, and remove the startup command from the environment before user initialization can spawn another shell.

**AGENT-5.23** When CLI creation starts an asynchronous terminal backend, the application shall wait for backend startup acceptance before reporting the worktree ready, and shall report a failed startup instead of releasing ownership of the staged agent prompt.

**AGENT-5.24** If a worktree becomes stale while its terminal startup is pending, then the application shall preserve the stale state and report failed creation instead of promoting it to running.

**AGENT-5.25** When graftty worktree remove targets a pinned linked worktree, the application shall require --pinned independently of --force, validate pin state in the running app before removal, reject the main checkout, and verify pinned-removal protocol support before sending a removal request.

**AGENT-5.26** When a terminal reattaches to a confirmed existing zmx daemon, the application shall acknowledge retained attachment without requiring a new shell-startup receipt or replaying the initial command. If an existing daemon has a pending launch command without an acceptance receipt, then the application shall allow up to five seconds for a shared launch receipt, then report an actionable conflict and preserve the daemon if acceptance remains unconfirmed.

**AGENT-5.27** If a terminal startup waiter is cancelled or backend acceptance times out, then the application shall return failed readiness within the startup bound without terminating the daemon or replaying the launch command.

**AGENT-5.28** When launch reconciliation confirms a live zmx daemon for every leaf of a closed worktree's nonempty retained layout, the application shall restore that worktree to running with its layout and session identities intact, and suppress replay of its agent or default command. If the daemon query fails, any mapping or daemon is absent, or the worktree is stale or in flight, then the application shall preserve its state.

**AGENT-5.29** When worktree rows or repositories move while terminal startup is pending, the application shall finalize only the requested worktree, preserve sibling states and pane mappings, and normalize focus on successful creation.

**AGENT-5.30** When a worktree removal status poll has a transient transport failure, the CLI shall retry only status reads with the accepted operation ID and report success when removal completes.

**AGENT-5.31** While removal status polling encounters retriable failures, the CLI shall retain the original absolute deadline and, on timeout, name the accepted operation ID and state that removal may still finish.

**AGENT-5.32** If a removal status poll has a permanent transport failure, a rejected operation, or an unexpected response type, then the CLI shall fail without retrying or reporting success.

**AGENT-5.33** When the application creates a worktree and launches Antigravity in it, the application shall grant workspace trust to the exact new checkout for that launch only.

**AGENT-5.34** When `graftty worktree add` or `graftty agent add` specifies a local `--project`, the CLI shall select a unique tracked Git project by exact name or repository path without requiring a tracked caller and shall resolve explicit Git bases in the selected project's main checkout. If the project is unknown, ambiguous, or lacks a Git repository, then the CLI shall report the error before requesting creation.

**AGENT-5.35** When agent add, pane add --agent, or worktree add launches an agent with --model, the CLI shall send the exact model to a capable host and reject a model on a shell launch.

**AGENT-5.36** When launching Codex, Claude, or Antigravity, the application shall pass an explicit model as one literal option value for that launch and omit the option by default.

**AGENT-5.37** When a paired client selects a model for a new or existing worktree, the application shall use a distinct request type so older hosts cannot discard the selection.

**AGENT-5.38** When a client requests model suggestions, the execution host shall cache discovered IDs separately for each provider, share concurrent probes and return an empty list if discovery fails or times out.

**AGENT-5.39** When starting an agent from Add Worktree or New Agent on Mac, iPhone, or iPad, the application shall offer Provider default, custom IDs and the selected host’s available models, and clear the model on a provider change.

**AGENT-5.40** When suggesting a model in a new launch, the application shall keep the last UI choice separate for each provider and apply it only on explicit selection.

**AGENT-5.41** When a delegation specifies implementation, review, research, or lightweight, the host shall resolve model and effort independently for that provider and role, giving explicit choices including provider defaults precedence.

**AGENT-5.42** If the requested effort is unsupported by the provider, then the host shall reject the launch and identify the supported levels.

**AGENT-5.43** When two agents share a worktree, the host shall retain each agent’s requested model and effort independently, publish the requested model to viewers and reuse that selection on a failed launch retry.

**AGENT-5.44** When a remote worktree request matches the caller's Git origin and the connected host has no checkout of it, the application shall set up the project on that host, then create the worktree in the prepared checkout, answering polls of the operation as pending meanwhile and requesting approval once.

**AGENT-5.45** If automatic remote project setup fails, then the application shall report the reason to the CLI and create no worktree, and a launch sent again with that operation ID shall start over.

**AGENT-5.46** While one automatic project setup runs on a host, the application shall hold later setups for that host and later launches of that project until it ends, so parallel launches of a new project share one configured checkout.

**AGENT-5.47** When agent_add names a remote host over MCP, the application shall request a worktree and agent on that host for the caller's project, resend the same operation while the host prepares, and return the operation as pending if preparation outlasts the call.

**AGENT-5.48** If configuring a new remote checkout fails after the host registers it, then the application shall repeat setup on the project's next launch instead of starting an agent in the unconfigured checkout.

**AGENT-5.49** If the host has no default agent for the launch that set up its project, then the application shall repeat setup on the project's next launch, so that an agent named there is installed before it starts.

### AGENT-6.x

**AGENT-6.1** When Graftty sends a prototype message to a Claude peer socket, the application shall write one newline-delimited protocol-v1 user envelope with a UUID message ID, next-turn priority, a native cross-session message frame, and any supplied local reply socket as the sender address.

**AGENT-6.2** When Graftty observes a top-level Claude or Codex session, the application shall expose a stable canonical agent ID shaped as `<runtime>-<12 lowercase hex characters>` and an address shaped as `<canonical-worktree-path>#<agent-id>`; provider and worktree display names shall not participate in routing identity.

**AGENT-6.3** While multiple top-level agents are live in one worktree, the application shall route the unsuffixed worktree address to the earliest reachable agent across runtimes, route a canonical suffixed address only to that exact agent, exclude native subagents, and reject an explicit stale or unknown address without enqueuing or falling back.

**AGENT-6.4** When `graftty team list` describes a worktree with observed agents, the application shall expose repository-to-worktree-to-agent-to-pane hierarchy in its stable JSON model, including canonical address, runtime, reachability, optional native display label, and optional pane session.

**AGENT-6.5** When a Claude SessionStart hook identifies a live protocol-v1 top-level registry record for its session in Claude's configured state directory, the application shall register that native session with its canonical agent ID, process identity, messaging socket, provider display label, worktree, and pane; malformed, stale, unsupported, mismatched, and subagent records shall not become routable agents.

**AGENT-6.6** When inbox rows are deliverable to a reachable protocol-v1 Claude agent, the application shall send the leading same-sender run of all rows deliverable to that agent through Claude's native peer socket, preserve skipped rows for other targets as pending gaps, and update shared delivery state only after the socket accepts the full frame, except that a lone row exceeding the frame cap shall be skipped; on discovery or transport failure, the row shall remain unread for wrapper fallback or retry.

**AGENT-6.7** When Graftty has a hook-bound Codex thread ID, the application shall read only that exact thread immediately before delivery, inject a provenance-tagged peer message into its idle or active turn, and never select another thread that shares the worktree cwd.

**AGENT-6.8** When a wrapped Codex SessionStart hook reports its native `session_id`, the application shall bind that exact thread ID to the wrapper's agent presence and app-server socket and derive the canonical agent ID from it, while preserving process identity and pane ownership.

**AGENT-6.9** When a SessionStart hook fires, with or without the legacy `--skill-managed` flag, the application shall render no team primer of its own, leaving team guidance to the provider plugin's Graftty skills, while still delivering any queued exact-agent messages as separate transient context.

**AGENT-6.10** When the user prepares native agent integration, the application shall materialize validated Codex and Claude marketplace snapshots containing separate Graftty Attention and team skills plus lifecycle hooks that use the bundled CLI and honor the hook opt-out, then present provider-native install and update commands without silently changing provider trust configuration.

**AGENT-6.11** When Graftty installs its agent hook assets, the application shall never write a Claude launch wrapper, shall remove a previously generated Claude wrapper that carries Graftty's wrapper marker while preserving any unmarked file at that path, leave Claude lifecycle hooks and team instructions to the installed provider plugin, and retain only Codex's app-server/remote transport wrapper.

**AGENT-6.13** When one worktree has pending exact-agent rows for different runtimes, the application shall retry all available native delivery transports while shared delivery state changes so each provider can consume its rows without waiting for another provider or the presence ticker.

**AGENT-6.14** If the user accepts the provider-plugin installation offer after preparation, then the application shall execute every provider-native marketplace and plugin installation step in displayed order, continue with the other provider after an individual failure, and report partial or complete success without requiring shell evaluation.

**AGENT-6.15** When Graftty finds Codex or Claude on the Mac and no earlier offer or installation covered its plugin, the application shall offer once, with explicit consent, to install the plugins of only the agents it found, and shall not ask while it finds neither; a complete installation shall record the installed integration revision, and an incomplete installation shall record nothing so the offer and the Settings warning persist.

**AGENT-6.16** While a provider sandbox denies a `graftty team` command access to a live Graftty control socket with `EPERM` or `errno 1`, the installed team skill shall instruct the agent to verify the socket and owner read-only, retry the same command with narrowly scoped elevated permission, and avoid deleting or recreating the socket or restarting Graftty as a first response.

**AGENT-6.17** When an agent sends a team message to `<canonical-worktree-path>#<agent-id>`, the application shall bind the inbox row to that exact reachable recipient, accept an XML-escaped envelope address unchanged as a reply target, persist the caller's canonical agent identity when available, and render every delivered row as one `<graftty-peer-message agent="<canonical-sender-address>" fallback-agent="<canonical-worktree-path>#<runtime>" id="<inbox-message-id>">` element when the sender runtime is known, adding `member="<canonical-worktree-path>"` when the sender address names an exact agent, marked `priority="urgent"` for urgent rows and with any peer-authored open or close of that element neutralized, without a trust preamble.

**AGENT-6.18** When the application delivers inbox rows through Claude's native peer socket, it shall identify the sender as `<team>/<worktree-member>#<agent-id>` for agent-authored rows (omitting the `#` suffix when no agent ID was persisted), as the originating SCM's display name for system rows with a persisted source, and as `Graftty team` for other system rows.

**AGENT-6.19** When pending deliverable rows are sent through Claude's native peer socket, the application shall send only the leading run of rows sharing one derived display name and canonical sender endpoint per frame, wrap every row in the provenance envelope for its agent, forge, or Graftty-system origin, join the envelopes with a blank line, and leave later runs for subsequent frames.

**AGENT-6.20** When the dispatcher writes a routable-event system row that carries a provider attribute, the application shall persist that provider on the inbox row as its source.

**AGENT-6.21** When Graftty materializes a provider team skill, the skill shall explain the durable hierarchical `.graftty/**/GRAFTTY.md` instruction system's repository and worktree scopes, its `## Private` sharing boundary, next-session delivery, and the authorization required before editing an instruction file.

**AGENT-6.23** If a Codex hook reports a thread ID that differs from a stored non-empty thread binding, then the application shall rebind the presence and app-server records only for a session-start invocation, or for a user-prompt-submit invocation from a conversation that the same process already started; any other invocation shall return the stored binding unchanged.

**AGENT-6.24** When a sender addresses `<canonical-worktree-path>#<runtime>`, the application shall durably queue the row for that provider without requiring a currently reachable agent or binding the row to one exact session, allow other runtimes to consume later deliverable rows without discarding or blocking on it, and permit only an agent of the addressed runtime to consume the targeted row.

**AGENT-6.25** When a Claude SessionStart hook binds a new session identity to the same live process and peer socket as an older identity in one worktree, the application shall atomically replace the superseded presence row across concurrent hook processes; if a later non-SessionStart hook reports the superseded identity, then the application shall preserve the new binding rather than resurrect the old agent.

**AGENT-6.26** When Graftty materializes a provider team skill, the skill shall limit delegation to user requests, permit reuse for an active assignment or established role, direct unrelated new tasks to fresh agents after a PR merges unless the user requests reuse, limit peer messages to necessary active-task coordination, distinguish delegation from creating a worktree alone, and require child reachability before the parent relinquishes the delegated scope.

**AGENT-6.27** When Graftty delivers an inbox row, the application shall use a `<graftty-peer-message>` envelope only for agent-authored rows, a `<graftty-forge-message provider="<provider>">` envelope for forge-originated system rows, and a `<graftty-system-message>` envelope for other system rows; every envelope shall preserve urgent priority and neutralize body text that could forge a sibling Graftty message envelope.

**AGENT-6.28** When Graftty installs provider hooks, the application shall subscribe to blocking question or plan-review tool starts for both providers and Claude permission requests, while Codex pre-review permission events and Stop shall not be treated as needs-input signals.

**AGENT-6.29** When bundled provider skills or manifests use symbolic links, the application shall materialize their contents as regular files so each prepared plugin remains usable without the source bundle or sibling provider.

**AGENT-6.30** When a new Graftty build launches with a previously completed provider installation, the application shall refresh the bundled provider plugins of the agents installed on the Mac in the background without another installation prompt, record the build only after complete success, and retry incomplete updates on a later launch.

**AGENT-6.31** When a released Graftty build prepares provider plugins, the application shall use its normalized build version in both plugin manifests so provider caches refresh even when the source plugin version is unchanged.

**AGENT-6.32** When Graftty automatically refreshes provider plugins, the application shall query provider-native installation state, update only installed and enabled user plugins, preserve removals and disabled plugins, and treat inventory failures as retryable errors while continuing with the other provider.

**AGENT-6.33** When an agent session starts, the application shall instruct the agent to load Graftty skills for sparse context updates, coordination and durable roles, and native previews of requested or completed review artifacts, and require a task-specific emoji on initialization independently of cached skill instructions.

**AGENT-6.34** When Graftty prepares provider plugins, the application shall bundle a `graftty-open` skill for both providers that routes finished review artifacts through graftty preview and documents which device opens links and files, what localhost means, the viewer's choice of the host, and delivery limits.

**AGENT-6.35** When the user installs the renamed Graftty plugin manually, the application shall remove installed legacy plugins only after verifying that the new installation is enabled, and verify that the legacy registration is gone.

**AGENT-6.36** When Graftty installs provider skills, the recap skill shall explain its private file handoff and the team skill shall direct Codex agents in a restricted sandbox to request narrowly scoped permission before their first main control-socket command and retain that choice for subsequent commands without changing provider policy.

**AGENT-6.37** When Graftty's plugin integration changes within a development build whose version string stays the same, the application shall refresh previously installed plugins and record the new integration revision after success.

**AGENT-6.38** When Graftty installs the recap skill, the application shall ask agents to lead with the stable problem being solved and why it matters, followed by verified progress, next steps, retained decisions, optional history entries describing what changed and why without repeating current state, and task-related emoji choices, with a user question only when input is needed.

**AGENT-6.39** When a native agent exposes its messaging socket through a symbolic link, the application shall treat the link as reachable only while it resolves to a socket.

**AGENT-6.40** When a development build's bundled plugin content changes without a new app build number, the application shall give the plugin a distinct cache version.

**AGENT-6.41** When bundled plugin content changes in a development build, the application shall use its content version as the automatic-refresh checkpoint.

**AGENT-6.42** When migrating an enabled legacy Graftty Team plugin, the application shall verify that the renamed plugin is enabled before removing the legacy plugin, verify removal, and report incomplete migration as a retryable failure.

**AGENT-6.43** When Graftty installs the recap skill, the application shall instruct agents not to mention the Attention report in their response to the user unless the report command fails.

**AGENT-6.44** When an agent session starts, the application shall instruct the agent to keep one implementer per worktree by never creating a worktree itself, including through git, provider worktree tools, or other skills, to delegate new-worktree work with graftty agent add, and to add a reviewer or pair to an existing worktree with graftty agent add and its existing-worktree option for an agent that does not edit files unless the implementer hands off.

**AGENT-6.45** When Graftty installs the team skill, the application shall state that each worktree has exactly one implementer, forbid creating worktrees through git, provider worktree tools, worktree-isolated subagents, or other skills, direct agents to delegate with graftty agent add, and document its existing-worktree option for adding a non-editing reviewer or pair to an existing worktree, addressed by exact agent ID, or by runtime suffix only when no other agent of that runtime shares the worktree.

**AGENT-6.46** While the current Codex and Claude provider plugin integration is not installed, the Agents Settings pane shall warn that agents will not be connected to Graftty until the plugins are installed and offer the install action; once the current integration is installed, the warning shall disappear.

**AGENT-6.47** When a Claude session launched by an older Graftty invokes the removed `graftty team watch-inbox <runtime>` Stop hook, the CLI shall accept its arguments, drain the hook payload from standard input, and exit successfully without output or inbox work, and shall hide the command from help.

**AGENT-6.48** When an older Graftty session invokes `graftty team hook` without `--skill-managed`, the CLI shall handle it exactly as a provider-plugin hook, and shall keep accepting the `--skill-managed` flag as a hidden no-op.

**AGENT-6.49** If Graftty is unreachable, busy, or reports an error inside a Graftty terminal, then the CLI shall emit skill guidance for SessionStart and a recap reminder for UserPromptSubmit; outside a Graftty terminal and for other events it shall emit an empty hook result.

**AGENT-6.50** When Graftty prepares provider plugins, the application shall bundle a `graftty-preview` skill for both providers that directs agents to resolve Markdown image references, include Markdown image embeds in responses, show files with graftty preview in a native tray and create self-contained HTML when a visual explains something better, forbid imgcat, kitten icat, direct tty writes, and terminal queries, and report failures or missing previews without claiming delivery before falling back to graftty open.

**AGENT-6.51** If Codex retains an enabled legacy Graftty Team registration that its native plugin inventory omits, then the application shall migrate that registration, preserve an explicitly disabled replacement, and verify that native removal clears the legacy registration.

**AGENT-6.52** If Claude retains a legacy Graftty Team registration in user settings, then the application shall verify that the replacement is enabled, remove the legacy registration even when native inventory omits it, preserve other settings and explicit opt-outs, and report incomplete cleanup as a retryable failure.

**AGENT-6.53** When a Codex session starts, the application shall instruct the agent to request narrowly scoped elevated permission before its first main control-socket command in a restricted sandbox, retain that choice for subsequent commands, and keep Attention file reports unprivileged.

**AGENT-6.54** When Graftty prepares provider plugins with linked supporting reference directories or files, the application shall materialize those resources so each cached plugin remains self-contained after the source and sibling provider are removed.

**AGENT-6.55** When Graftty packages progressive skill guidance, the application shall retain readable relative links within each independent provider plugin, with supporting procedures reachable from their skill entrypoints.

**AGENT-6.56** When Graftty materializes a provider team skill, the skill shall direct agents to use STE-inspired controlled English with direct requests, one instruction per sentence, consistent technical terms, conditions before actions, and factual results that distinguish passed, failed, pending, and not-run checks.

**AGENT-6.57** When `graftty pane add --agent` launches an agent with an initial task, the application shall save that task as a durable runtime-addressed inbox row only if no live agent of the same runtime already owns automatic delivery in the worktree and no initial task for that runtime is still pending there, so an existing implementer never receives or supersedes the added agent's task.

**AGENT-6.58** When Graftty renders the Codex launch wrapper from its bundled shell template, the application shall substitute every placeholder in one pass, never expand placeholder text inside a substituted value, and fail when the template and the supplied values disagree.

**AGENT-6.59** When the managed Codex wrapper launches the interactive Codex TUI, the application shall pass --no-alt-screen so the TUI runs inline and its transcript reaches terminal scrollback, and if the user already passed --no-alt-screen before any -- separator, then the application shall not pass it a second time.

**AGENT-6.60** When Graftty spawns an interactive terminal shell for Mac or GrafttyMobile, the application shall set CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1 in that shell's environment, replacing any inherited value, so Claude Code started in the pane renders inline and its transcript reaches terminal scrollback.

**AGENT-6.61** When Graftty installs provider Stop hooks, the application shall use executable command handlers for Codex and Claude so recap delivery is neither skipped as an unsupported prompt handler nor delegated to a tool-less evaluator.

**AGENT-6.62** If the Claude Stop hook cannot read a native registry row for its session while the previously registered presence record still names a live process and an existing messaging socket, then the CLI shall keep that record instead of retiring the pane's identity.

**AGENT-6.63** If a Claude registry row holds a complete JSON object followed by stale bytes from an earlier, longer rewrite, then the application shall read the leading object as that session's row, while a row whose object never completes shall remain unreadable.

**AGENT-6.64** When an agent launch resolves its provider, the application shall prefer an explicit provider over the host's default agent and require a choice if neither exists.

**AGENT-6.65** When migrating a legacy default command, the application shall recognize a bare Claude or Codex command, retain the original command, and require an explicit choice for commands with custom arguments or shell syntax.

**AGENT-6.66** When an agent explicitly finishes an assignment, the application shall retain its result and completion identity until cleanup succeeds, including across persistence and repeated finish requests.

**AGENT-6.67** When a completed agent resumes, the application shall reject completion and cleanup requests for its earlier assignment while preserving the earlier result.

**AGENT-6.68** While an agent is running or waiting for input, the application shall require explicit assignment completion before parent cleanup.

**AGENT-6.69** When a child finishes, the application shall durably notify its exact parent once and retain the cleanup obligation independently of inbox delivery.

**AGENT-6.70** When an agent requests completion for a different terminal session, the application shall reject it without changing the target assignment.

**AGENT-6.71** When adding an agent to an explicit worktree, the application shall record the parent and launch identity before creating its terminal and shall reject an unknown worktree without creating another.

**AGENT-6.72** When invoking agent add, the CLI shall accept an optional existing worktree and provider, preserve the prompt, and reject conflicting prompt sources or an unsupported provider.

**AGENT-6.73** When invoking agent close, the CLI shall require the completion identity so cleanup cannot target a newer assignment by accident.

**AGENT-6.74** When parent cleanup succeeds, the application shall close only the completed child's bound session, retain its result, and make repeated cleanup harmless.

**AGENT-6.75** If agent teardown fails, then the application shall retain the live session and cleanup obligation for a later retry.

**AGENT-6.76** When a native subagent starts inside a managed terminal, the application shall preserve the top-level agent identity and assignment.

**AGENT-6.77** When a parent resumes in its bound terminal with a new native session identity, the application shall preserve its managed identity and restore its children's cleanup obligations to that session.

**AGENT-6.78** If a terminal driver accepts agent teardown but the session remains alive, then the application shall preserve its pane mapping and cleanup obligation.

**AGENT-6.79** While an agent cleanup is in flight, the application shall reject overlapping cleanup effects and preserve the first operation's final state.

**AGENT-6.80** If worktree creation fails after accepting an agent launch, then the application shall retain the failed agent identity and launch diagnostics in the caller's project.

**AGENT-6.81** When concurrent agent-add requests reuse a launch operation ID, the application shall return the same persisted agent identity to every caller.

**AGENT-6.82** When a managed terminal changes directory into another registered worktree, the application shall preserve its owning worktree, session binding, and assignment.

**AGENT-6.83** When listing managed agents, the application shall return bounded summaries without discarding stored results, prompts, or transcripts.

**AGENT-6.84** If one completion inbox is unavailable, then the application shall still allow lifecycle inspection and cleanup of other agents.

**AGENT-6.85** When a parent recovers with an already-persisted native identity, the application shall repair children that still reference its previous native identity.

**AGENT-6.86** When an unfinished provider exits, the application shall retain an interrupted outcome without claiming successful completion and require parent acknowledgment only for CLI-added additional agents in existing worktrees.

**AGENT-6.87** When a provider exits after explicitly finishing, the application shall preserve the completed result and reject resume of the exited process.

**AGENT-6.88** When requesting an agent by exact ID, the application shall provide bounded detail chunks from one immutable snapshot even when the record changes between requests.

**AGENT-6.89** While publishing worktree snapshots, the application shall bound current and previous agent result previews while preserving full stored history.

**AGENT-6.90** When a CLI-added additional agent in an existing worktree ends through ordinary pane controls, the application shall preserve an interrupted result until its parent explicitly acknowledges it.

**AGENT-6.91** When a parent has begun cleanup, the application shall reject new children before reserving or launching them.

**AGENT-6.92** If a parent endpoint changes while completion delivery is suspended, then the application shall not apply the old destination's delivery receipt to the new destination.

**AGENT-6.93** When host delivery maintenance runs after restart, the application shall deliver saved pending outcomes without requiring another lifecycle command and continue past a failing outbox item.

**AGENT-6.94** When a provider sends its first session hook during headless startup, the application shall already expose its exact reserved session binding.

**AGENT-6.95** If reserved headless startup fails and rollback cannot end the session, then the application shall retain its exact binding and a failed outcome for parent cleanup.

**AGENT-6.96** When an agent command runs after changing directory, the CLI shall resolve its owning terminal session before its current directory and retain explicit cross-project pane launch compatibility.

**AGENT-6.97** When invoking agent show with an exact managed ID, the CLI shall display a bounded summary by default and retain full detail output through --retained or --json.

**AGENT-6.98** When a managed provider is missing or exits, the launch observer shall report its actual exit code and exact reserved identities from the provider's launch environment.

**AGENT-6.99** When a managed task uses the advertised maximum prompt budget, the application shall preserve the whole task and carry lifecycle identity separately without rejecting the staged launch.

**AGENT-6.100** When a reserved managed session is absent after host restart, the application shall retain an interrupted outcome instead of silently relaunching an ordinary shell as that agent.

**AGENT-6.101** When a provider exits after assignment resume, the application shall apply the exact launch-session exit to its current assignment while preserving the earlier completed result.

**AGENT-6.102** When Mac pane controls close a managed terminal, the application shall claim asynchronous teardown before removing its view and preserve a retryable interrupted outcome if teardown fails.

**AGENT-6.103** If a delayed provider exit predates a replacement native session, then the application shall preserve the replacement's running assignment.

**AGENT-6.104** When paginating managed agents, the application shall bound each summary page and return a continuation offset without dropping retained records.

**AGENT-6.105** While a child launch resolves its Git base, the application shall retain its reservation and prevent parent cleanup from orphaning that pending child.

**AGENT-6.106** When publishing agent state, the application shall distinguish provider observation and interrupted outcomes from assignment waiting and viewer disconnection while decoding older metadata.

**AGENT-6.107** While a headless host is shutting down, the application shall reject managed launches in existing worktrees and retain the failed outcome without starting another session.

**AGENT-6.108** When a native provider identity is reused in a new live managed session, the application shall bind new children to the live managed parent rather than its closed historical record.

**AGENT-6.109** When a managed transcript is archived, the application shall durably retain its complete UTF-8 contents outside AppState and retrieve it through bounded exact-ID detail chunks.

**AGENT-6.110** If transcript archival fails, the application shall preserve the inline transcript for retry without publishing a missing archive reference.

**AGENT-6.111** When the user opens a large archived transcript, the application shall load a bounded UTF-8 preview and identify how to retrieve the complete retained text.

**AGENT-6.112** When an ordinary headless pane close targets a managed agent, the application shall preserve its transcript and interrupted outcome and reject teardown while its children require acknowledgment.

**AGENT-6.113** When migrating multiple legacy transcripts, the application shall persist their archive references together without repeatedly serializing the remaining inline history.

**AGENT-6.114** When reconstructing agent details, the CLI shall reject changed or missing snapshot identities, mismatched managed IDs, and noncontiguous chunks instead of combining revisions.

**AGENT-6.115** While draining provider exits, the application shall use the owning host's event directory and retain unknown-agent events and events whose state persistence failed.

**AGENT-6.116** If ordinary managed teardown fails, the application shall preserve the prior process observation and exact session binding together with a retryable interrupted outcome and failure diagnostic.

**AGENT-6.117** If a managed parent closes while a new worktree resolves its base, the application shall reject the child before reserving its destination or starting its launch.

**AGENT-6.118** When a UI-launched provider exits with graftty absent from its shell PATH, the application shall durably observe its exit without requiring a CLI helper lookup.

**AGENT-6.119** When process observation suspends during another session's cleanup, the application shall preserve assignment updates received during that suspension before saving later process observations.

**AGENT-6.120** While an agent provider icon is displayed, the application shall render the bundled Claude or Codex mark with visible template tint.

**AGENT-6.121** When an already-running top-level provider sends a hook without a recorded agent identity, or from a session that replaced the recorded one while Graftty was closed, the application shall recover its provider identity in the existing session without adopting native subagents.

**AGENT-6.122** If recovering an existing agent identity fails to persist, then the application shall continue processing its activity hook and retry identity recovery on a later hook.

**AGENT-6.123** When a provider mark appears in a native Mac menu, the application shall use a 16-point template image so menu rows keep their standard size and tint.

**AGENT-6.124** When a user resumes a cleaned-up agent, the application shall reserve a new assignment and terminal binding for its exact saved provider conversation while retaining its tab identity and prior results.

**AGENT-6.125** When a managed terminal closes, the application shall retain its tab group, selection, and conversation slot independently of the live pane inventory.

**AGENT-6.126** When a provider session starts, the application shall retain its exact conversation ID separately from its Graftty routing identity for later resume.

**AGENT-6.127** When invoking agent add, the CLI shall launch in the background by default and accept --select-tab to explicitly select the new agent.

**AGENT-6.128** When adding an agent to an existing worktree, the application shall preserve the current pane selection unless the request explicitly selects the new tab.

**AGENT-6.129** When a headless host launches a background agent, the application shall start its provider without changing the selected worktree, focused pane, or selected tab; an explicit tab selection shall focus the new agent.

**AGENT-6.130** When a selected agent has retained result content, the application shall render that content inside its pane while keeping the tab header mounted.

**AGENT-6.131** When a cleaned-up conversation restarts, the application shall accept exits only from the new provider launch and retain the previous assignment result.

**AGENT-6.132** If the host stops after reserving a conversation restart but before binding its terminal, then the application shall recover its completed record and allow another resume attempt.

**AGENT-6.133** When a completed tab is selected and dismissed, the application shall preserve every live terminal and the durable completion record while targeting the visible tab for commands.

**AGENT-6.134** When cleanup captures a transcript for the selected finished tab, the application shall refresh its result pane without requiring the user to switch tabs.

**AGENT-6.135** When a conversation restarts, the application shall retain the previous assignment's transcript archive in history without displaying it as the new assignment's transcript.

**AGENT-6.136** When a saved Claude or Codex conversation restarts, the launcher shall pass its exact conversation ID as one argument, publish the new assignment environment, omit synthetic user prompts and bounded finish instructions, and report exits for that new launch.

**AGENT-6.137** When a remote agent terminal is cleaned up, the application shall retain its selected tab and render its completed content without adding a dead session to the host inventory.

**AGENT-6.138** When a paired viewer reads or resumes a retained agent conversation, the application shall round-trip its exact worktree and agent identities over the authenticated worktree-management channel.

**AGENT-6.139** When a paired viewer requests a saved conversation, the host shall return bounded content for the exact worktree and reject an agent addressed through a different worktree.

**AGENT-6.140** When iPad restores a selected completed tab, the application shall preserve it across host snapshots and app restart without selecting another live agent.

**AGENT-6.141** If closing a conversation for resume fails after transcript capture, then the application shall retain the captured archive and the current terminal binding for retry.

**AGENT-6.142** When a completed tab is dismissed before its terminal is cleaned up, the application shall preserve that dismissal across inventory updates and allow explicit reopening.

**AGENT-6.143** When a newer completed-tab read overtakes an earlier read, the application shall display only the newest archive and keep any resume operation independently guarded.

**AGENT-6.144** When a user changes completed tabs while a read is pending, the application shall clear the previous tab's content and ignore its late response.

**AGENT-6.145** When a mobile conversation restarts with the same terminal name, the application shall discard the retained previous-assignment client before attaching even if its process-end event has not arrived.

**AGENT-6.146** When Graftty installs the recap skill, the application shall ask agents to send their first Attention report as soon as they understand the task, before starting long work, and to report missing or stale context, their own edits and assignment completion while allowing silent conversation.

**AGENT-6.147** While an agent is the primary agent of a worktree, the application shall keep it available for ongoing work and reserve task-completion instructions and parent cleanup obligations for CLI-added additional agents in existing worktrees.

**AGENT-6.148** When a paired viewer adds an agent, the application shall round-trip the worktree identity, optional provider, and stable launch operation ID independently of any existing pane.

**AGENT-6.149** When a paired viewer adds an agent to a worktree with no panes, the application shall launch the requested provider without changing host selection and reuse that launch when the operation is retried.

**AGENT-6.150** When a managed agent starts in a worktree with no panes, the application shall use its reserved pane and session as the first pane without creating a shell first or changing the selected worktree.

**AGENT-6.151** While a selected worktree has no tabs, the application shall offer an enabled New agent control with a minimum 44-point touch target on iPhone and iPad.

**AGENT-6.152** If a managed agent's terminal backend fails to start, then the application shall reject the launch and remove its unusable pane instead of reporting an attachable session.

**AGENT-6.153** When an iPhone agent launch reply arrives before its inventory snapshot, the application shall retain the new session selection until the snapshot arrives and discard it if the user leaves the originating route.

**AGENT-6.154** When an agent is launched, the application shall enable bounded finish instructions and parent cleanup only for CLI-added additional agents in an existing worktree, preserving ongoing, UI, observed, and unknown-origin sessions.

**AGENT-6.155** When a mobile client creates a pane and a provider starts there, the host shall treat the observed additional session as ongoing without bounded finish instructions or parent cleanup eligibility.

**AGENT-6.156** While an iPhone agent launch awaits the host's response, the application shall keep existing-agent selection and Terminal available in the agent dropdown and disable additional launches.

**AGENT-6.157** When a host starts after a shutdown ended an ongoing agent's provider, the application shall restart that agent's saved conversation without user action, leaving bounded assignments and closed tabs unchanged.

**AGENT-6.158** If a host is draining when it starts, then the application shall leave conversations ended by a shutdown interrupted rather than restart them.

**AGENT-6.159** When a provider exit recorded before the host started is applied, the application shall mark that ongoing conversation for restart, and shall leave an exit recorded while the host was running interrupted.

**AGENT-6.160** When a user retries an agent launch that failed before its provider started, the application shall start that agent again in its worktree with its original task under a new assignment.

**AGENT-6.161** If an ongoing agent's terminal ends without an exit report after the host observed it running, then the application shall leave that conversation interrupted rather than restart it.

**AGENT-6.162** If a failed launch's worktree was never created, then the application shall refuse to retry that agent rather than start it in the worktree that retains its record.

**AGENT-6.163** When a failed launch whose terminal is still open is retried, the application shall end that terminal before starting the agent again.

**AGENT-6.164** When a failed launch is retried, the application shall select the new agent tab only if the request asks for it.

**AGENT-6.165** When Graftty spawns an interactive terminal shell for Mac or GrafttyMobile, the application shall set CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1 in that shell's environment, replacing any inherited value, so Claude Code saves its session for later resume.

**AGENT-6.166** When a user launches an Antigravity agent, the application shall start agy interactively with the exact initial task, and when reopening that conversation, it shall pass the saved conversation ID without resubmitting the task.

**AGENT-6.167** When Antigravity sends a lifecycle hook, the application shall use its conversation ID, treat the first model invocation (or the first hook observed for an unregistered process) as a turn start, keep later invocations reporting busy activity without re-injecting turn-start context, survive binary replacement by matching process name, and keep the worktree busy until Antigravity reports that its background work has finished.

**AGENT-6.168** When Graftty returns context to Antigravity, the application shall use Antigravity's native hook output and allow Stop to complete without asking Antigravity to start another turn.

**AGENT-6.169** If a resumed Antigravity conversation omits its session-start hook, then the application shall bind the saved conversation to its managed agent when the first turn begins.

**AGENT-6.170** When Graftty automatically installs or refreshes the Antigravity plugin, the application shall query `agy plugin list --json`, install the bundled plugin with the current build version and materialized hooks and skills when missing or enabled, preserve an explicitly disabled plugin, skip silently when `agy` is not found, and report inventory or installation failures as retryable errors.

**AGENT-6.171** When Graftty launches, the application shall automatically install or refresh the Antigravity plugin once per build checkpoint without requiring prior Codex or Claude plugin installation, preserve opt-outs, and leave the checkpoint unset when `agy` is missing or installation fails so future launches retry.

**AGENT-6.172** When Graftty inspects provider plugin status, the application shall query each provider's native inventory and report installed, disabled, notInstalled, cliNotFound, or error independently per provider, and shall support installing a single provider without affecting other providers.

**AGENT-6.173** When live provider plugin statuses are inspected in Agents Settings, the application shall treat the integration as installed once at least one Codex or Claude provider is installed and no available Codex or Claude provider remains uninstalled or errored, and shall select only available providers for bulk installation.

**AGENT-6.174** When inbox rows are deliverable to a reachable Antigravity agent whose presence records a local agent server, the application shall send all of those rows as one message to that agent's conversation through the server and update shared delivery state only after the server accepts the message; if the server credential is unavailable or the server rejects the message, then the rows shall remain unread for hook delivery or retry.

**AGENT-6.175** When an Antigravity hook registers a session launched with a Graftty server credential, the application shall record the provider process's listening local port that accepts that credential for the session's conversation using the wrapper's private PID-keyed credential file. If the credential or the matching loopback listener is unavailable, then the application shall record no local agent server.

**AGENT-6.176** When `agy` is launched from a Graftty terminal, the wrapper shall start the real `agy` outside the wrapper directory with the caller's arguments and store its server credential in a 0600 file keyed by the provider PID before exec. The wrapper shall mint a new credential for each launch unless the caller supplied one.

**AGENT-6.177** While rows remain unread for a worktree whose Antigravity presence records a local agent server, the application shall retry native delivery on every presence refresh, so rows that arrived before a hook recorded the server or whose send failed are delivered without waiting for another message.

**AGENT-6.178** When an installation started from Agents Settings completes, the application shall advance the Codex and Claude automatic-refresh build checkpoint only if that installation installed every enabled Codex and Claude plugin, and shall advance the Antigravity build checkpoint only if it installed the Antigravity plugin, so that a plugin it did not install is still refreshed on the next launch.

**AGENT-6.179** When Antigravity starts a turn that no new user input began, such as a turn woken by a delivered team message, the application shall treat it as a turn start without recording the previous user prompt again.

**AGENT-6.180** When the running agent advertises a new command list, the application shall replace the slash menu in that tab's Chat view with the advertised names, descriptions, and argument hints.

**AGENT-6.181** When the user chooses a slash command in the graphical composer, the application shall insert its invocation into the editable draft and wait for the user to send it.

**AGENT-6.182** When the user sends a slash command from an agent tab's Chat view on Mac or GrafttyMobile, the application shall deliver the draft's exact command text and arguments to that tab's bound session.

**AGENT-6.183** When a user switches a supported running agent tab between Chat and Terminal on Mac or GrafttyMobile, the application shall keep the same tab, terminal session, provider process, assignment, and conversation in both directions.

**AGENT-6.184** When a user switches views during a turn, the application shall continue displaying that turn in the selected view and show each submitted message exactly once.

**AGENT-6.185** When a user switches views with a provider request pending, the application shall preserve the request for an explicit answer and remove its action from Chat once the provider resolves it.

**AGENT-6.186** When a user switches views with unsent input, the application shall preserve each view's draft in its original input field without submitting it.

**AGENT-6.187** When a paired viewer selects Chat or Terminal, the application shall change only that viewer's presentation and preserve the terminal's display ownership.

**AGENT-6.188** When the user chooses a command from the command list of an agent tab's Chat view, the application shall insert its invocation into the editable draft, close the list, and wait for the user to send it.

**AGENT-6.189** While a draft is expanded in an agent tab's Chat view, the application shall keep it expanded until the user collapses it or the whole draft is sent.

**AGENT-6.190** When invoking agent log, the CLI shall require a managed agent ID and expose the command in agent help.

**AGENT-6.191** When an exact managed Codex or Claude agent has a local JSONL transcript, the CLI shall print its absolute path, including for ended sessions with saved logs.

**AGENT-6.192** If the requested managed agent or its provider transcript is unavailable, then agent log shall exit with an error.

**AGENT-6.193** When agent show prints an agent summary, the CLI shall include commands for its bound terminal and supported provider log when available, and a command for its full retained details.

**AGENT-6.194** If a managed agent has an exact current terminal binding, then its summary shall expose the pane number used by pane show and omit it after that terminal is replaced.

**AGENT-6.195** When a first managed Codex session starts from a worktree subdirectory and saves its log in the managed Codex home, the CLI shall find the log without a CODEX_HOME override.

**AGENT-6.196** When agent Chat displays consecutive reasoning, command, tool, or file-change items from the same turn, the application shall group them into expandable work details without reordering messages, hiding notices, or combining distinct turns.

**AGENT-6.197** When agent Chat renders a completed Markdown reply, the application shall preserve paragraphs, headings, list markers, tables, quotations, fenced code, and inline links as readable blocks.

**AGENT-6.198** When the user expands work details and command output in agent Chat, the application shall reveal the retained activity and output while keeping the conversation within the pane width.

**AGENT-6.199** When a user message in agent Chat exceeds nine rendered lines, the application shall offer Show more and Show less without offering expansion for text that already fits.

**AGENT-6.200** When a viewer opens agent Chat, the application shall render the conversation with the viewer's Ghostty background and foreground and use its readable ANSI blue for links.

**AGENT-6.201** When a user row in the same conversation confirms the current uncertain submission ID, the application shall dismiss its delivery warning, clear an untouched draft, and preserve the entire draft if edited.

**AGENT-6.202** While the Work details disclosure is enabled in agent Chat, the application shall render its label with at least 4.5:1 contrast against the viewer's theme background.

**AGENT-6.203** When checking for provider exits, the host shall leave an absent lifecycle directory absent and reuse unchanged directory listings and decoded events across drains.

**AGENT-6.204** While team inbox I/O is blocked, the host shall be able to read and retire provider exit files.

**AGENT-6.205** When an authenticated viewer submits a message or answers an approval in agent Chat, the application shall admit the action without requiring or altering terminal display ownership.

**AGENT-6.206** When agent Chat summarizes a collapsed work group, the application shall describe the actual files edited, commands run, or tools invoked without inventing counts or status.

**AGENT-6.207** When an Antigravity stream frame arrives split across reads, the application shall decode it once, complete.

**AGENT-6.208** When Antigravity Chat loads a conversation, the application shall show its user, agent, and command steps as Chat rows in order.

**AGENT-6.209** While an Antigravity planner step is generating, the application shall show its text as an incomplete agent row and complete it when the step is done.

**AGENT-6.210** When an Antigravity step waits on a permission or supported question, the application shall let Chat answer it and direct other interaction kinds to the terminal.

**AGENT-6.211** When an Antigravity update carries step types or fields the application does not know, the application shall ignore them and keep the rows it knows.

**AGENT-6.212** When a viewer opens Chat on an Antigravity tab, the application shall load the conversation history and follow its live updates, keeping updates that arrive while the history loads.

**AGENT-6.213** When Chat sends a message to an idle Antigravity agent, the application shall send it once with the submission ID as its client message ID and reject a second legacy submission without a mode while the turn runs.

**AGENT-6.214** When a viewer answers an Antigravity permission request from Chat, the application shall answer the waiting step once; a request that is already settled shall not be answered.

**AGENT-6.215** When the Antigravity update stream ends, the application shall end the Chat conversation with The agent exited.

**AGENT-6.216** When a viewer opens Chat on an Antigravity tab, the application shall attach only to a live agent server serving the tab's own conversation and otherwise say why Chat is unavailable.

**AGENT-6.217** While a Chat viewer has not said it understands terminal drafts, the application shall send it no terminal draft and report a changed draft as busy.

**AGENT-6.218** When Chat reads a Claude transcript, the application shall show the user's prompts as user rows and skip meta, subagent, and bookkeeping rows, and attachments other than messages the user sent mid-turn.

**AGENT-6.219** When a Claude Bash tool call appears, the application shall show a command row that its tool result completes with the tail of the output.

**AGENT-6.220** When a Claude tool call edits a file, the application shall show a file-change row naming the file, and other tools as tool rows.

**AGENT-6.221** When a message reaches Claude through its cross-session channel, the application shall show in Chat the Graftty, forge or agent message inside it without Claude's own framing, and shall show a message from any other session as a note from that session.

**AGENT-6.222** When a Claude transcript line is written in two pieces, the application shall decode it once, after it is complete.

**AGENT-6.223** While Chat follows a Claude tab, the application shall show the session file's idle, busy, and waiting status as an idle, active, and waiting-on-request turn, and the shell status of a finished turn with background commands still running as idle.

**AGENT-6.224** When reading the Claude input box, the application shall treat faint placeholder text as empty, rejoin soft-wrapped lines, keep typed newlines, and report pasted-content tokens as opaque, a box taller than the screen as clipped, and missing boxes as unreadable.

**AGENT-6.225** When a Claude permission request is registered, the host shall release a Chat decision only to a poll carrying the same secret.

**AGENT-6.226** When the Chat permission hook runs on a host without Chat, or with hooks disabled, the hook shall exit 0 at once with no output.

**AGENT-6.227** When the terminal answers first and the hook is cancelled, the host shall drop the request.

**AGENT-6.228** When Chat opens on a Claude tab, the application shall show the transcript history and then each row Claude appends.

**AGENT-6.229** When the Claude process exits, the application shall end Chat with The agent exited; when its session file names another conversation, the application shall end Chat as switched conversations.

**AGENT-6.230** While a Claude tab waits on an ordinary tool permission its hook registered, Chat shall show it as answerable with accept and decline only; without a registration, the last unanswered tool call shall show as answerable only in the terminal.

**AGENT-6.231** While a Claude tab is idle and a viewer that mirrors drafts is open, Chat shall mirror the terminal's draft, and an unreadable or pasted-content box shall mirror as no draft.

**AGENT-6.232** When a Chat message is submitted to an idle Claude tab, the application shall clear the terminal draft with Ctrl-E, Ctrl-U, Backspace passes, paste the text, then send Return as a separate write.

**AGENT-6.233** While a Chat composer is untouched, the application shall follow the mirrored terminal draft; once the user edits it, the application shall keep the user's text and show that the terminal draft changed.

**AGENT-6.234** When a viewer opens Chat on a Claude tab, the application shall attach only when Claude's live session file and transcript for the tab's conversation exist, and otherwise report that the session is not connected.

**AGENT-6.235** When Claude's session leaves its permission dialog, or goes idle, before Chat decides, the Chat permission hook shall withdraw the request and exit with no output.

**AGENT-6.236** When Claude requests a plan review or supplies malformed questions, the Chat permission hook shall leave the prompt to the terminal.

**AGENT-6.237** When the user runs a slash command or shell-mode command in a Claude terminal, Chat shall show it as a notice and skip its output rows.

**AGENT-6.238** If the terminal's input box holds anything but the pasted Chat text, ignoring whitespace, emoji and invisible characters, or its visible rows are not the end of that text when the box is taller than the screen, then the application shall not press Return and shall report the send as uncertain.

**AGENT-6.239** When a pending request names the decisions it accepts, Chat shall offer only those approval buttons.

**AGENT-6.240** While an Antigravity response streams monotonically growing text, AntigravityChatSession shall emit incremental textDelta updates rather than resending the full accumulated item on every chunk.

**AGENT-6.241** When a viewer reopens AgentChat with `sinceSequence` and `binding` matching an active host session whose update ring buffer still covers `sinceSequence`, the host shall reply with only missed updates rather than re-sending the full snapshot, and shall fall back to a full snapshot when the binding differs, the sequence was evicted, or the peer is older.

**AGENT-6.242** When Graftty discovers or refreshes Codex plugin state from config.toml, the application shall parse enabled and disabled plugin switches consistently across macOS and Linux for quoted tables, dotted keys, comments, multiline strings, and LF or CRLF line endings while leaving config.toml untouched.

**AGENT-6.243** When the application reads an Antigravity server credential, it shall require a private PID-keyed file directly under the credential directory and reject links, non-regular files, and files larger than 256 bytes.

**AGENT-6.244** When an Antigravity presence record names a loopback server, the application shall send credentials only if the live recorded process owns the listener.

**AGENT-6.245** When the application connects to a registered Codex app server, it shall require a user-owned Unix socket in a directory with mode 0700 and verify that the peer has the application's effective user ID.

**AGENT-6.246** When a managed Codex session starts, the wrapper shall create a private app-server directory beneath a verified user runtime directory and remove it at normal exit.

**AGENT-6.247** When the execution shell cannot find a provider, the application shall report the missing executable and assignment exit before reading the task.

**AGENT-6.248** When a viewer chooses Restart or Close for an exited agent, the host shall act only on that failed or interrupted completion and reject duplicate or stale requests.

**AGENT-6.249** While an agent is disconnected or has explicitly finished, the application shall withhold failure recovery actions.

**AGENT-6.250** When a new worktree’s Codex process exits with status 1 before binding a conversation, the host shall retain the diagnostic and wait for an explicit restart before retrying the initial task.

**AGENT-6.251** While another agent has taken over a failed primary’s worktree, the host shall refuse to retry the failed task and preserve both sessions.

**AGENT-6.252** When Codex requests user input, Chat shall present the questions and return one complete set of answers keyed by question ID to the pending request.

**AGENT-6.253** When Claude registers AskUserQuestion, Chat shall return selected labels and written answers with the original tool input through the requesting hook only.

**AGENT-6.254** While a stopped turn asks for input, Chat shall show the Needs Attention question and shared draft only in the asking pane and defer to any live provider prompt.

**AGENT-6.255** While Chat and the Needs Attention agent card show the same provider request, they shall share choices and typed replies, require every answer before sending, and keep subsequent requests separate.

**AGENT-6.256** When a viewer answers Antigravity questions in Chat, the application shall send the selected option IDs and write-ins to the waiting step in question order.

**AGENT-6.257** When Antigravity invokes ask_question, the application shall raise Needs Attention for the conversation and clear it when the tool finishes.

**AGENT-6.258** While a Needs Attention card follows provider requests, the host shall send request changes, turn state changes and the end of the session without sending transcript rows or terminal drafts.

**AGENT-6.259** When cloud setup or launch needs Anthropic’s ant CLI, the application shall reuse a compatible installation or install and verify it through Homebrew.

**AGENT-6.260** When testing a cloud connection, the application shall use the selected Claude API or regional Claude Platform on AWS workspace without persisting keys in settings.

**AGENT-6.261** When launching a cloud agent, the application shall send only explicitly selected local excerpts and attach each selected workspace memory store with its chosen access.

**AGENT-6.262** When the selected cloud connection changes, the application shall reject stale memory selections and keep the GitHub checkout on the requested branch.

**AGENT-6.263** When a cloud session reports events, the application shall present messages and outstanding approvals once and resolve them by event ID.

**AGENT-6.264** While a cloud session is shared, the application shall offer paired Chat only for its originating worktree and withdraw it when sharing is disabled.

**AGENT-6.265** When an AWS session approaches six hours without a user event, the application shall request a reply without sending one automatically.

**AGENT-6.266** When the user selects Add Cloud Connection from Remote Hosts, Agents settings or New Agent, the application shall offer the same connection setup.

**AGENT-6.267** When a cloud chat message is retried, the host shall reuse the previous submission result without sending the message twice.

**AGENT-6.268** When a user configures Codex Cloud, the Mac shall use the Codex CLI login and keep Claude credentials, repositories and memory stores out of Codex requests.

**AGENT-6.269** When starting or resuming a Codex Cloud thread, the application shall send the prompt through standard input, select a configured environment only for new threads and resume only by explicit UUID.

**AGENT-6.270** While Codex Cloud runs a turn, the host shall stream its output into Chat, reject overlapping turns and deduplicate retries from paired viewers.

**AGENT-6.271** When a Mac links an existing Codex Cloud thread, the application shall share follow-ups only with opted-in viewers of its worktree and revoke old connections when sharing is disabled.

**AGENT-6.272** If Codex Cloud fails to confirm the requested thread and turn, then Chat shall preserve the draft and prevent a duplicate submission.

**AGENT-6.273** If the Codex CLI stalls before reporting a cloud thread ID, then the Mac shall cancel the launch wait and warn the user to check Codex before retrying.

**AGENT-6.274** When the user changes cloud providers during setup, the Mac shall reset paired access and provider-specific launch defaults.

**AGENT-6.275** When a viewer pastes documents into Chat, the composer shall preserve attachments on rejection, support a document-only message, and remove sent attachments on acceptance.

**AGENT-6.276** When a Chat submission includes documents, the host shall require negotiated document support, reject invalid or oversized attachments and stage each file on the agent’s machine.

**AGENT-6.277** When a reply contains a Markdown image or a linked document, Chat shall render it inline with a readable label and preserve literal code examples.

**AGENT-6.278** When a burst of remote Chat updates briefly outpaces rendering, the client shall preserve their order without disconnecting or growing the update buffer.

**AGENT-6.279** When a user chooses Why? on a nonempty selection in an agent terminal, the application shall ask that session once, add one request per Go deeper action and make no requests for selection, menu presentation or history navigation.

**AGENT-6.280** While the user edits the specific follow-up question returned with a CLI answer, the application shall wait for Go deeper before asking the session, retain the question on its card and include the previous answer.

**AGENT-6.281** When a viewer without the midTurnSteering feature attaches to Agent Chat, the application shall omit queued messages from snapshots and skip queued-message update events.

**AGENT-6.282** When a viewer submits a queued message while a turn is active, the host shall store it in the shared session queue, broadcast the updated queue to every midTurnSteering viewer, and automatically submit the head queued message once the turn returns to idle with no pending requests.

**AGENT-6.283** When a viewer cancels, edits, or promotes a queued Chat message, the host shall update the shared queue for all viewers and, on promotion, immediately submit that message as a mid-turn steer.

**AGENT-6.284** When a viewer sends a mid-turn steer to an active Codex Chat tab, the application shall send turn/steer with the active turn's expectedTurnId, retry once with turn/start if the turn completed in flight, and send turn/interrupt on Stop.

**AGENT-6.285** When a viewer sends a mid-turn steer to an active Antigravity Chat tab, the application shall call SendUserCascadeMessage, falling back to the host queue if refused while busy, and call CancelCascadeInvocation on Stop.

**AGENT-6.286** When a viewer sends a mid-turn steer to a busy Claude Chat tab, the application shall paste and submit only if the session is busy and the terminal input box is readable and matches the expected draft, otherwise enqueueing safely until idle when the box is unreadable or a dialog is waiting. Stop shall send Escape only while busy.

**AGENT-6.287** While a Chat turn is active, AgentChatModel shall keep sending enabled, clear the draft optimistically on Send now or Queue, restore it on rejection, pull the last queued message into an empty draft on edit, and show echoed mid-turn messages in the conversation as user messages.

**AGENT-6.288** When Antigravity Chat decodes steps without explicit turn IDs, or when consecutive activity items share a nil turn ID, the application shall group consecutive work steps between user prompts into a single collapsible activity row rather than rendering one disclosure row per step.

**AGENT-6.289** When Agent Chat formats file paths and tool calls in activity summaries and details, the application shall strip file:// prefixes, shorten worktree paths to worktree-relative paths, deduplicate repeated reads of the same file with a count, and fold routine Graftty context housekeeping into the group.

**AGENT-6.290** When Agent Chat renders a user prompt containing Graftty's injected managed-agent lifecycle suffix, the application shall strip the boilerplate suffix from the displayed message while preserving the user's own prompt text.

**AGENT-6.291** When the user expands command or tool output inside Agent Chat, the application shall cap the inline output height and provide copy and full-output inspection controls so long output does not expand the transcript unboundedly.

**AGENT-6.292** While the user types in the Agent Chat composer, draft edits shall update composer state without re-evaluating transcript presentation row computation or Markdown block parsing.

**AGENT-6.293** When Agent Chat renders completed and streaming Markdown replies, the application shall reuse cached parsed blocks for unchanged completed items and parse only the active streaming tail rather than reparsing the entire transcript on every delta.

**AGENT-6.294** While ClaudeChatSession follows a live transcript file on macOS, the session shall react to file-write events via DispatchSource rather than waiting for a 1-second poll interval, while preserving rotation recovery and fallback polling.

**AGENT-6.295** When the user holds or secondary-clicks a completed passage in a live conversation that supports explanations, the application shall offer Select and Why in a menu and show explanations in a navigable Time Machine stack without persistent transcript buttons.

**AGENT-6.296** When the user asks for a new depth, the application shall show loading progress, request one explanation from the bound session through the Why skill and CLI, and reuse completed levels when navigating or reopening.

**AGENT-6.297** While Agent Chat is visible, the application shall use plain wording for mid-turn actions, status, tooltips and accessibility labels.

**AGENT-6.298** When a viewer pastes images in the chat composer, the application shall keep them in the draft until submission, allow an image-only message, and retain the images if the host rejects the message.

**AGENT-6.299** When a viewer sends pasted images, the chat host shall deliver the images on the agent's machine and reject an unsupported or invalid attachment before starting a turn.

**AGENT-6.300** When a turn includes peer notes and a human request, the application shall fold the notes under their sender and show only the human request as the user’s message.

**AGENT-6.301** When a live Chat feed drops, the viewer shall keep the transcript and draft visible, suspend sends, and automatically resume from the last sequence without resending a message.

**AGENT-6.302** When a hosted agent marks preview files in a completed reply, the host shall offer only well-formed snapshot references and keep ordinary messages intact.

**AGENT-6.303** When opening a Codex Cloud preview, the Mac shall use a locally selected SSH profile and accept only bounded bytes matching the offered digest.

**AGENT-6.304** While a hosted preview is transferring, the host shall limit reads to the originating Chat connection and reject further reads after revocation.

**AGENT-6.305** When a Claude Managed Agent offers a preview, the Mac shall resolve one matching downloadable output within that session and verify its content.

**AGENT-6.306** When adding role instructions to a cloud launch, the Mac shall offer only the shared sections applying to the selected worktree for review.

**AGENT-6.307** When a user enables a cloud team inbox, the Mac shall advertise a review-only address in that worktree’s team and accept messages only from the same project.

**AGENT-6.308** When a reviewer sends a queued team message to a hosted agent, the host shall prevent duplicate submissions across viewers and restarts until the provider explicitly rejects the turn.

**AGENT-6.309** When a paired viewer reviews a hosted inbox, the application shall exchange inbox requests and responses on the active Chat channel.

**AGENT-6.310** When a cloud conversation ends, Chat shall retain preview and inbox review access while disabling new turns.

**AGENT-6.311** When removing a cloud connection, the Mac shall retire all its inboxes even if an earlier inbox file is already missing.

**AGENT-6.312** While Agent Chat is pinned to the bottom, content growth shall keep it pinned without unpinning; an upward user scroll gesture shall unpin it and show the jump-to-latest control, and returning to the bottom or sending a message shall re-pin it.

**AGENT-6.313** When Agent Chat parses GitHub-Flavored Markdown replies, the application shall preserve task list checkboxes, callout blocks, horizontal rules, strikethrough, table alignments, and Ghostty-themed syntax highlighting for fenced code and diff blocks.

**AGENT-6.314** When an activity group contains file changes with diffs or graftty preview commands, Agent Chat shall surface expandable file diff summaries with addition and deletion counts and inline preview attachments, and shall separate user image attachments from message text.

**AGENT-6.315** When Claude, Codex, or Antigravity decodes file-change tool steps that include edit or patch content, the application shall preserve a unified diff in the item detail without letting a routine completion message overwrite it.

**AGENT-6.316** While Agent Chat renders Messages-style user and agent bubbles, the user bubble foreground shall maintain at least 4.5:1 contrast against its theme-derived fill across light and dark Ghostty themes, and expandable file diff cards shall reveal colored diff lines within the pane width.

**AGENT-6.317** When a live Antigravity conversation pauses on a waiting step with a requested permission or user interaction, the application shall raise Needs Attention for that pane and flip its liveness out of busy, and shall clear that attention and restore liveness when the waiting step settles or the conversation leaves the waiting state.

**AGENT-6.318** While an exited agent offers recovery, the header shall distinguish resuming a saved conversation from resending the task, omit unavailable restart actions, and keep New agent and Close accessible in narrow panes.

**AGENT-6.319** When `graftty mcp` serves tools over MCP stdio JSON-RPC, the application shall expose the 13 focused Graftty tools with accurate readOnlyHint, destructiveHint, idempotentHint, and openWorldHint annotations, reject unknown or model-supplied caller arguments before dispatch, bind caller identity exclusively from its launch environment, enforce guarded `worktree_remove` preflight capabilities, and isolate tool errors as MCP error results without crashing the server.

**AGENT-6.320** When Graftty prepares or installs provider plugins for Codex, Claude, and Antigravity, the application shall register the graftty MCP server in `.mcp.json` for Codex and Claude and `mcp_config.json` for Antigravity, materializing the CLI command path unquoted for direct `execve` execution.

**AGENT-6.321** When launching the managed Codex TUI, the application shall disable timing-based paste detection by default so Return submits even when keyboard input arrives in a burst.

**AGENT-6.322** When checking an AWS profile for a cloud connection, the Mac shall reuse credentials available through AWS CLI v2 and verify credentials again after SSO sign-in.

**AGENT-6.323** If credential export fails during Check AWS Profile and the Mac has not detected AWS CLI v1, then the Mac shall use the selected profile’s configured AWS login or SSO method and verify credentials again before reporting success.

**AGENT-6.324** If credential export fails and the Mac detects neither AWS CLI v1 nor a configured browser sign-in method, then the Mac shall identify the failed step and give guidance for externally managed credentials without displaying CLI output.

**AGENT-6.325** When Check AWS Profile exports a session token without an expiration, the Mac shall verify the selected profile with AWS STS and report an expired session without launching browser sign-in.

**AGENT-6.326** If credential export exits with code 2 and Check AWS Profile detects AWS CLI v1, then the Mac shall recommend AWS CLI v2 and restarting Graftty without attempting sign-in or displaying CLI output.

**AGENT-6.327** When listing Claude workspaces for an AWS profile, the Mac shall use the selected regional organization endpoint without a workspace ID and continue to require a workspace for managed agent requests.

**AGENT-6.328** When Check AWS Profile succeeds, the Mac shall offer active Claude workspaces by name and full ID across all pages and use the selected ID for connection requests and saved settings.

**AGENT-6.329** When an MCP client launches `graftty mcp` or `graftty remote mcp` with a Unix socket as its standard input and output, the application shall serve MCP stdio JSON-RPC over that socket rather than terminate before answering initialize.

**AGENT-6.330** If an MCP client stops reading while `graftty mcp` or `graftty remote mcp bridge` writes a reply, then the application shall finish disconnecting and cancelling that write without waiting for the client to read it.

**AGENT-6.331** When the user chooses Terminate on a running or waiting sidebar agent, the host shall stop only that assignment, retain its card in Finished and let Relaunch resume its saved conversation without resending the task.

**AGENT-6.332** If Terminate or Relaunch fails before the terminal changes, then the application shall keep the same conversation and allow the user to retry the action.

**AGENT-6.340** When an agent's launch fails before its tab was ever shown, the application shall add its Launch failed page to the workspace once, keep it hidden after the user dismisses it, and show it again only if a retried launch fails.

**AGENT-6.341** When an agent's launch fails, the application shall mark its worktree with a notice that names the provider, so that it appears in Needs you, without replacing a waiting agent request.

**AGENT-6.342** If no default agent is configured, then the application shall start the first installed agent in the order Codex, Claude, Antigravity, unless a legacy startup command with custom options still needs an explicit choice.

**AGENT-6.343** If an agent launch has no provider to use, then the application shall name the Agents tab in Settings without naming a command-line option, and each command-line or MCP caller shall add its own option for choosing a provider.

**AGENT-6.344** While an agent's command-line tool is missing from the host, the application shall dim that agent in the New agent menu and mark it as not installed, and shall offer every agent when the host does not report what is installed.

**AGENT-6.345** If a sender on this Mac or a paired Mac addresses an exact agent that is not registered or not reachable, then the application shall reject the message without enqueuing it, even when a single other agent works in that worktree, and return an error that says the message was not sent, lists the other reachable top-level agents in that worktree without the sender, and leaves the choice of a new recipient to the sender. If a reachable Codex agent has replaced the addressed launch ID, then the error shall give that agent's current address instead.

**AGENT-6.346** The Graftty Team provider skill shall tell agents to use an exact agent address only to continue a conversation with that session, to use the worktree address that a peer message's member attribute gives for messages that make sense to whoever works there, and to decide for themselves whether to resend a message whose exact agent is gone.

**AGENT-6.347** When a Codex conversation resumes in a new process, the application shall keep its canonical agent ID, and when a Codex process starts another conversation, the application shall give that conversation its own agent ID and stop resolving the earlier one.

**AGENT-6.348** While a Codex process holds a conversation's agent ID, the application shall accept the launch ID in that process's environment to identify it as a message sender and to unregister it, and shall deliver, and accept replies to, messages addressed to that launch ID before the conversation began, without letting an earlier launch unregister a conversation that has since resumed.

**AGENT-6.349** When an exact agent has been gone for five minutes with an accepted message unread, the application shall take that message out of the queue and return it once to the exact agent that sent it, with the other reachable agents in that worktree, and shall leave the choice of a new recipient to the sender.

**AGENT-6.350** If a provider plugin installation started from Agents Settings fails, then the application shall show every failure in full and point once to the manual setup commands below it on the same page.

**AGENT-6.351** While an exact agent's process runs, or Graftty is starting or restoring its conversation, the application shall keep that agent's unread messages queued for it.

**AGENT-6.352** If Graftty is unreachable or has restarted while a Claude prompt is open in the terminal, then the Chat permission hook shall keep trying to register the prompt, so that Chat can answer it once Graftty is back.

**AGENT-6.353** When Chat types a message into a Claude tab, the application shall split it into consecutive bracketed pastes of at most 500 UTF-16 units and two line breaks each, and shall break a paste inside each image file extension, so that Claude takes the message as the user's own typed text.

**AGENT-6.354** When Claude records a prompt with a long paste inside pasted_content tags, the application shall show the prompt in Chat and in the agent's history without the tags.

**AGENT-6.355** When Claude takes a message that the user sent while it was working, the application shall show the message in Chat as a user row of the turn that is running, and shall keep messages from other agents and task notifications in the envelopes that tell them apart from the user's.

**AGENT-6.356** When a viewer stops a Claude turn while Claude's vim input is inserting text, the application shall send one Escape to leave that mode and, once the screen shows that it has left and the turn is still running, a second Escape to interrupt the turn.

**AGENT-6.357** When the user runs graftty agent lead <id>, the CLI shall require one managed agent ID and request that agent as the worktree lead.

**AGENT-6.358** When the user makes a starting, running or waiting agent lead, the host shall persist that agent as the sole lead, including in legacy worktrees, without changing other worktrees’ reservations.

**AGENT-6.359** When a CLI-launched lead is replaced, the host shall keep it ongoing even after reload and reject bounded completion.

**AGENT-6.360** When a CLI-added helper becomes lead, the host shall release its parent from cleanup and keep the helper ongoing through subsequent lead changes.

**AGENT-6.361** If a Make lead request targets an ended, replaced, foreign or already leading agent, then the host shall reject it and ask the viewer to refresh.

**AGENT-6.362** If saving a new lead fails, then the host shall restore all previous agent roles and cleanup obligations.

**AGENT-6.363** When the user replaces a failed lead, the host shall continue to refuse retries of that lead’s failed launch.

**AGENT-6.364** When the lead changes, the host shall transfer context ownership, next-turn guidance and new unassigned blocker checks while retaining existing context and check ownership.

**AGENT-6.365** When a host offers Make lead, Mac and mobile viewers shall use the offered assignment ID and omit the action for older hosts.

**AGENT-6.366** When explaining agent lead changes, the team skill shall tell agents to run the command only at the user’s request and explain that worktree message routing stays the same.

**AGENT-6.367** When the host offers Make lead alongside Terminate, the mobile gallery shall preserve both actions on the eligible card after reordering.

**AGENT-6.368** If restarting the old lead fails while the user chooses another lead, then the host shall retain the new lead and restore only the previous conversation.

**AGENT-6.369** If the chosen lead fails, then the host shall give the lead to the earliest active user-launched agent and keep CLI-added helpers out of automatic succession.

**AGENT-6.370** While Agent Chat contains human prompts, incoming peer notes, or agent responses, the application shall project them onto the shared scroll rail at their vertical transcript positions with orange rounded marks for human input, purple square-ended marks for incoming peer notes, and cyan square-ended marks for agent responses, outline the visible transcript region, omit collapsed work activity and hidden explanation rows, and hide the rail when no navigable messages are present.

**AGENT-6.371** When the user clicks the Agent Chat scroll rail on Mac, scrubs it, or steps along it with the scroll wheel, the application shall jump to clicked marks, center scrubbed positions, clamp non-scrollable short conversations without unpinning, unpin follow-latest when moving away from the bottom even during streaming, and re-pin follow-latest when returning to the bottom.

**AGENT-6.372** While Agent Chat shows the scroll rail on Mac, the application shall place it in a fixed trailing gutter beside the transcript so clicks, drags, wheel events, and text selection outside the rail and preview cards continue to reach the transcript, while rail hover, wheel stepping, preview card clicks, and scrubbing navigate chat history.

**AGENT-6.373** While GrafttyMobile shows Agent Chat for an agent pane, the application shall hide the underlying terminal scrollback rail and present the chat scroll rail flush with the trailing edge using the terminal theme appearance, preserving normal chat scrolling and follow-latest behavior.

**AGENT-6.374** When the Codex Chat socket drops while the agent is still running, the host shall let viewers reconnect to that conversation without reporting an agent exit or interrupting other tabs.

**AGENT-6.375** When the user shows Chat for an agent in an iPad pane, the application shall show that agent's conversation in the pane.

**AGENT-6.376** When a user resumes an agent whose worktree was stopped, the application shall reopen the agent in the pane slot that the stopped layout kept for it, without adding a second pane.

**AGENT-6.377** When a Claude tool result is an error, the application shall mark the call declined if Claude did not allow it to start, interrupted if the user stopped it, and failed otherwise.

**AGENT-6.378** While a Claude permission request is open, Chat shall name the transcript call that it is about if the host can tell which one that is, and when a viewer declines it, Chat shall show that call as declined at once.

**AGENT-6.379** When Codex asks for approval, Chat shall name the step that cannot run until it is answered, unless Codex asks about input to a running command or a command inside a running script.

**AGENT-6.380** When an Antigravity step settles, the application shall mark it declined if its permission was refused, failed if it reports an error or a nonzero exit code, and interrupted if it was stopped, and shall keep a queued step open.

**AGENT-6.381** When Agent Chat shows a command, file edit or other tool call, the application shall say that it happened only when its provider reported a result, shall say that the agent wants to do it while its approval is pending, and shall otherwise say that it is running, failed, was declined, was interrupted or is unfinished.

**AGENT-6.382** When an ongoing agent exits unexpectedly, the application shall mark its worktree with a notice that names the provider, so that it appears in Needs you, and shall withdraw the notice when the user resumes or closes that agent.

**AGENT-6.383** When an agent's provider exits, the application shall stop showing its pane as working, even if the provider never reported the end of its turn.

**AGENT-6.384** While an ongoing agent is recorded as ended only because its terminal was missing from a session list, when its provider proves to be running in that terminal, the application shall restore the agent as running, and shall not restore one that the user stopped or whose provider reported its exit.

**AGENT-6.385** When an ongoing agent's session ends before a Mac, a paired Mac or a mobile device ever showed its tab, the application shall show its Session ended page there once, and shall not show it for an agent that the user stopped.

**AGENT-6.386** When an agent's terminal session is missing from a session list, the application shall confirm the absence with a list started after that check before it records an exit.

**AGENT-6.387** When an MCP client's initialize request advertises experimental capabilities with structured values, as Codex does, the application shall complete the handshake rather than reject the request.

**AGENT-6.388** When Graftty installs the team skill, the skill shall describe the nested `team list --json` shape with a filter that accepts a worktree's CLI name, sidebar name, or path, tell agents to trust a successful send, direct them to check the recipient's history once instead of resending after a connection closes without a response, and require CLI commands to run from the tracked worktree.

**AGENT-6.389** When Graftty installs the blocker skill, the skill shall record each scheduled check with the blocker ID alone and omit a separate status request.

**AGENT-6.420** When Claude asks the user a question with its question tool, Chat history on Mac, GrafttyMobile, and the web shall call the entry Asked a question.

**AGENT-6.421** While an agent's Chat is on stage and shows a provider request that can be answered there, that agent's card and the question banner shall show the request as text that points to Chat, without a second set of answer controls.

**AGENT-6.422** While Chat shows one question, the application shall keep its Send button on screen above the message box and scroll the choices when they do not fit.

**AGENT-6.423** When the user switches between worktrees on Mac, the application shall keep each agent's unsent Chat message with that agent alone until it is sent or cleared.

**AGENT-6.424** While a provider waits for a permission that Chat can answer and that agent's Chat is not on stage, its agent card shall show the full request with only the decisions it accepts, and shall not tell the user to answer in the terminal.

**AGENT-6.425** When a provider request arrives while Chat shows the latest message, Chat shall keep the latest message in view, and shall keep the reader's place when they have scrolled up.

**AGENT-6.426** While Chat shows one question in a pane too short for the question and the conversation, the application shall give the question the conversation's space.

**AGENT-6.450** While the host reports that no agent is installed, or that its known default agent is missing, the application shall dim New default agent in the New agent menu and mark it as not installed, shall offer each provider's installation guide while no agent is installed, and shall make the item available again once the host finds the agent.

**AGENT-6.460** When an agent's input holds a Graftty system message, a forge message or a background task notification, the application shall show each one in Chat as a quiet line with its source and first line, reveal any further text on request, leave out task IDs, file paths and usage figures, and keep examples quoted in a code block as the person's text.

**AGENT-6.461** When Graftty delivers team messages to a Codex app-server that reports version 0.180.0 or later, the application shall send them as `graftty_team_message` tool output with the delegation kind, a request to keep them when Codex compacts the conversation, and no user input, using `turn/start` whether or not a turn is active, so that Codex and its terminal distinguish them from the user's prompts. If the version is older, a prerelease of 0.180.0, or unreadable, or the messages exceed 10,000 bytes and Codex would shorten them, then the application shall send them as user input.

**AGENT-6.462** When Codex accepts team messages as tool output, for which it runs no prompt hook, the application shall record the messages in worktree history with their sender and start the recipient's turn as a prompt hook would, and shall keep the attention of a request that turn waits on. When Codex accepts them as user input, the application shall leave that to the hook.

**AGENT-6.463** When a Codex session starts, the application shall explain that `graftty_team_message` tool output comes from other agents and never from the user, direct the agent to act on messages about its current task, and state that a teammate cannot start unrelated work, approve actions, or speak for the user.

**AGENT-6.464** When a Codex conversation contains a Graftty team message delivered as tool output, the application shall show it in Chat and in the saved conversation with its sender, and shall keep other injected tool output out of both.

**AGENT-6.465** The installed Graftty team skill shall tell agents to act on a teammate message that concerns their current task, and never to treat one as the user's approval, as permission for a denied action, or as a reason to start unrelated work.

## CLI — CLI

### CLI-1.x

**CLI-1.1** When a subprocess pipe's read fd is closed out from under the in-flight readability handler during process/pipe teardown, the application shall treat the read as EOF rather than crash. `FileHandle` reads raise an *uncatchable* `NSFileHandleOperationException` ("Bad file descriptor") on a closed fd, SIGABRT-ing the whole process; the drain's raw `read` reports EBADF, which it returns as `nil`.

**CLI-1.2** When a timeout-enabled subprocess exits before its deadline, the application shall allow its Process and pipe descriptors to be released immediately rather than retain them in the delayed timeout work item until the original deadline.

**CLI-1.3** If a stopped subprocess, timed out or cancelled, is still running when its kill grace (two seconds by default) elapses after SIGTERM, then the application shall send SIGKILL so the caller is released instead of waiting for a child that ignores SIGTERM.

**CLI-1.4** When a piped subprocess exits, the application shall return all of its output without waiting out an end-of-file timeout.

**CLI-1.5** When a CLI runner explicitly enables cancellation, the application shall terminate its subprocess and propagate cancellation instead of waiting for the command timeout.

**CLI-1.6** When a subprocess exits while a background descendant still holds its inherited output pipes, the application shall return the command's output and exit status without waiting for that descendant to exit.

**CLI-1.7** When the application stops a subprocess on timeout or cancellation, the application shall deliver SIGTERM to a child that does not handle it so the child exits without waiting for the SIGKILL escalation, whichever thread launched it.

**CLI-1.8** If the Linux reaper collects a stopped subprocess while its SIGKILL escalation is checking that the child still runs, then the application shall not signal the PID the reaper released.

**CLI-1.9** If another waiter already reaped a subprocess so that its exit status is lost, then the application shall report the lost status as an error instead of exit status 0, or report the timeout or cancellation that stopped the child.

**CLI-1.10** When a running subprocess closes an output pipe, the application shall deliver its buffered output to the streaming observer before the subprocess exits.

**CLI-1.11** When CLIRunner cannot find the requested command, the application shall report a typed command-not-found error on macOS and Linux.

**CLI-1.12** When a command runs and exits 127, the application shall preserve its exit status and stderr.

## CLOUD — CLOUD

### CLOUD-1.x

**CLOUD-1.1** When discovering cloud agents, the Mac shall list sessions, deployments and failed deployment runs using read-only requests.

**CLOUD-1.2** While refreshing between full scans, the Mac shall read the newest page and individually refresh only known sessions missing from it.

**CLOUD-1.3** If a workspace has more than 20 pages of sessions, then the Mac shall stop the scan at 20 pages.

**CLOUD-1.4** If deployments cannot be read, then the Mac shall still report the sessions it read.

**CLOUD-1.5** When a session's activity changes, the Mac shall derive its phase from its newest events.

**CLOUD-1.6** When several sessions come from one deployment, the Mac shall show one cloud agent for that deployment.

**CLOUD-1.7** While a scheduled deployment has no saved pin choice, the Mac shall pin it without adopting it.

**CLOUD-1.8** When any run of a schedule waits for approval, the schedule shall need approval even if a newer run is working.

**CLOUD-1.9** If a scheduled run fails to start or the provider pauses the schedule, then the schedule shall report the problem.

**CLOUD-1.10** The Mac shall show cloud agents active within 14 days, plus pinned or adopted ones, except those hidden or belonging to an unchecked agent.

**CLOUD-1.11** If a response omits a pinned cloud agent, then the Mac shall keep its last known row.

**CLOUD-1.12** When a cloud session has no usable title, the Mac shall name it after its agent.

**CLOUD-1.13** If a cloud connection keeps failing, then the Mac shall double its wait after each failure up to 10 minutes.

**CLOUD-1.14** If a cloud connection cannot be read, then the Mac shall keep its rows and report the reason.

**CLOUD-1.15** When the Mac restarts offline, it shall restore cloud agents with their names, pins and hidden choices.

**CLOUD-1.16** When a cloud connection is removed, the Mac shall drop its rows and ignore answers still in flight.

**CLOUD-1.17** When a cloud session's activity time is unchanged, the Mac shall not read its events again.

**CLOUD-1.18** While one cloud connection is unresponsive, the Mac shall keep refreshing the others.

**CLOUD-1.19** If AWS sign-in has expired during background discovery, then the Mac shall report it without starting a browser sign-in.

**CLOUD-1.20** When a cloud agent uses a repository open in Graftty, the Mac shall list it in that project.

**CLOUD-1.21** If a cloud agent has no repository open in Graftty, then the Mac shall list it in a group named after its connection.

**CLOUD-1.22** When two connections reach the same cloud session, the Mac shall list it once.

**CLOUD-1.23** While a cloud connection is unavailable, the Mac shall keep its rows visible and mark them not connected.

**CLOUD-1.24** The sidebar shall show whether a cloud agent is working, needs the user, has finished or runs next.

**CLOUD-1.25** The sidebar shall list cloud agents with local and paired worktrees, ordered by activity and pin.

**CLOUD-1.26** When a cloud agent needs approval, the sidebar shall list it in Needs you.

**CLOUD-1.27** The menu for a cloud agent shall offer only actions that work without local files.

**CLOUD-1.28** While an agent is unchecked in connection settings, the sidebar shall omit its cloud agents.

**CLOUD-1.29** When opening a schedule's chat, the Mac shall show its runs as one conversation, oldest first, with a divider at each run.

**CLOUD-1.30** When a new run starts while its chat is open, the conversation shall continue with that run.

**CLOUD-1.31** When the user answers an approval, the Mac shall send the answer to the run that asked.

**CLOUD-1.32** When the user messages a schedule, the Mac shall send it to the newest run and never start a run.

**CLOUD-1.33** If a schedule has not run yet, then its chat shall say when it first runs and refuse messages.

**CLOUD-1.34** When the user selects a cloud agent, the Mac shall show its chat and clear any local or paired selection.

**CLOUD-1.35** When the user selects a local or paired worktree, the Mac shall clear the cloud selection.

**CLOUD-1.36** If the selected cloud agent is hidden or its connection is removed, then the Mac shall clear the selection.

**CLOUD-1.37** The Mac shall check cloud connections every 30 seconds while active and every 2 minutes otherwise.

**CLOUD-1.38** When a pinned cloud agent shares its name with another pinned agent, the sidebar shall keep their tiles separate.

**CLOUD-1.39** When a cloud session is deleted or archived, the Mac shall drop it even while it is pinned.

**CLOUD-1.40** If one cloud session cannot be refreshed, then the Mac shall keep its row and keep the connection available.

**CLOUD-1.41** When any kept run of a schedule waits for approval, the Mac shall show the schedule as waiting.

**CLOUD-1.42** When a schedule is archived, the Mac shall stop reporting its pause, next run and problem.

**CLOUD-1.43** When another connection reaches a known cloud agent, the Mac shall keep the user's name, pin and hidden choice for it.

**CLOUD-1.44** When two connections reach the same cloud agent and one is unavailable, the Mac shall open it through the other.

**CLOUD-1.45** If an older run of a schedule cannot be loaded, then its chat shall show the other runs and try that run again.

**CLOUD-1.46** If the newest run of a schedule is deleted, then its chat shall stay open and message the newest remaining run.

**CLOUD-1.47** While a cloud agent waits only for custom tools that another program answers, the Mac shall show it as working.

**CLOUD-1.48** When a schedule has run since a run failed to start, the Mac shall not report that failure, even if the later run is no longer listed.

**CLOUD-1.49** If a schedule has run but none of its runs are listed, then its chat shall point to Claude Console instead of a first run.

**CLOUD-1.50** When the user unchecks an agent that several connections reach, the sidebar shall omit its cloud agents from all of them.

**CLOUD-1.51** The Mac shall read the activity of at most 200 cloud agents per check of a connection.

**CLOUD-1.52** If the provider limits requests while the Mac reads cloud agents, then the Mac shall stop reading and wait longer before the next check.

## CONTEXT — CONTEXT

### CONTEXT-1.x

**CONTEXT-1** When an agent updates a worktree report, the application shall retain its purpose title until a report explicitly declares a purpose change, while updating its current context, progress, decisions, and next step.

### CONTEXT-2.x

**CONTEXT-2** When an agent reports a legacy checkpoint or purpose change, the application shall retain it without copying accumulated decisions, merge consecutive updates to the same legacy checkpoint, ignore repeated reports and older updates, retain at most 32 entries, and leave routine reports out of history.

### CONTEXT-3.x

**CONTEXT-3** When a report includes purpose-change, checkpoint, history-entry, or decision fields, the application shall validate their text bounds and preserve legacy reports that omit those fields.

### CONTEXT-4.x

**CONTEXT-4** When a worktree report is viewed, dismissed, resumed, serialized, or sent to a paired device, the application shall retain its current brief and explicit or legacy history independently of unread attention.

### CONTEXT-5.x

**CONTEXT-5** When the user drags inward from the right edge on mobile, the application shall slide the sidebar of the worktree and its agents in under the finger, only for a deliberate horizontal drag, and shall preserve ordinary vertical scrolling.

**CONTEXT-5.1** While the mobile agents panel is open, when the user swipes toward its edge from anywhere on the screen, including from an agent card or the opposite screen edge, the application shall close the panel and do nothing else.

**CONTEXT-5.2** When the user lets go of the mobile agents panel, the application shall settle it in the direction of a fast swipe, and otherwise open or closed by whether at least half of it shows.

**CONTEXT-5.3** While the mobile agents panel is open, the application shall leave at least 64 points of the page beside it, where a tap closes the panel.

**CONTEXT-5.4** When the user dismisses the mobile agents panel, the application shall return the keyboard if opening the panel put it away. If the user chooses another agent, then the application shall leave the keyboard to that agent's screen.

### CONTEXT-8.x

**CONTEXT-8** While a local or remote Mac worktree has an acknowledged brief, the application shall retain its context and completed result, showing nothing beyond the completed result beneath its compact sidebar heading.

### CONTEXT-9.x

**CONTEXT-9** When a worktree has a pending request without a saved brief, the application shall display its message in the context report until that request is dismissed.

### CONTEXT-12.x

**CONTEXT-12** When a worktree creation is recorded, the application shall retain its timestamp and distinguish human UI creation from creation in another worktree, without inferring an unknown creator from the Git base branch.

### CONTEXT-13.x

**CONTEXT-13** When a provider emits a user-prompt hook, the application shall retain the actual user input once through the durable handoff, persist it independently of unread attention, and project creation and input history to paired devices before or after the first agent report.

### CONTEXT-14.x

**CONTEXT-14** While a worktree history has more than eight events, the application shall fold only consecutive runs of at least two older legacy checkpoints, retain creation, every user input, and the latest two checkpoints, and expand each run or all events in chronological order.

### CONTEXT-15.x

**CONTEXT-15** When Context is opened on Mac or mobile, the application shall show its history section without a disclosure, label human input separately from agent progress, separate rows by local day with Today, Yesterday, or a medium date, and show a short local time for each visible row while fitting the available width.

### CONTEXT-16.x

**CONTEXT-16** When a provider submits generated startup or Graftty context, the application shall exclude it from human involvement, retain peer messages with agent provenance and later genuine user messages, and keep suppressed event replays idempotent.

### CONTEXT-17.x

**CONTEXT-17** When a worktree is created on another device, the application shall retain the remote source worktree name separately from the destination repository used for dispatch and shall not treat the remote source path as a local navigation target.

### CONTEXT-18.x

**CONTEXT-18** When provider prompt history contains human text, peer envelopes, or generated system, forge, and hook context, the application shall highlight only human text as user input, retain peer content with its available sender provenance, and exclude generated context, including in restored history and mixed Codex and Claude turns.

### CONTEXT-19.x

**CONTEXT-19** When worktree history displays human input and peer messages on Mac or mobile, the application shall put the sender, the message line and the time on one baseline beside a quiet timeline rail, label a run of human input once as You with each input verbatim, and show each peer run without an enclosing card, with the sender link, a message count for multiple messages, the last two one-line gists with earlier messages behind a control, repeats marked with a count, and the full original text when a message is tapped.

### CONTEXT-20.x

**CONTEXT-20** When Context history identifies a peer by an absolute worktree address, the application shall expose its worktree path separately from its agent suffix for in-app navigation, while leaving unnamed peers and non-path sender labels unlinked.

### CONTEXT-21.x

**CONTEXT-21** When a Context history worktree link is opened on mobile, the application shall resolve a unique available target from fresh snapshots on the source host, reopen closed targets before selection, and abandon resolution when newer navigation supersedes it.

### CONTEXT-22.x

**CONTEXT-22** When Context history displays a source worktree, the application shall label it with its directory name while retaining its full path for navigation and sender details.

### CONTEXT-23.x

**CONTEXT-23** When a report includes an explicit history entry, the application shall retain its headline and optional detail independently of the current brief, suppress consecutive identical entries without moving their timestamps, and preserve distinct entries and entries separated by user input.

### CONTEXT-24.x

**CONTEXT-24** When a history contains explicit entries and legacy snapshots, the application shall keep explicit headlines visible in the shared timeline and show only decisions newly introduced relative to the previous legacy snapshot.

### CONTEXT-25.x

**CONTEXT-25** When a worktree history contains consecutive peer messages from one sender or human inputs at most ten minutes apart, the application shall merge each run into one peer-message or input row in chronological order, collapsing consecutive exact-duplicate peer messages into one entry with a repeat count, whether or not all steps are shown.

### CONTEXT-26.x

**CONTEXT-26** When Context history shows a peer message or completed agent turn, the application shall show single-line text of at most 80 characters verbatim without running a model, otherwise show an on-device Apple Intelligence summary marked as generated when available, and otherwise show the first sentence or line of the last message unmarked, limiting summaries and fallbacks to 240 characters within a four-line expandable preview, generating each summary input at most once per process.

### CONTEXT-30.x

**CONTEXT-30** When the application locates timeline messages in an agent terminal's scrollback, it shall match a whitespace-insensitive prefix of each message's first non-empty line after stripping terminal prompt and border glyphs, assign rows in chronological order using the latest consistent copy when resize redraws duplicate the transcript, require a whole-row match for messages too short to be distinctive, and leave a message without a row when it is absent.

### CONTEXT-31.x

**CONTEXT-31** When the user clicks a human input line in worktree history on Mac or mobile, the application shall scroll the agent terminal to that message, and if the message is not in the terminal's loaded scrollback, show a brief Not in terminal history note beneath the line instead of an alert.

### CONTEXT-32.x

**CONTEXT-32** While worktree history shows a peer message on Mac or mobile, the application shall keep tapping the message to expand its full text, and offer Show in terminal beneath the expanded text and in the message's context menu to scroll the agent terminal to it.

### CONTEXT-33.x

**CONTEXT-33** When the application jumps a Mac terminal to a timeline message, it shall read each loaded scrollback row by absolute screen row, keeping soft-wrapped rows separate, and scroll so the message's row is at the top of the viewport.

### CONTEXT-34.x

**CONTEXT-34** While an agent pane contains located messages, the application shall show a map of the entire scrollback with marks for human inputs, peer messages, and agent responses, merge marks closer than three points or whose bars overlap, and outline the visible rows. If no message is located, then the application shall hide the map.

### CONTEXT-35.x

**CONTEXT-35** When the user hovers over, touches, or drags along the scrollback map, the application shall preview the nearest visible mark using a message of the kind shown by that mark, with human input verbatim and a sparkle next to a generated peer gist. While the user drags, the application shall center the row under the pointer or finger. When the user clicks a mark on Mac, the application shall scroll its row to the top of the terminal.

### CONTEXT-36.x

**CONTEXT-36** While the Mac scrollback map is visible, the application shall place it in a fixed gutter beside the terminal text spanning the available pane height. While either map is visible, the application shall distinguish human input with orange rounded marks, incoming agent messages with purple square-ended marks, and local agent responses with cyan square-ended marks at rest and during interaction. While the Mac map is idle, the application shall show these marks and a viewport outline without a card background. While a message is in the preview, the application shall outline its mark.

**CONTEXT-36.1** While the iPhone scrollback rail or its message previews are visible, the application shall use the terminal's light or dark appearance for their backgrounds, text and message marks.

### CONTEXT-37.x

**CONTEXT-37** While GrafttyMobile shows the scrollback map on the focused agent pane, the application shall place the card below the pane's floating top-right controls, including the Worktree context button, so the card and the controls never overlap.

### CONTEXT-38.x

**CONTEXT-38** While the agent pane is visible, the application shall rebuild its scrollback map after about a second without timeline or scrollback size changes, ignore scroll-only viewport changes, rescan when a check every five seconds finds that the oldest scrollback row changed because output at the scrollback limit evicted rows, and not scan the scrollback while the pane is hidden.

**CONTEXT-38.1** While output keeps evicting rows during the scrollback map's debounce interval, the application shall defer eviction-triggered captures until the oldest row settles.

**CONTEXT-38.2** While a visible agent pane appends output or new messages without reflow, eviction, or history replacement, the application shall preserve previously located scrollback map marks and avoid full reads of unchanged older scrollback, falling back to a full scan after reflow, eviction, or history recovery.

### CONTEXT-39.x

**CONTEXT-39** The scrollback map shall be one adjustable accessibility element labeled Scrollback map, whose value names the current message and its position, and whose increment and decrement move to the next newer or older message and scroll the terminal there.

### CONTEXT-40.x

**CONTEXT-40** When a provider emits a visible agent response, the application shall retain it once in worktree history independently of attention, order it between human inputs and other events by its original time, and include it in one expandable turn summary with the captured text available on Mac and mobile.

### CONTEXT-41.x

**CONTEXT-41** When Codex or Claude hooks expose a session transcript, the application shall capture visible assistant responses incrementally through the durable handoff, exclude reasoning, tool output and subagent responses, tolerate incomplete records, and replay responses without duplicating history or clearing attention.

### CONTEXT-42.x

**CONTEXT-42** When worktree history shows agent responses on Mac or mobile, the application shall show one stable row per agent turn across intervening recaps, summarize only its first and last visible messages, retain all captured messages for expansion, and separate turns at provider completion or a new input.

### CONTEXT-43.x

**CONTEXT-43** While a peer message or agent turn is collapsed in Context history on Mac or mobile, the application shall show it as one line, the first agent response until its completed-turn summary is ready and a skeleton while awaiting a peer summary, truncate overflowing previews with an ellipsis, and reveal the captured text on activation without shifting later rows when generation finishes.

### CONTEXT-44.x

**CONTEXT-44** When a provider finishes a turn, the application shall retain its session and final-response boundary, including when the Stop hook follows an already captured message, so that the timeline generates one summary after completion.

### CONTEXT-45.x

**CONTEXT-45** When provider input contains background task notifications, the application shall omit those generated envelopes from the Mac and mobile timeline, including previously saved user inputs, while preserving surrounding human text and fenced examples.

### CONTEXT-47.x

**CONTEXT-47** While an agent turn is running on Mac or mobile, the timeline shall preview its first text response, retain that text through intermediate updates and summary generation, and generate an AI summary from the first and final responses only after the turn completes.

### CONTEXT-48.x

**CONTEXT-48** When Claude provider input contains an agent-message envelope, the application shall display its content as an agent message with its available sender on Mac and mobile, including previously saved user inputs, while preserving surrounding human text and fenced examples.

### CONTEXT-49.x

**CONTEXT-49** While the mobile scrollback map is idle, the application shall show an eight-point strip flush with the pane's right edge. While the map is visible, the application shall accept touches 28 points in from that edge while it is idle and 44 points in while it is expanded, and run the map the full height of the terminal it belongs to, following that height as the keyboard shows and hides. While the map is browsed, held, dragged, or hovered, the application shall expand it inward. When the interaction ends or is cancelled, the application shall collapse the card.

**CONTEXT-49.1** While the mobile scrollback map is closed, when the user drags on its strip without holding first, the application shall leave the touch to scrolling and to the edge swipe, and shall keep the map closed.

**CONTEXT-49.2** When the user taps the mobile scrollback map, including a tap that lasts up to half a second, the application shall show its message cards at that height without moving the page, and shall keep them until the user chooses a card or dismisses them.

**CONTEXT-49.3** When the user holds the closed mobile scrollback map and then drags, or drags along the open map, the application shall scroll the page to follow the finger and close the map on release. If the user holds without dragging, then the application shall not move the page.

**CONTEXT-49.4** While the mobile scrollback map is open, when the user taps outside it and its cards or swipes toward the screen edge from anywhere, including from a card, the application shall close it and do nothing else.

**CONTEXT-49.5** While the mobile scrollback map is open, when the user scrolls the page, including from on top of a message card, the application shall close the map and scroll the page without going to a message.

**CONTEXT-49.6** While the mobile scrollback map is closed, when the user touches a control that floats over it, the application shall leave the touch to that control.

**CONTEXT-49.7** When the user clicks the mobile scrollback map with a mouse or trackpad, or clicks outside the open map, the application shall not send the click to the terminal.

**CONTEXT-49.8** When the user goes to a message in a mobile agent terminal, the application shall place the message just below the floating header instead of behind it.

**CONTEXT-49.9** While the mobile scrollback map is open, when the user taps the mark of a message, the application shall go to that message and close the map.

### CONTEXT-50.x

**CONTEXT-50** When a harness supplies structured question replies, commands, review results, or interruptions, the application shall normalize them through harness-specific timeline plugins into shared presentation on Mac and mobile, retain surrounding human input, preserve unknown or malformed formats and literal examples, and restore structured content from saved history.

### CONTEXT-51.x

**CONTEXT-51** When a Claude AskUserQuestion result or a Codex request_user_input result supplies human answers in a transcript, the application shall capture one structured reply at its original time through the durable handoff, match each answer to its question call across hook invocations, and exclude unrelated tool results, other sessions, and subagents.

### CONTEXT-52.x

**CONTEXT-52** When a structured question reply appears in the shared Mac and mobile timeline, the application shall display each question as secondary text above its readable answer without provider wrappers or transport identifiers, wrapping within the available width.

### CONTEXT-53.x

**CONTEXT-53** While Context is visible on Mac or mobile, the application shall use an opaque inspector background blended from the Ghostty background toward its foreground, with greater separation for dark themes than light themes, and a fine foreground-derived edge.

### CONTEXT-57.x

**CONTEXT-57** While the user hovers over, browses, or scrubs the scrollback map, the application shall magnify nearby marks inward and along the strip without overlapping other marks or changing their vertical centers, the map height, or the navigation scale. If Reduce Motion is on, then the application shall expand and collapse the mobile map without animation.

**CONTEXT-57.1** While the user hovers over, browses, holds, or scrubs the scrollback map, the application shall group close user messages in shared cards beside their marks and connect each group to its span with a gradient. If all cards cannot fit, then the application shall prioritize the focused message and nearby cards.

**CONTEXT-57.2** While a scrollback map preview has a message timestamp, the application shall show its elapsed age in whole minutes, hours from one hour, or days from twenty-four hours, and show now for messages less than a minute old.

**CONTEXT-57.3** When the pointer enters the Mac scrollback gutter or the strip its expanded marks cover, the application shall use window pointer tracking to reveal previews at the pointer’s height. While the pointer moves from the rail into its previews, the application shall keep the previews fixed until the pointer leaves the rail and preview area and shall pass input outside the gutter and message boxes through to the terminal.

**CONTEXT-57.4** If the worktree’s retained report points to a missing pane and exactly one active agent remains, then the application shall use that agent’s pane for the scrollback map and history jumps on Mac and mobile.

**CONTEXT-57.5** While a local Codex pane displays submitted prompts, the application shall mark matching prompts from its saved conversation even when captured agent replies already match, preserving captured marks and showing each prompt row once.

**CONTEXT-57.6** While several agent panes are open in a worktree, the application shall offer a scrollback map in each live agent pane, independent of which agent submitted the latest report.

**CONTEXT-57.7** When the user clicks or taps a scrollback message box, the application shall scroll to the message focused inside the box, else the first message associated with the box, including when its excerpt is hidden.

**CONTEXT-57.8** When a paired Codex pane shows a submitted user prompt missing from the host timeline, the application shall mark its loaded terminal row and show its text, excluding the editable composer and generated notices.

**CONTEXT-57.9** When a paired Codex pane on iPhone has scanned its loaded rows without finding a message and older history is available, the application shall offer a control to load an earlier page and replace it with the rail when it finds a message.

**CONTEXT-57.10** When a quiet agent terminal becomes readable or installs same-sized history, the application shall locate its existing messages without waiting for another prompt.

**CONTEXT-57.11** When a paired viewer opens earlier messages in a live Codex session, the host shall return that session’s saved visible messages in order across pages, including prompts that have left terminal scrollback.

**CONTEXT-57.12** While the user hovers over, browses, or scrubs the scrollback map over a group of close messages, the application shall list up to seven of the group's messages in rail order around the focused one, enlarge the focused message, shrink the others with their distance from it, and connect the focused message to its own mark.

**CONTEXT-57.13** While a scrollback map preview card is shown, the application shall draw it on a nearly opaque backing lighter than a dark terminal, so terminal text behind the card does not show through.

**CONTEXT-57.14** When the previewed scrollback message changes, the application shall slide preview cards to their new positions and fade cards that no longer fit out where they stand, keeping unmeasured cards hidden, instead of moving or replacing them instantly. While Reduce Motion is on, the application shall change them without motion.

**CONTEXT-57.15** When a user activates a step on an agent's card, the application shall put that agent on stage and scroll its terminal to the message nearest that step in time, trying again until the staged terminal has mounted and loaded it.

**CONTEXT-57.17** While a preview card lists several messages on Mac, when the pointer moves over one of them, the application shall focus that message as the rail does, enlarging it and marking it on the rail, without changing which messages the card lists, and activating the card shall go to that message.

**CONTEXT-57.18** While the pointer is over a scrollback rail or its preview cards on Mac, when the user turns the scroll wheel, the application shall move the focused message to the next or previous message, one per wheel notch or per 16 points of trackpad travel, stopping at the first and last message, and shall leave the terminal where it is.

### CONTEXT-60.x

**CONTEXT-60** While Context history shows a history entry on Mac or mobile, the application shall show its headline on one row with its time and reveal its detail and decisions only when the row is activated.

### CONTEXT-61.x

**CONTEXT-61** While an agent has stopped with a question, Context on Mac and mobile shall end with the question under a Waiting for you label, one row per reported option showing its cost and marking the suggested one, the reason inline before the choices, and an editable reply below them, and shall say Answer in the agent's terminal only for a harness prompt that Chat cannot answer or when the host cannot be answered from here.

### CONTEXT-62.x

**CONTEXT-62** When the user confirms a selected option or a typed reply with Send in Context, the application shall send it to the asking agent, disable the question while sending, show Sent until the question changes, and show the host's message and re-enable on failure.

### CONTEXT-64.x

**CONTEXT-64** When an agent submits a current-state update, the application shall replace its summary and optional next step while retaining omitted purpose, identity, decisions, and history.

### CONTEXT-65.x

**CONTEXT-65** When updates to different retained groups arrive out of order, the application shall compare freshness per group and preserve newer values within each group.

### CONTEXT-66.x

**CONTEXT-66** When an agent acknowledges no change or submits only attention, the application shall preserve the retained brief and its content timestamp.

### CONTEXT-67.x

**CONTEXT-67** When an agent submits an attention request, the application shall validate asks and notices separately and reject contradictory or empty updates.

### CONTEXT-68.x

**CONTEXT-68** When a stopped turn carries a notice, the application shall request attention without exposing an answerable question, while routine completion shall remain activity.

### CONTEXT-69.x

**CONTEXT-69** When a provider continues or later completes routine work without a new prompt from the user, the application shall retain unread notices independently of stopped-turn activity until exact acknowledgement.

### CONTEXT-70.x

**CONTEXT-70** When an agent completes a turn without an ask or notice, the application shall retain its activity and context without marking the worktree as needing attention.

### CONTEXT-71.x

**CONTEXT-71** When an agent reads retained context through the private handoff, the application shall return the owning live host's snapshot and reject snapshots from exited or replaced hosts.

### CONTEXT-72.x

**CONTEXT-72** When the context update command receives sparse JSON, the CLI shall validate changed groups without requiring repeated identity fields and reject unknown top-level fields and unsafe drawings.

### CONTEXT-73.x

**CONTEXT-73** While an unread agent notice exists on Mac or mobile, the application shall display it with dismissal controls and no answer field, including after the agent continues on its own or a newer routine turn ends.

### CONTEXT-74.x

**CONTEXT-74** When a notice arrives after newer provider progress or routine activity, the application shall retain the notice without rewinding the latest activity or recreating it on a retried receipt.

### CONTEXT-75.x

**CONTEXT-75** When explicit history updates arrive out of order or a receipt is retried after another entry, the application shall retain distinct events in time order and append each receipt at most once.

### CONTEXT-76.x

**CONTEXT-76** While additional agents share a worktree, the application shall preserve the primary agent's retained context and identity while retaining additional agents' explicit result notices.

### CONTEXT-77.x

**CONTEXT-77** When another session submits an explicit ask, the application shall make the newest ask actionable while preserving it across other sessions' routine completions.

### CONTEXT-78.x

**CONTEXT-78** While a valid initialization from the same agent is durably queued, the context command shall accept later sparse updates without waiting for the host snapshot to catch up.

### CONTEXT-79.x

**CONTEXT-79** When a stopped question's pane cannot be resolved, the application shall preserve its unresolved route rather than borrowing another pane's provider request.

### CONTEXT-80.x

**CONTEXT-80** When the host acknowledges a notice, the application shall remove its retained navigation item and dismissal marker from authoritative snapshots while preserving unacknowledged notices as pending during provider progress.

### CONTEXT-81.x

**CONTEXT-81** While a Mac or mobile report preview has unread notices and retained context, the application shall display their messages and omit the next-step section when no next step exists.

### CONTEXT-82.x

**CONTEXT-82** If one context snapshot cannot be published, then the application shall continue publishing other worktrees and keep activity observation independent of that failure.

### CONTEXT-83.x

**CONTEXT-83** When a socket report persists retained context, the application shall refresh its read-back snapshot without requiring another hook, while unchanged tool hooks shall not republish the snapshot.

### CONTEXT-84.x

**CONTEXT-84** When a headless host starts maintenance after restoring its worktrees, the application shall publish their retained context with the current host process identity before accepting further updates.

### CONTEXT-85.x

**CONTEXT-85** While Context history displays messages on Mac or mobile, the application shall use a readable purple rail marker and sender identity for incoming agent messages, retain secondary markers for local agent responses and orange for human input, and keep message text neutral.

### CONTEXT-86.x

**CONTEXT-86** If a worktree's primary agent has failed or closed, then the application shall accept retained context from the earliest running agent the user launched there, never from a CLI-added additional agent.

### CONTEXT-87.x

**CONTEXT-87** When a message's text occurs in an agent terminal's scrollback only out of chronological order, as another agent's message does when its words appear once near the top, the application shall leave that message without a row and still locate the messages recorded before it.

### CONTEXT-88.x

**CONTEXT-88** When saved worktree history holds the startup prompt Graftty generates for an agent launched without a task, with or without the agent identity appended to it, the application shall leave it out of the timeline and the scrollback map.

### CONTEXT-89.x

**CONTEXT-89** When an agent reports a role in a context update, the application shall accept one line of at most 80 characters as a change by itself, and reject a role that is empty, longer, or holds a line break.

### CONTEXT-90.x

**CONTEXT-90** When a context update changes a worktree's purpose title, the application shall retain each title with the time it took effect, oldest first, keep at most 32, and add nothing when an update repeats the current title.

### CONTEXT-91.x

**CONTEXT-91** The application shall record each landmark in a worktree's pull request: when it was opened, each push to it, and when it was merged or closed.

### CONTEXT-92.x

**CONTEXT-92** When a poll of a worktree's pull request shows that it was opened after the worktree had none, that its head commit changed, or that it was merged or closed, the application shall retain one event with the time, the commit and the latest check result for that commit, keep the newest 64, and record nothing when a poll shows no change or first finds a pull request that already existed.

### CONTEXT-95.x

**CONTEXT-95** While the rail on an open terminal is shown, the application shall draw each pull request landmark recorded after the agent's first timed message as a line across the strip at its place in time, and mark a failed check result on it.

### CONTEXT-97.x

**CONTEXT-97** While a worktree has no retained context yet, the context command shall still accept an update that sets only the reporting agent's role, because a role describes that agent and not the worktree.

### CONTEXT-98.x

**CONTEXT-98** While a worktree's branch has no remote branch and matches no pull request, the application shall record that the worktree has no pull request, so one opened along with the first push is recorded as opened.

### CONTEXT-99.x

**CONTEXT-99** If a worktree's saved history holds a pull request landmark or state of a kind this version does not know, then the application shall still decode the history, keeping the landmarks it knows and writing them back unchanged.

### CONTEXT-101.x

**CONTEXT-101** If a repository's remote branches have not been listed yet, or its hosting provider could not be determined, then the application shall not record that its worktrees have no pull request, so a pull request that already existed is not recorded as opened by the next poll.

### CONTEXT-102.x

**CONTEXT-102** When a context update records a history entry or current summary, the application shall attribute the milestone to the reporting agent, stamp the incremental line diff since the previous recorded snapshot when code stats are available, keep each agent's own current summary and milestones independently of worktree context ownership, and decode older snapshots without those fields.

### CONTEXT-103.x

**CONTEXT-103** When the user submits a prompt to an agent, the application shall dismiss that agent's unread notices from before the prompt and keep other agents' notices.

### CONTEXT-104.x

**CONTEXT-104** While a worktree has an unread result whose agent has no card, the sidebar shall show that result with its dismissal control between the worktree's panel and the agent cards.

### CONTEXT-105.x

**CONTEXT-105** When a running host creates a linked worktree, the application shall publish its initial context snapshot before launching the first pane so the agent can report its drawing.

### CONTEXT-106.x

**CONTEXT-106** When a user-prompt hook records input from the user for an agent, the host shall record that input's agent and session and mark it as that agent's active turn input until the agent stops or starts a turn not from the user.

### CONTEXT-107.x

**CONTEXT-107** When an agent launches another agent, the host shall apply pending handoff events first and record the launch source, including the launching turn's user-typed words only when that turn's active input is from the user.

### CONTEXT-108.x

**CONTEXT-108** The application shall keep an agent's launch source unchanged across restart, retry and resume.

### CONTEXT-109.x

**CONTEXT-109** When an ask names files, the application shall accept at most four paths of at most 200 characters each and carry them with the question.

### CONTEXT-110.x

**CONTEXT-110** When a context update carries revisions, the application shall accept at most three, each with a 1 to 60 character subject and 1 to 200 character now, require was for a revision and forbid it for an extension, and treat a revisions-only update as a change.

### CONTEXT-111.x

**CONTEXT-111** When an agent reports revisions, the host shall retain them on that agent with their time, keep the newest 32, and ignore a repeat with the same receipt, subject and now.

### CONTEXT-112.x

**CONTEXT-112** While an agent asks with files, its card and the full question view of the iPhone request banner shall list the file names beneath the question, and show the launch source words only when they were verified.

### CONTEXT-113.x

**CONTEXT-113** When the user leaves a worktree after a counted visit and does not return within two minutes, the application shall record where the user left on that device.

### CONTEXT-114.x

**CONTEXT-114** While a worktree has reported revisions newer than where the user left on this device, the Purpose block shall show them under the label Since you've been gone, revisions before extensions, each with its author.

### CONTEXT-115.x

**CONTEXT-115** The application shall take launch-source words, which it renders in the user style, only from the user-typed parts of an input.

### CONTEXT-116.x

**CONTEXT-116** When initial prompts overlap in a worktree, the host shall exclude each launch task from human history and preserve later human input, including when the agents use the same provider.

### CONTEXT-117.x

**CONTEXT-117** When a conversational turn ends with fresh context, the application shall complete silently without a recap or a change to retained context or its timestamp.

### CONTEXT-118.x

**CONTEXT-118** When retained context reaches 24 hours without an update or confirmation, the application shall request one report and accept explicit confirmation without changing the brief.

### CONTEXT-119.x

**CONTEXT-119** When this agent changes files or completes an assignment, the application shall require a report for that turn without prompting peers or later conversations.

### CONTEXT-120.x

**CONTEXT-120** When an agent illustrates a question, the application shall carry its validated drawing and text alternative with the live ask only.

### CONTEXT-121.x

**CONTEXT-121** When a worktree opens with a pending agent question, the application shall show the question with its document, in the preview window on Mac without taking keyboard focus and in the decision view on mobile, unless closed for that question in this window, allow reopening from the sidebar question or terminal banner, and leave new arrivals in the banner during the same visit.

### CONTEXT-122.x

**CONTEXT-122** While a question is pending, the application shall preserve the user's draft across option changes and visits to the terminal, share it with the agent card, and keep it separate from other questions.

### CONTEXT-123.x

**CONTEXT-123** When a question accepts a typed answer, Mac and mobile shall show a three-line reply field that grows with the text, inside an Other option if the agent supplied choices and on its own otherwise.

### CONTEXT-124.x

**CONTEXT-124** While an agent has resumed work on Mac or mobile, the sidebar shall exclude its earlier notices from Needs you and the waiting count, keep them available in Context, and continue to show requests and notices from other open panes.

### CONTEXT-125.x

**CONTEXT-125** While another pane is working on Mac or mobile, the sidebar shall keep unread notices from closed panes in Context without listing them in Needs you or counting them as waiting.

### CONTEXT-126.x

**CONTEXT-126** When `graftty context show --worktree` inspects a local or paired remote worktree, the application shall return retained brief, decisions, revisions, milestones, and pending Attention items without modifying delivery state while preserving the fast private file handoff when omitted, and CLI Attention answers shall always record `.agent` provenance rather than human input.

### CONTEXT-127.x

**CONTEXT-127** When the user selects an option in Needs Attention on Mac or mobile, the application shall keep that first selection even if the reply field writes back its unchanged draft as it loses focus.

### CONTEXT-128.x

**CONTEXT-128** When a decoded context update fails validation, the CLI and MCP shall identify the offending field or combination and explain how to correct it.

### CONTEXT-129.x

**CONTEXT-129** When an agent stops with a question that names files, the host shall publish the readable files as a worktree preview, reuse an identical preview from the same turn, and link that preview to the question.

### CONTEXT-130.x

**CONTEXT-130** When an agent stops with a question and no named file is readable, the host shall link the preview opened during that turn, or else publish the agent's last message from that turn as the question's document, keeping its earlier reply when the last one is a shorter response to a context update request.

### CONTEXT-131.x

**CONTEXT-131** When a question is answered, superseded or dismissed while its Mac preview window is open, the application shall close that window, whichever worktree is selected, and keep its previewed document in the history.

### CONTEXT-132.x

**CONTEXT-132** If a question ends while its Mac preview window holds an unsent typed reply or shows a different document, then the application shall remove the answer panel and keep the window open.

### CONTEXT-133.x

**CONTEXT-133** When an agent terminal collapses an incoming agent message to a row that names its sender without the message's words, the application shall locate the message, and any other message delivered with it, at that row by its sender and its chronological place between the messages located by their text, and leave a message without a row when no collapsed row from its sender lies there or when the message went to another agent in the worktree.

## MEM — MEM

### MEM-1.x

**MEM-1.1** While more than 4 worktrees have live surfaces, the application shall evict the least-recently-selected worktree outside the open windows. A background-created worktree that has never been selected enters as least recent.

**MEM-1.2** When a worktree's surfaces are evicted via the LRU budget, the application shall preserve its zmx sessions, pane-to-session mapping, titles, PWDs, and rehydration state so re-selection re-attaches transparently.

**MEM-1.3** When a worktree is stopped, removed, has its repo removed, or transitions to stale, the application shall drop it from the LRU budget.

**MEM-1.4** When a worktree whose surfaces were evicted is re-selected, the application shall re-create its surfaces via the same rehydration path used at cold launch.

**MEM-1.5** When the LRU budget evicts a worktree, the application shall not kill its zmx sessions or fire `paneClosed` callbacks.

**MEM-1.6** When the LRU budget evicts a worktree's surfaces, the application shall capture each evicted pane's current grid size (columns, rows, pixel width, pixel height) for use on subsequent re-attach.

**MEM-1.7** When a previously-evicted pane is re-attached via the rehydration path, the application shall spawn its outer `zmx attach` PTY with `initialSize` equal to the captured grid size, so the underlying shell PTY winsize remains stable across the evict / re-attach cycle.

**MEM-1.8** When a previously-evicted pane is re-attached via the rehydration path, the application shall pre-size the new libghostty surface to the captured pixel dimensions before starting its host-managed backend, so the first post-layout resize event is a no-op when the layout container has not changed.

**MEM-1.9** When a previously-evicted pane is destroyed (rather than re-attached), the application shall drop its captured grid size from the cache.

**MEM-1.10** While a worktree is displayed in any open macOS window, the application shall keep its terminal surfaces even when the number of open worktrees exceeds the surface budget.

**MEM-1.11** While macOS reports warning memory pressure, background pollers shall schedule periodic ticks at four times their normal interval. While pressure is critical, they shall pause except for lifecycle reconciliation, which shall run at sixteen times its normal interval.

**MEM-1.12** When macOS memory pressure returns to normal, a paused background poller shall resume on its normal cadence without an external refresh.

## PERF — PERF

### PERF-1.x

**PERF-1.1** The window chrome tint bridge shall not reapply AppKit `NSWindow` chrome mutations when SwiftUI re-runs `updateNSView` for the same window and unchanged Ghostty theme; repeated no-op application can feed a SwiftUI/AppKit transaction loop while a terminal is otherwise idle.

**PERF-1.2** The window chrome tint bridge shall reapply AppKit `NSWindow` chrome mutations when either the Ghostty theme changes or SwiftUI moves the bridge view to a different host window.

**PERF-1.3** While a closed worktree has no eligible auto-tracking opt-in and was not last seen with an unfinished merge, the application shall skip it during the stats polling loop's recurring local recompute cadence so CPU cost does not scale with sidebar history.

**PERF-1.4** When macOS hides the app, the selected worktree's terminal surfaces shall be marked not visible so libghostty can stop repaint work that is not reaching the screen.

**PERF-1.5** When macOS unhides the app, the selected worktree's terminal surfaces shall be marked visible again so the terminal gets a clean repaint.

**PERF-1.6** Pane title metadata changes shall not publish through TerminalManager itself, so title churn does not invalidate MainWindow observers.

**PERF-1.7** Multiple rendered pane-title changes in one debounce window shall coalesce into one sidebar invalidation.

**PERF-1.8** When many divergence refreshes are queued, the application shall run at most four compute pipelines concurrently so Git subprocess fan-out cannot starve interactive terminal input.

**PERF-1.9** When remote-branch polling scans more than four repositories, the application shall dispatch at most four repositories per ten-second tick and rotate fairly so twelve repositories require three ticks rather than twelve scans on every tick.

**PERF-1.10** When ordinary PR polling scans more than four repositories, the application shall dispatch at most four repositories per thirty-second tick and rotate fairly so twelve repositories require three ticks rather than twelve host queries at once.

**PERF-1.11** When more than four running worktrees are eligible for the five-second stats safety-net, the application shall dispatch at most four per tick and rotate fairly so twelve worktrees require three ticks rather than twelve pipelines on every tick.

**PERF-1.12** When the recurring remote-branch poll reads a repository's refs, the application shall obtain remote branches, local branches, upstream mappings, and the origin default branch with one Git subprocess.

**PERF-1.13** When the thirty-second divergence fetch cadence becomes due for more than four repositories at once, the application shall keep at most four repository fetches outstanding and advance a round-robin cursor so recurring network work cannot fill the shared background-process queue ahead of other pollers.

**PERF-1.14** When the stats, remote-branch, and PR polling cadences align in a twelve-repository workspace, the application shall run at most four background subprocess pipelines in aggregate rather than allowing each poller to consume an independent concurrency budget.

**PERF-1.15** When the main window resolves the selected local worktree's context, the application shall project only that worktree's repository and produce the same row as the full sidebar projection.

**PERF-1.16** When an observer subscribes to application state changes, the application shall rebuild once immediately and then once per burst of changes published while a rebuild is in progress, instead of rebuilding on a fixed interval.

**PERF-1.17** While no application state change is published, the application shall still rebuild observed snapshots on each safety-net tick so a change source that was not wired cannot leave a viewer stale indefinitely.

**PERF-1.18** When a store that sidebar and panes-state snapshots read changes, the application shall publish an application state change.

**PERF-1.19** While application state changes keep arriving, the application shall rebuild observed snapshots no more often than once per second.

**PERF-1.20** When a sidebar refresh re-resolves a project icon that has not changed, the application shall not publish a project icon change.

**PERF-1.21** When a paired device subscribes to panes-state, the application shall send the initial snapshot before the subscription returns, and afterwards re-read the snapshot only when an application state change is published or the safety-net tick fires, sending it only when it differs from the last snapshot sent.

**PERF-1.22** While no window is open, when a control-socket request changes `AppState`, the application shall send the change to panes-state subscribers without waiting for the safety-net tick.

**PERF-1.23** While multiple paired viewers subscribe to the same panes-state projection, the host shall build and encode each changed snapshot once, share it among those viewers, and stop observing when the last viewer leaves.

**PERF-1.24** While a panes-state viewer is stalled sending a snapshot, the host shall retain only its newest pending snapshot and let other viewers receive updates independently.

**PERF-1.25** When the native transport latency probe is explicitly run, the probe shall report transport, parsing, and matching rendered-pixel latency separately without treating renderer completion as physical display presentation.

**PERF-1.26** When the recurring branch scan reads commit dates, the application shall request integer Unix seconds from Git and convert them directly to dates without calendar or locale parsing.

**PERF-1.27** While local sidebar repository paths, worktree identities, paths, branches, pins, membership, order, and resolved default branches are unchanged, the application shall reuse folder ancestry and labels while projecting current row content and display order.

**PERF-1.28** When local sidebar metadata inputs change or a repository is removed, the application shall invalidate the affected cached metadata and preserve the uncached projection's labels, folders, identities, membership, and ordering.

**PERF-1.29** While a working agent's status pulses, the application shall animate the pulse without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.

**PERF-1.30** When a key press reaches a pane that is already visible, the application shall neither resynchronize the pane's grid nor un-occlude or repaint it; when a key press reaches a pane not yet marked visible, it shall un-occlude the surface and resynchronize the pane's grid without a redundant full repaint.

**PERF-1.31** While the main thread is busy, the application shall still forward a paged terminal's typed input to its zmx stream, so keystrokes never wait for a main-thread turn.

**PERF-1.32** When a sidebar row is laid out again with an unchanged drag payload, the application shall reuse the row's encoded pasteboard data instead of encoding it again.

**PERF-1.33** While the main thread is busy, the application shall keep parsing a paged terminal's live output, so echo of typed input never waits for a main-thread turn.

**PERF-1.34** While agents work and nothing the sidebar shows changes, the application shall not lay the sidebar's worktree column out again, so the main thread stays free for keyboard input.

**PERF-1.35** While a pull request's CI checks are pending and Reduce Motion is off, the application shall animate the pending indicator without a SwiftUI update or layout pass per frame, so the main thread stays free for keyboard input.

**PERF-1.36** While the main thread is busy, a local terminal using the legacy PTY fallback shall still forward typed input to its PTY in order without waiting for a main-thread turn.

**PERF-1.37** When key presses reach an already-awake local worktree while no new worktree has been suspended, the application shall record input wake admission without scanning AppState worktrees or publishing unchanged sleep paths.

**PERF-1.38** While only one local worktree's live inputs change, the sidebar row projection cache shall re-project only the affected worktree and produce rows identical to the uncached projection.

**PERF-1.39** When the Mac builds a map of terminal history, the application shall decode captured scrollback rows off the main thread so typing can continue.

**PERF-1.40** When multiple Ghostty wakeups arrive before the main queue drains, the application shall schedule one deferred tick.

**PERF-1.41** When several pane records describe the same live provider thread, the application shall query its activity once per sweep.

**PERF-1.42** When warm terminal panes exceed the pane budget, the Mac shall evict the least recently used worktree outside open windows.

**PERF-1.43** When an origin-ref follow-up discovers the newly created pull request, the application shall skip subsequent retries for that branch.

**PERF-1.44** While the HEAD and upstream commit IDs stay fixed, recurring Git polls shall reuse committed counts for up to ten minutes and still read working-tree status.

**PERF-1.45** While a Mac terminal window is occluded, the application shall keep its renderer hidden through focus and layout changes and repaint a selected pane when the window is exposed.

**PERF-1.46** When estimated background renderer bytes exceed the warm cache budget or macOS signals memory pressure, the Mac shall evict background surfaces while protecting presented worktrees.

**PERF-1.47** While a warm local pane is hidden, its renderer shall pause history prefetch and resume from its checkpoint when shown.

**PERF-1.51** When Codex cannot confirm a registered thread, the Mac shall back off probes for that thread while continuing to check other live threads.

**PERF-1.52** While a Codex registration file is unchanged, the application shall reuse its decoded record and observe replacements and removals on the next scan.

**PERF-1.53** When Codex thread activity is queried, the Mac shall use the verified Unix socket directly.

**PERF-1.60** When a Mac sidebar stops referencing a drawing revision, the application shall release its image and discard a pending reply for that revision.

**PERF-1.61** When launch publishes retained contexts in the background, the application shall preserve a newer snapshot published by the current host.

**PERF-1.62** When a discovered project icon file changes, the Mac shall refresh that project's thumbnail without waiting for the discovery fallback.

**PERF-1.63** When a repository leaves the Mac's state, the application shall drop its cached project icon, so icons do not accumulate over a long session.

**PERF-1.64** When the recurring branch poll parses Git ref output, the application shall scan UTF-8 delimiters and preserve branch order, names, dates, upstreams, tips, and the default branch.

**PERF-1.65** When SwiftUI updates a native status pulse with the same rendered content, the application shall retain the hosted root and apply the next content change.

**PERF-1.66** When the Mac projects the selected local worktree after the sidebar, the application shall reuse the sidebar's metadata and row caches.

**PERF-1.67** While the sidebar projection inputs stay unchanged, the application shall reuse its merged rows, counts and sections and build each distinct row context at most once.

**PERF-1.68** When the headless host refreshes a non-shallow repository, it shall reuse the combined remote-branch ref snapshot and commit-derived stats cache across unchanged tips instead of probing each worktree's upstream ref or recounting unchanged commits.

**PERF-1.69** When PinnedHostStore reads an unchanged store file, the application shall serve lookups from a stat(2)-validated in-memory cache without re-reading disk and shall immediately reload when the file changes externally.

**PERF-1.70** When SSHUserAuthDelegate handles a public-key auth request on a cold TrustedPeerStore cache over a live NIO event loop, the host shall execute the blocking store lookup off the event loop and serve subsequent warm lookups from cache without disk reads.

**PERF-1.71** While a host is already live in MultiHostFeedState, when a single-host delta updates rows with unchanged identities and relay depths, the application shall update deliveries in-place without a full multi-host rebuild and short-circuit identical frames.

**PERF-1.72** While a paired host remains live in MultiHostFeed, subsequent panes-state deltas from that host shall not invalidate observers of liveHostIDs, and state-change callbacks shall debounce rapid deltas.

**PERF-1.73** When RemoteWorktreeRelayRouter promotes snapshots across repeated projections or single-host updates, the application shall memoize HMAC-SHA256 relay aliases and reuse cached promoted rows for unchanged hosts, evicting a host's caches when it disconnects.

**PERF-1.74** When ProjectIconCache processes a fetched icon, the application shall verify its SHA-256 revision and encode its thumbnail off @MainActor and report needsLoad as false once resolved.

**PERF-1.75** When WorktreeDrawingCache caches a remote PNG, the application shall decode and re-encode it off @MainActor, and when caching a locally rendered SVG PNG, it shall store the bytes directly without redundant ImageIO re-encoding.

**PERF-1.76** When DiskRevisionCache writes entries within its capacity, the application shall avoid scanning the cache directory on every write while still evicting the oldest entries once capacity is exceeded.

**PERF-1.77** When RemoteMacsModel.notificationProjectIdentity resolves a notification whose project icon revision is already cached in ProjectIconCache, the application shall return the cached thumbnail without sending a remote icon RPC.

**PERF-1.78** When RemoteMacConnectionRegistry loads a missing HostSnapshotCache resume seed, it shall read off @MainActor and cache the negative hit until a seed is cleared or recorded.

**PERF-1.79** When SidebarHostController loads remote SVG worktree drawings, it shall render locally and cache the PNG without redundant re-encoding, and skip already-cached revisions on subsequent refreshes.

**PERF-1.80** When TrustedPeerStore reads an unchanged store file, the application shall serve lookups from a stat(2)-validated in-memory cache without re-reading disk and shall immediately reload when the file changes externally.

**PERF-1.81** When CodexAppServerClient queries sleep activity for an active thread, the application shall query thread/read with includeTurns set to false first and return busy without downloading full turns, falling back to includeTurns set to true only when lightweight checks do not establish activity.

**PERF-1.82** When concurrent Codex activity queries target the same socket path, expected cwd, thread ID, and turn scope, the application shall coalesce them into a single in-flight RPC exchange while keeping distinct targets and scopes isolated.

**PERF-1.83** When sequential Codex activity queries target the same verified Unix socket, the Mac shall reuse the initialized WebSocket connection after re-verifying socket identity and permissions, and shall reconnect transparently if the pooled connection closes.

**PERF-1.84** While ProjectWorktreeColumn displays more rows than fit in its scroll viewport, the application shall virtualize off-screen rows via LazyVStack rather than materializing every row, while preserving empty-space double-click and right-click behavior below short lists.

**PERF-1.85** On macOS, ProjectNavigationRail shall construct each project's context menu lazily at right-click time rather than evaluating it during SwiftUI view rendering, while preserving Move Up, Move Down, and project actions.

**PERF-1.86** While computing sidebar waiting and working counts or projecting incremental row updates with unchanged attention state, SidebarListProjection shall skip context construction for non-waiting rows, compute working counts directly without full activity-item allocations, and reuse unchanged row contexts from the previous projection.

**PERF-1.87** While an AgentStatusPulse view's content and environment are unchanged, the application shall reuse its hosted root for Equatable content and cache measured sizes across repeated identical layout proposals.

**PERF-1.88** When Graftty configures a macOS window (main workspace, file preview, Settings, Team Activity Log, or dictation hint panel), the application shall disable AppKit persistent UI restoration (`isRestorable == false`) and register `NSQuitAlwaysKeepsWindows` as `false` without affecting saved `WindowFrameTracker` frame restoration or frame-change tracking.

**PERF-1.89** When HostSnapshotCache persists host snapshots and resume seeds, the application shall encode JSON outside the file lock, reuse encoded WorktreePanes bytes across snapshot and resume writes when unchanged, coalesce rapid per-host background writes, and cancel pending writes when the host is removed.

**PERF-1.90** While kqueue vnode monitoring is attached to the team inbox or its parent directory, TeamInboxObserver shall relax its polling backstop cadence while preserving immediate vnode delivery and fast fallback polling whenever vnode monitoring is unavailable.

**PERF-1.91** When multiple callers query ZmxLauncher.liveSessionNames() concurrently or within its short TTL window, the application shall coalesce concurrent probes into a single zmx list invocation, serve fresh cached results without spawning, and immediately invalidate the cache on local session create or kill.

**PERF-1.92** When SidebarAttentionStorage persists attention changes asynchronously, it shall serialize background encodes so at most one encode runs at a time and coalesce mutations that arrive while an encode is in flight into a single trailing persist of the newest state.

**PERF-1.93** When capturing an OriginRefStateFingerprint, the application shall hash refs/remotes/origin (using nested directory traversal), packed-refs, and reftable metadata without walking logs/refs/remotes/origin, and shall fail open (return nil) on transient .lock files or when loose origin refs exceed the fail-open entry threshold.

**PERF-1.94** When SpawnedSubprocess reaps an exited child in collectExit(), it shall clear running under its lock before calling waitpid and release the lock across waitpid so concurrent isRunning and signal checks never block while still preventing signals to a reaped PID.

**PERF-1.95** When saving AppState with cold worktree payloads (ManagedAgent records, WorktreeBrief checkpoints, WorktreeDrawing SVG, or populated WorkspaceLayout), the application shall externalize unchanged cold payloads into sidecar files, seamlessly migrate inline state.json records, preserve inline wire/paired encoding, skip re-encoding unchanged cold sidecars across subsequent saves, and fence saves if a sidecar is unreadable.

**PERF-1.96** When Mac worktrees present hidden tabs, zoomed-out splits, Chat tabs, or minimized or occluded windows, the application shall exclude hidden and non-terminal slots from visible terminal rendering and suppress minimized or occluded window renderers while keeping unfocused visible splits rendering.

**PERF-1.97** When a GrafttyMobile UITerminalView detaches from its window while retained in memory, the application shall mark the native surface occluded so libghostty pauses rendering while continuing to parse incoming bytes, and when the view reattaches it shall restore visibility and present the latest frame promptly.

**PERF-1.98** While a terminal surface receives burst output, libghostty shall coalesce redundant frame rebuilds and layer updates while keeping parsing immediate, guaranteeing the final frame appears when output stops, preserving synchronized updates (DEC mode 2026), suppressing draws while hidden, and rendering immediately for interactive input and reveal.

**PERF-1.99** While remote terminal input is arriving, the Mac host shall hold one latency-critical user-initiated activity that allows idle system sleep and release it after five seconds without input.

**PERF-1.100** When rows change height, rows are removed, or the Mac sidebar resizes with legacy scrollers, the application shall settle layout for both short and overflowing worktree lists.

**PERF-1.101** When one worktree's index changes, the headless host shall recompute only that worktree's status instead of rescanning every worktree and ref in its repository.

**PERF-1.102** While no repository change is reported or found, the headless host shall sweep refs and running worktrees about every fifteen seconds and closed worktrees about every two minutes, and it shall refresh a worktree once when it closes.

**PERF-1.103** While one or more remote terminal sessions are attached on a Mac host, the host shall hold one user-initiated activity allowing idle system sleep to prevent App Nap and timer coalescing across local and relayed terminals, trigger the latency-critical burst on attach and interactive traffic before PTY dispatch, and release the attachment activity when the last remote terminal detaches.

**PERF-1.104** When WebServer accepts a client TCP connection, it shall enable TCP_NODELAY on the child socket so back-to-back WebSocket terminal and control frames do not stall behind Nagle and delayed ACK.

## PORTS — PORTS

### PORTS-1.x

**PORTS-1.1** While a pane is registered, memory pressure is normal, and either the Mac application is active or a remote observer is connected, the application shall scan its process subtree's TCP listening sockets every two seconds, pausing inactive scans when no remote observer is attached and resuming immediately when the application becomes active or a remote observer connects.

**PORTS-1.3** Tick during in-flight scan is dropped (single-flight invariant)

**PORTS-1.4** Lsof failure leaves snapshot empty

**PORTS-1.5** When scanning worktree ports, the application shall exclude established connections, UDP sockets, regular files, and port zero from the listening port list.

**PORTS-1.6** The application shall bound each `lsof` port-scan subprocess with a 5-second timeout, and if that timeout expires, then the application shall treat the scan as an lsof failure so the next tick can scan again.

**PORTS-1.7** When no registered pane has a resolved shell PID, the scanner shall skip process and socket enumeration.

**PORTS-1.8** While scanning macOS panes, the application shall discover TCP IPv4 and IPv6 listening sockets owned by the requested process subtree in-process via libproc without spawning lsof, excluding non-listening, non-TCP, and port-zero sockets and ignoring inaccessible or exited PIDs.

**PORTS-1.9** While multiple panes await shell PID resolution, the application shall batch their live-session lookup into one pass per tick and apply bounded backoff to persistently unresolved panes while immediately retrying on re-registration or on-demand port refresh.

### PORTS-2.x

**PORTS-2.1** Same PID with IPv4 + IPv6 binds on same port collapses to one binding

**PORTS-2.2** Single IPv4 loopback listener becomes one .loopback binding

**PORTS-2.3** Forked workers collapse to one binding with lowest PID

### PORTS-3.x

**PORTS-3.1** While the selected worktree's panes listen on ports, the application shall show one chip per port in the header, covering every pane, and collapse extras into a menu.

**PORTS-3.2** PortChip icon name is `personalhotspot` for .loopback, `globe` for .lan

**PORTS-3.5** When the user clicks a local `PortChip`, the application shall open `http://localhost:<port>/` via `NSWorkspace.shared.open`.

**PORTS-3.6** When a local `PortChip` is hovered, the application shall display a tooltip reading `Open http://localhost:<port>/`.

**PORTS-3.7** When a `PortChip` renders a port number, the application shall display the digits without locale grouping separators (e.g., `:8080`, not `:8,080`).

### PORTS-4.x

**PORTS-4.1** Registered pane with no listeners produces empty bindings

**PORTS-4.2** Unregister drops the snapshot

**PORTS-4.3** When a pane is dragged to another worktree, the application shall preserve its registration and binding snapshot (`PaneSlotID` is stable).

**PORTS-4.4** Tick clears bindings when previous scan had them but new scan has none

**PORTS-4.5** When a pane is registered before its shell PID can be resolved (e.g., the zmx daemon log has not yet written the `pty spawned` line), the application shall record the pane as pending and re-attempt resolution on scan ticks with bounded backoff for persistently absent sessions until it succeeds; once resolved, the pane shall begin participating in scans.

**PORTS-4.6** If a pane is unregistered or its shell is replaced during a port scan, then the application shall discard that scan's obsolete bindings and shall not restore the removed registration.

**PORTS-4.7** If a pending pane is unregistered and registered again while its PID is resolving, then the application shall discard the old resolution and resolve the new registration independently.

**PORTS-4.8** If a pane session changes during asynchronous port registration, then the application shall discard the obsolete session result without restoring a destroyed pane or invalidating a replacement shell.

**PORTS-4.9** If a pane lifecycle, launcher, or query changes during port PID resolution, then the application shall discard the late result before updating the PID cache or port registration.

**PORTS-4.10** When one port PID consumer cancels, the application shall discard that consumer's result without cancelling the shared live-session query needed by other panes.

**PORTS-4.11** When an initial port PID query is invalidated or its renderer is evicted, the application shall retain pending discovery and resolve the pane on a subsequent scan tick.

### PORTS-5.x

**PORTS-5.1** When a worktree publishes listening ports, the application shall combine its pane process bindings, deduplicate by port, sort numerically, and exclude bindings from other worktrees.

**PORTS-5.2** When a worktree snapshot includes listening ports, the application shall preserve their process names, bind scopes, and listener addresses on the wire and treat absent ports from older hosts as an empty list.

**PORTS-5.3** While a worktree report popover is displayed, the application shall show each discovered listening port with its process name and a separate browser action without opening a terminal or acknowledging attention.

**PORTS-5.4** When an iPhone or iPad user taps a worktree port, the application shall request approval for that worktree's listener and open the returned URL in the paired host browser through the authenticated connection.

**PORTS-5.5** If a worktree port is stale, denied, or belongs to a relayed Mac without a browser route, then the application shall report the failure and shall not open a URL on the wrong host.

**PORTS-5.6** When a worktree process listens only on a specific host interface, the application shall retain that listener's address for opening the port rather than assume localhost.

**PORTS-5.7** When opening a worktree port, the application shall refresh discovery before resolving the listener and reject ports whose processes stopped after the last published snapshot.

**PORTS-5.8** When different worktrees listen on the same port on separate IPv4 and IPv6 addresses, the application shall preserve each listener's exact address so opening one worktree cannot resolve to the other.

**PORTS-5.9** While a running worktree retains its pane sessions after restoration or surface eviction, the application shall continue discovering its listening ports independently of whether its terminal views are loaded.

**PORTS-5.10** When restoring an unselected worktree whose pane session is absent, the application shall exclude historical shell PIDs from port discovery until a live session is confirmed.

**PORTS-5.11** While resolving restored pane ports, the application shall share live-session queries across panes and perform those queries off the main actor.

**PORTS-5.12** When a pane's daemon log lacks a shell-spawn record, the application shall resolve its shell PID from the live daemon session listing and discover its listening ports.

**PORTS-5.13** When the host browser loads a worktree URL, the application shall send WebKit's HTTP request through the paired host's authenticated tunnel and render the host's response.

**PORTS-5.14** When a host browser sign-in page redirects to its loopback OAuth callback, the application shall load the provider on the phone and forward the unchanged callback path and query through the paired Mac.

**PORTS-5.15** When a terminal offers an OAuth authorization URL with one HTTP(S) loopback redirect, the application shall preserve the authorization and callback URLs and reject ambiguous or non-loopback redirects.

**PORTS-5.16** When preparing a worktree sign-in browser, the host shall resolve its callback only from that worktree's live listeners and preserve the listener's address.

**PORTS-5.17** When a paired device requests worktree OAuth sign-in, the host shall grant temporary browser approval only after resolving the callback listener and shall honor disabled or loopback-only tunnel permissions.

**PORTS-5.18** When a mobile user opens an OAuth terminal link, the application shall route its exact URL through the originating pane browser without a separate sign-in action or stale menu targets.

**PORTS-5.19** While a mobile worktree port row or host browser toolbar is displayed at a compact width, the application shall retain the link and navigation controls while truncating long process and host names.

**PORTS-5.20** While resolving worktree ports, the application shall use shared live-session queries off the main actor without reading historical daemon logs.

**PORTS-5.21** When pane port metadata is sent, the application shall preserve session-scoped bindings and safe loopback targets while decoding older snapshots without port metadata.

**PORTS-5.22** While scanning Linux panes, the application shall discover only TCP listeners owned by the requested process subtree from procfs without requiring lsof, ignoring missing processes and unowned sockets.

**PORTS-5.23** When listener rows are collapsed, the application shall retain a reachable IPv4 or IPv6 loopback target and shall not invent a loopback route for a specific LAN address.

**PORTS-5.24** When a pane is removed or its shell PID changes during port discovery, the application shall discard the old scan rather than publish stale listeners.

**PORTS-5.25** While a headless pane is running, the application shall discover listeners from its current zmx shell subtree, publish them under its session name, retry missing PIDs, and clear bindings when the session closes or its PID disappears.

**PORTS-5.26** When a paired host allows port tunneling, a local port forward shall relay raw TCP bytes and close sockets when stopped or its parent disconnects.

**PORTS-5.27** If a host denies tunneling, local port forwarding shall fail before exposing a listener without bypassing host authorization.

**PORTS-5.28** When a forwarded TCP destination finishes a finite response, the application shall deliver all queued bytes before reporting EOF to the local client.

**PORTS-5.29** When SSH upload writes fail with EOF after response reads, the TCP bridge shall drain the queued response before closing.

**PORTS-5.30** While a TCP bridge drains queued bytes after SSH closes, its tunnel capacity slot shall remain reserved until the TCP connection terminates.

**PORTS-5.31** When opening a remote worktree port, the application shall forward only a currently advertised listener belonging to that pane on the directly connected host.

**PORTS-5.32** When Linux setup enrolls a Mac, the application shall permit loopback port forwarding while preserving an existing explicit tunnel denial.

**PORTS-5.33** When the host changes a paired device's port permission, the application shall persist that permission, clear endpoint approvals, and close its existing connection only after a successful update.

**PORTS-5.34** If a peer's authenticated identity or permissions change before SSH registration completes, then the application shall close the stale connection while preserving connections whose only changes are descriptive metadata.

**PORTS-5.35** When worktree port metadata crosses a host connection, the application shall preserve both mobile listener addresses and session-scoped forwarding targets, including legacy bindings without a listener address.

**PORTS-5.36** When a Mac Graftty pane invokes open with one HTTP(S) URL, the application shall route it through the pane owner without falling back after a routing failure, and shall preserve native open arguments outside a pane or for other invocations.

**PORTS-5.37** When a new HTTP or HTTPS URL is offered by the mobile user's focused owned pane, the application shall open it once in the phone's browser without starting host Chrome, and shall ignore offers from other panes, devices and followers.

**PORTS-5.38** When a remote open offer crosses a host connection, the application shall preserve its originating pane session and the paired device meant to open it, and decode older offers without those identities as unspecified.

**PORTS-5.39** When a pane opens a resource after changing directory, the application shall resolve its originating worktree from the pane session and reject an unknown session instead of opening on another device.

**PORTS-5.40** While a mobile resource preview is busy, the application shall defer new sign-in offers until presentation is available and retain consumption across pane focus changes.

**PORTS-5.41** When a Mac pane launches a wrapper-managed Codex TUI and an installed browser-hook TUI matches its native Codex version, the application shall route HTTP(S) TUI browser URLs through the pane's Graftty helper, retain the original app-server binary, and use the original TUI outside a pane or after a version mismatch.

**PORTS-5.42** When a wrapper-managed browser-hook Codex TUI offers an authorization URL, the application shall send the unchanged URL and pane session through Graftty open while its app-server continues to run the original native Codex binary.

**PORTS-5.43** When the mobile Open control has one HTTP or HTTPS resource offer, the application shall open that offer directly, and shall retain the resource menu for files or multiple offers.

**PORTS-5.44** When browser-hook Codex builds share a cache directory or output directory, the application shall serialize access to shared build artifacts and published executables.

**PORTS-5.45** When an already patched Codex source tree is supplied, the patch tool shall reject repeated application without modifying source and preserve successful patch validation.

**PORTS-5.46** When successive TUI browser handoffs overlap, the application shall enqueue them without blocking the TUI and preserve submission order even when the first helper stalls.

**PORTS-5.47** When a local port forward has no active connections for its idle interval, the application shall close its listener without closing the SSH transport.

**PORTS-5.48** When the mobile host browser configures its proxy, the application shall route loopback domains and the selected private origin through the authenticated host tunnel.

**PORTS-5.49** When a direct TCP tunnel uses a localhost name, the application shall connect only to numeric loopback addresses and shall support listeners on either IP family.

**PORTS-5.50** When a mobile user chooses Open Link for a loopback terminal URL, the application shall ask the originating pane to open the unchanged URL on this device, and shall neither hand it to the browser app nor open it on the host.

**PORTS-5.51** When chat renders Markdown or plain HTTP(S) loopback links, the application shall retain the complete URL for activation and avoid fetching local resources during rendering.

**PORTS-5.52** When a user activates a link, the application shall treat HTTP(S) links to localhost, a name that ends in .localhost, ::1 or any 127.0.0.0/8 address, in any form that browsers read as one of these, as links to the agent's host, match localhost and those names to that host's loopback listeners and a numeric address only to a listener at that exact address, and preserve the original URL separately from its authorized listener.

**PORTS-5.53** When a direct route is available for a relayed link, the application shall prefer a unique match for the origin device and stable worktree identity.

**PORTS-5.54** If the source is unavailable or its port is denied or mismatched, then the application shall stop without opening a browser on another host.

**PORTS-5.55** When the mobile application opens a localhost link from an agent reached through another Mac, the application shall serve the original page and relative requests through the exact approved listener with isolated browser storage.

**PORTS-5.56** When a Mac opens a remote localhost page with a conflicting viewer port, the application shall route both the page and relative requests through the approved SSH listener without contacting the viewer.

**PORTS-5.57** When the user opens a localhost link from an agent in host Chrome, the application shall preserve the original authority and recheck authorization for only its pinned listener.

**PORTS-5.58** When an agent link specifies a numeric localhost address, the host shall filter listeners before deduplication and reject mismatched or protected ports before granting approval.

**PORTS-5.59** When a mobile link comes from a relayed pane, the application shall use the paired origin and its corresponding session even if the delivering host advertises the same project and port.

**PORTS-5.60** If a relayed agent pane has changed assignments or stopped, then the application shall refuse the link even when the pane ID still matches.

**PORTS-5.61** When only the relay is reachable, the application shall authenticate the paired viewer at the pinned origin and load the page and relative requests there without contacting either conflicting listener.

**PORTS-5.62** When a relayed agent link needs an occupied device port, the mobile application shall fail before navigation, and when the port is free it shall load only the origin in isolated storage.

**PORTS-5.63** If only a relay has a live mobile feed, then the application shall require a single saved origin and a current agent alias and prefer the direct feed when it returns.

**PORTS-5.64** When validating a one-hop agent route, the application shall reject missing, ambiguous, mismatched or stale pane and worktree identities.

**PORTS-5.65** When the user moves from host Chrome back to the device after opening a localhost link from an agent, the application shall open localhost pages only from the server the host checked for that link.

**PORTS-5.66** When a localhost link from an agent opens on the device, the application shall load its original URL in Safari, forward only that page's port to the listener the host checked, treat a sign-in callback in the URL as data, and not start host Chrome.

**PORTS-5.67** If the device cannot open a localhost link from an agent, then the application shall show why and shall start host Chrome only after the user chooses it, offering that choice only while the user controls the link's pane and its host can pin the checked listener.

**PORTS-5.68** When the user chooses the host for a localhost link, the application shall open it in host Chrome without opening it on the device; if that host cannot open it, then the application shall say why.

**PORTS-5.69** While a localhost link from the terminal is open in the device's Safari, the application shall keep it open when the pane's connection is suspended; if the page came through another Mac, then the application shall close it.

**PORTS-5.70** When a user opens a link to localhost, ::1, a 127.0.0.0/8 address or an address that means something else on each machine from the terminal’s Open Link action, its action naming the host, or Chat, the application shall find the pane's worktree in its host's latest report at that moment, so the link opens the same way from an iPhone terminal and an iPad pane.

**PORTS-5.71** If a localhost link uses a numeric address that the device does not have, then the application shall say that the device cannot open pages at that address and offer host Chrome with the listener at that address; if the agent is reached through another Mac, then the application shall say only that the link could not open.

**PORTS-5.72** When a user opens a localhost link in an iPad pane that is not focused, the application shall focus the pane and open the link on the first try; if this device does not control that pane, then the application shall explain why instead of opening the link.

**PORTS-5.73** If a user opens a localhost link from a terminal whose pane is missing from its host's latest report, then the application shall say so rather than ask the user to take control of the pane.

**PORTS-5.74** When graftty open runs in a pane, the host shall either open the resource itself or store it for the device that controls the pane, never both, and shall mark a stored offer with that device's current turn at the pane.

**PORTS-5.75** If graftty open names an address that the device controlling the pane can't open, then the host shall refuse it without opening it and explain the address, asking for localhost in place of 0.0.0.0 or [::].

**PORTS-5.76** When a paired Mac asks its host to open a link instead, the host shall open only an unexpired link that was offered to that Mac from a pane it still controls.

**PORTS-5.77** The application shall track each offer addressed to this device in exactly one state: missed, refused, opening, opened, failed or handled earlier.

**PORTS-5.78** When a host lists offers, the application shall open an offer only if it is addressed to this device, is not a native preview, comes from a pane that this device controls now, was made during its current turn at that pane, and could not have waited longer than a minute; the application shall open each offer at most once.

**PORTS-5.79** If an offer arrives while this device doesn't control its pane, then the application shall leave it unopened, including after this device regains control.

**PORTS-5.80** If an offer from this device's current turn at a pane may have waited longer than a minute, such as while its host was slow to list it, then the application shall not open it on arrival, and shall say so once with a way to open it here or, for a link, on the host; the application shall stay silent about offers from an earlier turn.

**PORTS-5.81** The application shall remember which offers it dealt with, across launches, for as long as their hosts list them and 16 minutes longer, whatever the system clock says, and shall remember no new offers from a host while it has 512 of that host's, where an offer from an earlier launch counts once its host lists it again.

**PORTS-5.82** When this device opens an offer, the application shall use the default browser for a public page, the host at the exact offered address for a localhost page, including any name that ends in .localhost, an approved forward of the return address for a sign-in page, and a download for a file, and shall refuse a page whose return address it can't forward.

**PORTS-5.83** When this device downloads an offered file, the application shall name the copy so that it stays in its own folder, is visible, and shows its real extension.

**PORTS-5.84** While this device controls a pane on a directly connected host, the application shall list that worktree's offers every 3 seconds, one listing at a time per host; when it controls no pane there, the application shall send no listings.

**PORTS-5.85** If one host is slow or fails to list its offers, then the application shall keep opening offers from other hosts.

**PORTS-5.86** When an offer opens, the application shall save that it was dealt with before opening it, so that neither a later listing nor a relaunch opens it again.

**PORTS-5.87** When a sign-in link arrives, the application shall have the host approve its return address, forward that address, and only then open the link in the default browser.

**PORTS-5.88** If this device's turn at a pane ends while an offer from it is opening, then the application shall stop, close any port it forwarded, and neither open the offer nor show an error.

**PORTS-5.89** If an offer can't open, then the application shall show why once, one failure at a time, and shall open the offer again only when the user chooses Try Again or, for a link, chooses to open it on the host.

**PORTS-5.90** If the user asks to open a failed offer again after this device lost control of its pane, then the application shall ask them to take control instead of opening it.

**PORTS-5.91** When this device opens a sign-in page for a host, the application shall forward exactly the return address's port, on loopback only and at each address that localhost names, to the return address the host approved.

**PORTS-5.92** If this device can't use a sign-in page's return port, then the application shall say whether something on this device is using it, another sign-in or page is using it for a different address, the system reserves it, or the sign-in was cancelled, and shall not forward another port.

**PORTS-5.93** When a sign-in page's return address was last used a minute ago, its host's 15-minute approval ends, or the host disconnects, the application shall stop forwarding that address.

**PORTS-5.94** While this Mac controls attached panes of a directly connected Mac, the application shall count each of them, hidden or visible, with its current turn as controlled, and shall stop counting it when another display takes control or the pane closes.

**PORTS-5.95** While a pane reaches this Mac through another Mac, the application shall not list offers for it.

**PORTS-5.96** When an offered file arrives, the application shall save it as a quarantined private copy that replaces no other file, and open it in its default app after the checks that graftty open makes on a local file.

**PORTS-5.97** If an offered file is an app, a script or another type that graftty open refuses, or is larger than 20 MB, then the application shall not open it, and shall say why for a refused type.

**PORTS-5.98** If an offered localhost page can't open because Google Chrome is missing or the page doesn't reach its server, then the application shall say which; once the page has reached its server, later failures shall not be reported.

**PORTS-5.99** The application shall accept at most 10 new links and files from one listing and 20 from one host in 5 minutes, and at most 512 remembered offers for each host; it shall leave the rest unopened for good, and shall show at most one message about offers over the first two limits for each host in 5 minutes.

**PORTS-5.100** When the application shows what a host said went wrong, it shall show one line of at most 200 characters without control or text-direction characters.

**PORTS-5.101** If a host answers a listing with an error, then the application shall ask again after 30 seconds, except that it shall not ask a host that doesn't support listing again until its control there changes.

**PORTS-5.102** The application shall open at most 4 offers from one host at the same time, and shall ask first about an offer that waited longer than a minute for its turn.

**PORTS-5.103** While files from other hosts are open in their default apps, the application shall keep the 20 newest copies and any opened in the last 10 minutes, and shall delete the others; when it launches, it shall delete copies that are more than a day old.

**PORTS-5.104** If this Mac's device identity can't be read when it first controls a pane, then the application shall log it and try again every 10 seconds while it controls a pane.

**PORTS-5.105** When a link or endpoint names a numeric host, the application shall read it as browsers do before applying any address rule: an IPv4 address as one to four decimal, octal or hexadecimal parts, and an IPv4-mapped IPv6 address as its IPv4 address; it shall reject a host whose last part is a number if the host isn't a valid IPv4 address, and shall otherwise use the name's ASCII form, however its characters are encoded.

**PORTS-5.106** If a link from an agent on another host names an address that means something else on each machine, such as 0.0.0.0, a link-local address or a cloud metadata address, in any form that browsers read as one, or has no host that can be checked, then the application shall refuse it with an explanation, suggest localhost in place of 0.0.0.0 or [::], and never open it in this device's browser.

**PORTS-5.107** If a host offers more than this device has room to remember, then the application shall say when that begins that nothing new from it opens until about 16 minutes after it stops, shall meanwhile leave its new offers unopened for good, and shall then open its offers again; while there is room to remember a new offer, the application shall not extend that time and shall repeat the message at most once every 5 minutes.

**PORTS-5.108** If a link that opens on the device or through its host names an address that means something else on each machine, then the mobile application shall say that the device can't open it, without connecting to the host.

**PORTS-5.109** When the user asks for help with graftty open, the CLI shall say which device opens links and files, that localhost means the host, that success means sent rather than opened, and that a file opened on another Mac is a temporary copy.

**PORTS-5.110** If an offer can't open while no window can show why, such as while Graftty is hidden, then this Mac shall ask for the user's attention and show the reason once a window can, and its terminals and connections shall keep working until then.

**PORTS-5.111** While the host's worktree list is unavailable, the application shall wait five seconds for it before it connects for a localhost link, then open the link, or say that the host is disconnected and offer to try again.

**PORTS-5.112** When a localhost page opens on the device again, the application shall first ask the host to check its server again; if the host refuses a link from an agent, then the application shall show the reason and shall not offer the host.

**PORTS-5.113** When a localhost page returns to its own port under another localhost address, the application shall forward that port once instead of reporting that the port is in use.

**PORTS-5.114** If this device can't forward every port that a page needs, then the application shall give the reason for the port that failed and name only that port.

## PROJECT — PROJECT

### PROJECT-1.x

**PROJECT-1.0** Each repository entry shall record whether its on-disk path is tracked by git.

**PROJECT-1.1** While a repository is not git-tracked, the application shall hide Add Worktree and Delete Worktree from its context menus.

**PROJECT-1.2** While a repository is not git-tracked, the application shall skip PR-status, remote-branch, and git-status polling for it.

**PROJECT-1.3** When the user selects Initialize Git Repository on a non-git repo's row, the application shall run `git init` + `git commit --allow-empty`, set `isGitTracked` to true, and rediscover its worktrees via `git worktree list --porcelain`.

**PROJECT-1.4** When WorktreeDiscovery.discover is invoked with a non-git-tracked repository, the application shall return exactly one synthesized DiscoveredWorktree with path equal to the repo path and branch \

**PROJECT-1.5** When decoding a repository entry that lacks the isGitTracked key, the application shall default it to true so pre-feature state.json blobs load unchanged.

**PROJECT-1.6** When a local Git repository is registered, the application shall discover its worktrees and default branch without requiring or creating a commit.

**PROJECT-1.7** When a project is registered through a linked worktree or a symlink, the application shall register the canonical repository once and preserve existing project and pane state on repeated additions.

**PROJECT-1.8** If a project path is missing, is a file, or is not in a Git repository, then project registration shall return an actionable error without initializing Git or changing app state.

**PROJECT-1.9** When graftty project add receives a relative path, the CLI shall resolve it against the caller working directory and register it through the running app without requiring a tracked caller worktree.

**PROJECT-1.10** If the running app is unavailable or does not support project registration, then graftty project add shall fail before sending an addition and explain how to start or update the app.

**PROJECT-1.11** When the Mac app accepts a project addition, the application shall update its shared project model and persist the registration before replying, including when no window is open.

**PROJECT-1.12** When the Mac app registers a Git project, the application shall install repository watchers so external worktree additions update the shared project list without restarting the app.

**PROJECT-1.13** When a registered repository receives its first commit and an external branch switch, the application shall update its branch in the shared project model without restarting.

### PROJECT-2.x

**PROJECT-2.1** When the Open on GitHub…/Open on GitLab… context-menu item is chosen, the application shall open https://<host>/<owner>/<repo> in the default browser.

**PROJECT-2.2** If a repo has no origin remote or the origin's provider is unsupported, then the application shall omit the forge item from the repo context menu.

**PROJECT-2.3** While a repo's origin resolves to a supported forge, the repo context menu shall include an Open on GitHub…/Open on GitLab… item opening the project URL.

**PROJECT-2.4** When origin detection resolves a repo's origin remote, the application shall publish the resolved HostingOrigin in PRStatusStore.originByRepo, omit repos whose detection returns nil, and prune entries for repos removed from the model.

### PROJECT-3.x — Project icons and navigation preferences

**PROJECT-3.1** When a project has no valid supported icon, the application shall fall back to stable initials without accepting malformed image data.

**PROJECT-3.2** When a project icon override or manual project order is saved, the application shall retain it across relaunches and decode older application state without those settings.

**PROJECT-3.3** When an icon file is read, the application shall reject nonregular files and read no more than the supported image byte limit.

**PROJECT-3.4** When discovering a project icon, the application shall prefer valid favicons and app icons, then search project asset directories for supported images containing logo in their filename before falling back to initials.

**PROJECT-3.5** When a project icon has colored pixels, the application shall derive a stable accent from the icon for tinted Attention cards and project initials.

### PROJECT-4.x

**PROJECT-4.1** When hosts publish projects with equal origin keys, the application shall show them as one project, keeping projects without a key separate and every project's rows visible.

**PROJECT-4.2** When a host publishes a repository's origin key, the application shall derive it from the normalized origin, so equivalent remote URLs give equal keys and forks give different keys, and it shall exclude credentials.

**PROJECT-4.3** While the Mac sidebar shows projects from several hosts, the application shall list same-origin checkouts as one project with one rail badge total, keep the project selected when one of its hosts leaves, and show the rows of every host.

## SLEEP — SLEEP

### SLEEP-1.x

**SLEEP-1** If automatic sleep is disabled, a worktree is viewed, Keep Awake is enabled, or any activity evidence is unknown, then the application shall keep the worktree awake.

### SLEEP-2.x

**SLEEP-2** While a pane has unverified descendants, changed process identity, missing counters, or sustained CPU or disk activity, the application shall reset its automatic sleep inactivity window.

### SLEEP-3.x

**SLEEP-3** When automatic suspension fails or eligibility changes during suspension, the application shall resume only the processes it suspended and retain failed resumes for recovery.

### SLEEP-4.x

**SLEEP-4** When a sleeping worktree receives an interaction, the application shall serialize resume with suspension and verify process identity before sending SIGCONT.

### SLEEP-5.x

**SLEEP-5** If a process was already stopped, ownership changed, or recovery tracking cannot be persisted, then the application shall refuse automatic suspension.

### SLEEP-6.x

**SLEEP-6** When Graftty exits or recovery detects its recorded owner is gone, the application shall resume its identity-matching suspended processes without restarting terminal sessions.

### SLEEP-7.x

**SLEEP-7** When automatic sleep is configured, the application shall default to disabled with a fifteen-minute inactivity duration and persist each worktree's Keep Awake override.

### SLEEP-8.x

**SLEEP-8** While a verified task's process lifetime registration is live, the application shall keep its owning worktree awake even if the task detaches or produces no output.

### SLEEP-9.x

**SLEEP-9** If a wake or interaction arrives during eligibility rechecking, then the application shall cancel suspension before sending a stop signal.

### SLEEP-10.x

**SLEEP-10** When automatic sleep signals an isolated verified process, the application shall preserve its process identity and resume the same process on wake.

### SLEEP-11.x

**SLEEP-11** While a previously observed background process remains alive after reparenting, the application shall keep its original worktree awake until that process identity exits.

### SLEEP-12.x

**SLEEP-12** If the recovery helper is unavailable or suspension ownership cannot be verified, then the application shall keep the worktree awake without sending SIGSTOP.

### SLEEP-13.x

**SLEEP-13** When the owning application crashes, the independent recovery helper shall resume only its journaled process identities and remove completed recovery records.

### SLEEP-14.x

**SLEEP-14** When a remote terminal requests attachment, the host shall complete wake admission before starting either terminal transport and reject attachment if resume fails.

### SLEEP-15.x

**SLEEP-15** When automatic sleep evicts a pane's renderer, the application shall preserve its zmx session mapping, title, shell readiness, and existing Stop behavior.

### SLEEP-16.x

**SLEEP-16** If wake admission fails before native team-message delivery, then the application shall leave the message pending without contacting the provider.

### SLEEP-17.x

**SLEEP-17** If a deep-linked worktree cannot be resumed, then the application shall preserve the current selection and defer surface attachment.

### SLEEP-18.x

**SLEEP-18** When a remote viewer pane shares a local worktree path, the application shall admit viewer input without waking or registering the local host's processes.

### SLEEP-19.x

**SLEEP-19** If heartbeat storage fails after suspension, then the independent recovery helper shall still resume its journaled processes when the application exits.

### SLEEP-20.x

**SLEEP-20** When a Claude Stop or SubagentStop hook omits or malforms task or cron registries, the application shall report unknown provider sleep activity.

### SLEEP-21.x

**SLEEP-21** When a Claude hook reports any in-flight task or scheduled wakeup, the application shall report busy provider sleep activity.

### SLEEP-22.x

**SLEEP-22** When a Claude stop hook is already continuing from a stop hook, the application shall report unknown provider sleep activity.

### SLEEP-23.x

**SLEEP-23** When a Claude Stop or SubagentStop hook reports empty registries, the application shall retain unknown activity because stop hooks cannot confirm final top-level idle.

### SLEEP-24.x

**SLEEP-24** When a Claude prompt or tool hook runs, the application shall report busy provider sleep activity and shall treat unrecognized events as unknown.

### SLEEP-25.x

**SLEEP-25** When a team hook carries provider sleep activity, the application shall preserve the optional activity through notification encoding and decoding and decode older hooks without it.

### SLEEP-26.x

**SLEEP-26** When querying Codex sleep activity, the application shall enable experimental API access, validate the exact thread and cwd, and issue only read requests for that target.

### SLEEP-27.x

**SLEEP-27** When the exact Codex thread has an active turn, background terminal, active goal, queued prompt, or running subagent, the application shall report busy provider sleep activity.

### SLEEP-28.x

**SLEEP-28** If Codex lacks complete visibility of scheduled wakeups and subagents, then the application shall report unknown even when thread, terminal, goal, and prompt observations appear idle.

### SLEEP-29.x

**SLEEP-29** If a Codex activity query encounters unsupported methods, malformed responses, mismatched identity, transport failure, or timeout, then the application shall fail closed without selecting or mutating another thread.

### SLEEP-30.x

**SLEEP-30** While a recovery helper owns a journal's lifetime lease, the application shall refuse concurrent orphan recovery even if heartbeat storage is unavailable.

### SLEEP-31.x

**SLEEP-31** While a shell is executing a command, has scheduled or callback work, or lacks an identity-matching prompt boundary, the application shall keep that shell awake even if it has no child processes or terminal output.

### SLEEP-32.x

**SLEEP-32** When a hardware key is released after a fresh prompt, the application shall forward its release without invalidating the prompt's acknowledged input boundary.

### SLEEP-33.x

**SLEEP-33** When an attached remote terminal sends more input, the host shall renew input admission before forwarding bytes, even after a newer shell prompt was observed.

### SLEEP-34.x

**SLEEP-34** If a terminal closes while wake admission is pending, then the host shall discard delayed input without using its released descriptor or recording new uncommitted bytes.

### SLEEP-35.x

**SLEEP-35** When scoring automatic sleep candidates, the Mac shall enumerate the process table once for all eligible worktrees.

## SSH — SSH

### SSH-1.x

**SSH-1.5** While bulk terminal output is active, the application shall deliver interactive terminal bytes and the complete bulk stream over shared or isolated SSH connections.

**SSH-1.6** While forwarding terminal output over SSH, the host shall await each write of at most 16 KiB before sending the next, preserving byte and control-event order so other terminal channels can run between writes.

**SSH-1.7** When SSH terminal input passes the display-owner gate, the host shall preserve its authorization through the ordered PTY writer while keeping legacy input and rejected follower input outside that authorized path.

**SSH-1.10** When a transport latency probe reports percentiles, the application shall include the sample count and nearest-rank p50, p95, p99, and maximum latency without retaining terminal contents.

**SSH-1.13** When the Tailcat prototype connects a paired SSH client to a pinned host, the application shall preserve terminal byte order and contents.

**SSH-1.14** If the Tailcat prototype receives a mismatched SSH host key or an unpaired client key, then the application shall reject the SSH connection.

**SSH-1.15** When a pending Tailcat accept is cancelled, the application shall interrupt the accept and retain the listener for a subsequent authenticated connection.

**SSH-1.16** When a Tailcat peer closes, the application shall unblock pending SSH terminal receives and permit a fresh connection.

**SSH-1.17** If descriptor duplication fails during Tailcat SSH setup, then the application shall release successful duplicates and report an error before NIO bootstrap.

**SSH-1.18** When a Tailcat SSH connection closes its NIO channel, the application shall close the remote SSH transport without requiring explicit Tailcat peer closure.

**SSH-1.19** When Tailcat carries a paired SSH session, the application shall dispatch the production host's control, team, and terminal channels without a TCP listener.

**SSH-1.20** If a Tailcat client lacks the pinned host key or a paired client key, then the application shall reject the SSH session before exposing Graftty channels.

**SSH-1.21** While a paired client connects through Tailcat, the application shall enforce channel capabilities and disconnect the client when its pairing is revoked.

**SSH-1.22** When a Tailcat host restarts with its saved identity and relay region, the application shall reconnect with the previously paired address and SSH keys.

**SSH-1.23** When a user runs the standalone iPhone Tailcat check, the application shall verify an echo between two on-device peers and report the route and elapsed echo time.

**SSH-1.24** If an SSH client repeats a shell request on a terminal channel that is attaching or attached, then the host shall refuse the repeat and keep the one existing attachment.

**SSH-1.25** When a typed request channel has four unfinished mutations, the host shall close that child on the next request.

**SSH-1.26** While multiplexed RPCs are unfinished, the host shall admit new requests only within the remaining decompressed byte budget and return each reservation when its response completes.

## TEST — TEST

### TEST-1.x

**TEST-1.1** When an integration client receives a resize, loaded-history read, or Quick Look action, the test harness shall preserve its sequence ID, provider, operation, and parameters through JSON encoding and admit it for dispatch.

**TEST-1.2** If a scripted integration action names an unsupported operation, then the test harness shall reject it rather than report a successful observation.

**TEST-1.3** When an integration action completes, the test harness shall correlate its renderer and ownership observation with the originating sequence ID.

**TEST-1.4** When real scripted agents move between native Mac and mobile displays, the integration harness shall exercise production terminal ownership and messaging paths and fail if a commanded native action fails.

**TEST-1.5** When a scripted native integration run requests mobile gestures or notification taps, the test harness shall drive XCUITest, preserve screenshots with the action sequence ID, require foreground activation-view evidence for notification taps and selected live renderer evidence before completion, and fail the test unless the controller finishes successfully.

**TEST-1.6** When a native integration viewport contains wrapped fixture output, the test harness shall identify its reading anchor by the first logical row label rather than by physical row count.

**TEST-1.7** When a native follower displays history and a clipped terminal canvas, the integration harness shall derive its text and reading anchor from intersecting physical rows in display order.

**TEST-1.8** When a scripted terminal is hidden and shown to reproduce worktree switching, the integration harness shall remount its retained surface or mobile route and observe its viewport and physical rows.

**TEST-1.9** When a native integration color probe runs, the test harness shall require chromatic rendered pixels on the current stream stage's inline-code, link, syntax, deletion, and addition rows, and shall reject missing or monochrome samples.

**TEST-1.10** When the native integration harness creates a worktree through the production background creation flow, the harness shall require backend and initial-command readiness without mounting a terminal view or changing the selected worktree, and preserve startup diagnostics on failure.

**TEST-1.11** When the native notification integration replays a captured provider stop, the harness shall preserve its original payload and route explicit notification actions to native clients.

**TEST-1.12** When the native notification fixture validates its private queue, the harness shall compare canonical directory paths independently of URL directory metadata and reject other directories.

**TEST-1.13** When a Quick Look integration run drives both provider TUIs, the test harness shall type unique prompts through the native keyboard, open and dismiss the production preview, capture every action, and fail unless all required retained and transient pane cases finish successfully.

**TEST-1.15** When the native Git relay fixture transfers objects, the test harness shall keep blocking subprocess I/O off cooperative workers and preserve the pushed objects and receiver result.

**TEST-1.16** When a Git relay fixture command is cancelled, the test harness shall stop its subprocess and close its output before returning cancellation.

**TEST-1.17** When a Git relay fixture transfer fails or is cancelled, the test harness shall close its channels and stop both subprocess groups before joining the sender, and reap both subprocesses before returning.
