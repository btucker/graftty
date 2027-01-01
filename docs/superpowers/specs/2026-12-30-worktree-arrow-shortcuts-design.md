# Move between worktrees with Command and the arrow keys

Items marked **(proposed)** are Claude's calls. The rest was agreed.

## Why

Back and Forward exist only as buttons. The one worktree shortcut, Control+Option+Tab,
jumps to worktrees that need attention, so no key simply moves down the list.

## Shortcuts

| Keys | Menu item | Status |
|---|---|---|
| Command+Left / Right | Back / Forward | new |
| Command+Up / Down | Previous Worktree / Next Worktree | new |
| Control+Option+Tab, plus Shift | Next / Previous Worktree Needing Attention | same behavior, renamed **(proposed)** |
| Shift+Command+Up / Down | previous / next prompt | unchanged (Ghostty) |
| Option+Command+arrows | move between panes | unchanged |

The new shortcuts work on Mac and on iPad with a hardware keyboard **(proposed)**.

## Behavior

**Back and Forward** do what the existing buttons do, including worktrees on paired
Macs. With nowhere to go, the key does nothing and does not reach the terminal
**(proposed)**.

**Up and Down (all proposed):**

- Follow the rows the sidebar shows, in the order it shows them, including paired Macs.
- Skip collapsed sections and projects, worktrees being created or deleted, and worktrees
  on hosts that are not connected, so stepping never wakes another Mac.
- Keep rows in place while stepping. Opening a worktree can move it to another section,
  which would otherwise make the next press start from the wrong place.
- Continue into the next or previous project at the end of a list. Stop at the first
  and last row overall, without wrapping.
- A single press opens the worktree at once. During quick presses or while the key is
  held, only the highlight moves; the worktree opens after a pause of about 0.3 seconds.
  Opening a worktree clears its notifications, wakes it if it is asleep and adds it to
  Back history. Rows passed on the way get none of that.

**Text fields:** while the user types in one of Graftty's own text fields, such as Chat
or search, all four keys move the cursor as usual. The same applies while a web page has
focus **(proposed)**.

Two exceptions, added while building because opening a worktree puts the cursor in its
Chat box on Mac and would stop the next press:

- An empty text field does not take the keys, since there is no cursor to move.
- For 2 seconds after the last Up or Down press, Up and Down keep moving between
  worktrees even if the focused field contains text.

**Pinned worktrees on several hosts:** a closed stack is one stop. A host waiting for the
user is reached at its own Needs you row instead.

## What this gives up

- In a terminal, Command+Left and Right no longer jump to the start and end of a line.
  Control+A and Control+E still do in most shells and agent prompts.
- Command+Up and Down no longer jump between prompts. Shift+Command+Up and Down do.
- A custom Ghostty binding on these four chords is overridden, as already happens with
  Control+Tab.

## Approaches

**Keys**

1. *Shift+Option+Command arrows.* No known conflicts, but three modifiers.
2. *Shift+Command arrows.* Costs text selection in Chat.
3. *Command arrows (chosen).* The easiest to press. Costs the line jumps above.

**Keeping text fields working**

1. *Menu items that hand the key back (proposed).* The menu always receives the key. If a
   text field or web page has focus, it sends the matching cursor command there instead.
   The shortcuts stay visible in the menu bar.
2. *Disable the menu items during text editing.* Depends on menus noticing every focus
   change in time.
3. *Watch key presses outside the menu.* The shortcuts would not appear in the menu, and
   it would add a second shortcut system.

## Left to the builder

- Add the chords to `GrafttyNavigationShortcuts`, which Mac and iPad already share. iPad
  needs commands for Back and Forward.
- Get row order from the sidebar's own projection. `AppState.nextWorktreePath` covers only
  local worktrees and does not match the displayed order. Section and folder disclosure
  is private view state today and must become readable by navigation.
- `TERM-12.66` loads older history when a prompt-jump key is pressed, but tracks one chord
  per action. Make sure Shift+Command+Up still triggers it.
- Confirm the bundled Ghostty has the default bindings listed here. They were read from
  the Ghostty installed on this Mac.
- Check that web pages and iPad text fields receive the cursor keys.

## Not included

A shortcut settings screen, Command+1 to 9, iPhone, and the web client.
