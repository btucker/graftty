# Mobile Side Rail Gestures Plan

**Goal:** On iPhone and iPad, nothing at the right edge opens by accident, everything there closes with one obvious gesture, and none of it loses the reading position.

**Status:** Tasks 1 to 6, the message rail and the agents panel, are built. Task 7 remains.

## What the testers hit

Three simulated testers (AI agents playing a one-handed commuter, a careful iOS user and a fast multitasker) used the production session screen on iPhone 16e, 17 and 17 Pro Max simulators, with a recorded conversation and three agents. They were not told what we suspected.

Two things live at the right edge. The **message rail** is the thin strip of marks that opens message cards. The **agents panel** slides over the conversation.

| # | Frustration | Evidence | Cause |
|---|---|---|---|
| 1 | Scrolling or tapping near the right edge opens the rail and jumps the conversation | Every edge drag: Rafa 12/12, Mina 5/5, Jo 4/4. Drags about 45 pt or more from the edge scroll normally | The strip draws 8 pt wide but takes touches across 44 pt. `scrubGesture` uses `minimumDistance: 0`, and after 2 pt of movement in any direction it scrolls. It moves with the thumb like a scroll bar, so a flick up goes back through history instead of forward (Rafa 4/4) |
| 2 | Tapping off the open rail does not close it, and toggles the keyboard | Mina 7/7, Rafa 5/5 stayed open | There is no tap-off handling. Only a 3 s timer in `mobileInputCard` closes it; the tap goes to the terminal |
| 3 | Swiping the rail away moves the page, picks a card, or leaves the worktree | Mina: on the rail 4/4 moved; left of the cards 2/2 went to the worktree list. Rafa: on the rail 3/3 jumped, across a card 4/4 picked it | The rail treats sideways movement as scrubbing, cards are plain buttons, and the terminal reads any right swipe as Back |
| 4 | Swiping in the agents panel loses the reading position | Jo 10/10, Mina 3/4, Rafa 2/2; the header button never does | The panel's 24 pt edge zone lies inside the rail's 44 pt zone, and both gestures run |
| 5 | The agents panel cannot be swiped away. Over another agent's card the swipe switches agent | Empty area: 13/13 stayed open. Another agent's card: 12/12 switched | `MobileWorktreeContextDrawer` has no closing gesture, and a card button fires if the finger lifts inside it |
| 6 | Tapping off the agents panel usually misses | Works up to x=19 and fails at x=25. On the largest phone, x=20 switched agent (Rafa 4/4) | Panel width is `min(420, width - 20)`, leaving 20 pt |
| 7 | The panel does not follow the finger | Mina, 4 s drag | It opens only in `onEnded` |
| 8 | After a jump, the target message sits dimmed behind the header | Mina and Rafa, every settled jump checked | `reveal(row:)` puts the row at the very top, under the floating header |
| 9 | The keyboard does not return after the panel closes | Mina 2 sequences, Jo 1/1 | `open()` resigns first responder; `close()` never restores it |

Items 1 to 4 share one root cause: a touch takes effect on contact, before the app knows whether it is a scroll, a tap, a scrub or an edge swipe.

## Intended behavior

| Gesture | Result |
|---|---|
| Vertical drag anywhere, including the edge | Scrolls normally. The rail stays closed |
| Tap the strip | Opens the cards. The page does not move |
| Hold the strip about 0.2 s, then drag | Haptic tick, then scrubs through the conversation. Closes on release |
| Tap a card | Jumps there and closes |
| Tap a mark on the open rail | Jumps to its message and closes |
| Tap elsewhere on the open rail | Shows the cards there. The page does not move |
| Scroll starting on a card or beside the cards | Closes the rail and scrolls the page |
| Keyboard leaves and returns while scrolled back | The same lines are showing afterwards |
| Drag along the open rail | Scrubs through the conversation. Closes on release |
| Tap off the open rail | Closes it and does nothing else |
| Swipe right on or beside the open rail | Closes it. Never moves the page, picks a card or goes Back |
| Scroll the page while the rail is open | Scrolls, and closes the rail |
| Swipe left from the right edge | The agents panel follows the finger. The page does not move |
| Swipe right anywhere on the agents panel | The panel follows the finger and closes. Never picks a card |
| Reverse either panel drag | It settles back |
| Tap off the agents panel | Closes it, on a strip at least 64 pt wide |

**The trade-off:** today one tap on the strip jumps straight to a message. This makes it two taps, or a hold and drag. A 3 pt mark beside the scrolling thumb cannot be both a one-tap jump and safe from accidents.

The Mac rail keeps its own pointer handling and does not change.

## Tasks

Each task starts with failing tests, updates the named specs in place, and regenerates `SPECS.md`.

### 1. Make the test screen permanent
- [x] Keep `SideRailFixture` (`--side-rail-fixture`) in `GrafttyMobileTestHost`. The rail's own VoiceOver value reports the reading position.
- [x] Add `SideRailInteractionTests` to `GrafttyMobileInteractionTests`, reproducing items 1 to 6. Confirm each fails for the expected reason.
- [x] Add a Chat variant. Chat shares the rail code but the trial did not cover it.

### 2. Give the rail one explicit state
- [x] Add `ScrollbackRailInteraction` in `GrafttyCommandUI`: `closed`, `browsing(y)`, `scrubbing(y)`. One function takes an event and returns the next state plus an optional jump. It replaces the mobile use of `scrub`, `touch` and `previewReleasedAt`.
- [x] Unit test every transition, including cancellation, backgrounding, and the map disappearing while open.

### 3. Recognize intent before acting (items 1 and 4)
- [x] Replace the mobile `DragGesture(minimumDistance: 0)` with UIKit tap and long-press recognizers on the pane that holds the terminal or Chat, limited to the strip. An overlay that takes the touch cannot hand a scroll back.
- [x] Movement before the hold completes leaves the touch to scrolling or the edge swipe.
- [x] Narrow the closed strip's touch area to 28 pt; keep 44 pt once open. Terminal text selection must not start from a hold on the strip.
- [x] Update CONTEXT-49, CONTEXT-57 and CONTEXT-57.12. Keep the VoiceOver adjustable action.

### 4. Close the rail properly (items 2 and 3)
- [x] While open, the same recognizers cover the whole screen. A tap or right swipe closes the rail, and a vertical scroll closes it and carries on to the page.
- [x] A drag that starts on a card never activates it.
- [x] The terminal's Back swipe waits for the open rail's, so it never fires.
- [x] Remove the 3 s timer. Browsing lasts until dismissed; scrubbing closes on release.

### 5. Make the agents panel follow the finger (items 5, 6 and 7)
- [x] Give `MobileWorktreeContextDrawer` one state: `closed`, `dragging(offset)`, `open`. Settle by distance and speed.
- [x] Use a UIKit pan that begins only for mostly horizontal movement and cancels card taps, so the panel's list still scrolls.
- [x] Leave at least 64 pt to tap: `min(420, width - 64)`. Check the agent cards at 326 pt and at the largest text sizes.
- [x] A swipe from the left screen edge closes the open panel.
- [x] Keep one arrival and one departure per visit (CONTEXT-113), and none for a cancelled drag. Update CONTEXT-5.

### 6. Finish the details (items 8 and 9)
- [x] Land jumped-to messages just below the floating header.
- [x] Restore the keyboard after the panel closes if it was up, unless the user chose another agent.

### 7. Check it with people's habits again
- [x] Rerun the same three testers on the fixed build and compare hit rates with the table above.
- [x] Fix what the rerun found: the place lost when the keyboard returns, scrolls that start on a card, and taps on a mark.
- [ ] Try it on a real iPhone. Simulated swipes are straight and constant-speed, so the hold delay and settle speed need a real thumb.
- [ ] Check iPad split panes, Reduce Motion and VoiceOver.

All of it ships in one pull request, #1243.

## Risks

- **Gesture competition in the terminal.** Back swipe, text selection, history paging and mouse-mode scrolling all have recognizers. Task 3 needs a test for each.
- **Discoverability of hold-to-scrub.** iOS scroll bars work this way, and a tap still reveals the cards.
- **Trial limits.** Simulators on a busy Mac, with a recorded conversation. Animation smoothness, reversing a drag, Chat and iPad were not judged.
