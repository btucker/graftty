# Chat list trial

Throwaway code that compares three lists for the new Chat, on made-up data. It is deleted
once the choice is confirmed on a physical iPhone.

**Choice: a list that places its own rows, with large rows split into parts.** One engine
runs on the Mac (`NSScrollView`) and iPhone (`UIScrollView`), with SwiftUI rows.

## Results

Longest stall is the main thread's CPU time in one pass of the run loop, as the median of
the runs with the worst in brackets. The Mac had a load average above 200, so elapsed time
would have measured other programs. Movement is the worst seen in any run.

Mac (M4 Pro, macOS 27.2, 900 pt wide, three runs each):

| | Own placement | NSTableView | SwiftUI `LazyVStack` |
|---|---|---|---|
| Open the long session | 23 (27) ms | 34 (34) ms | 19 (22) ms |
| Scroll past the largest answer | 16 (18) ms | 24 (25) ms | 10 (11) ms |
| Write 100 updates at the end | 8 (10) ms | 8 (8) ms | 8 (8) ms |
| Write a 20,000 character answer | 26 (26) ms | 32 (32) ms | 8 (11) ms |
| Open 2,000 steps | 18 (19) ms | 28 (31) ms | 12 (14) ms |
| Width changes, as when the side panel opens | 4 (4) ms | 7 (9) ms | **233 (243) ms** |
| Most rows kept | 45 | 43 | 57 |
| Rows redrawn per update | 1 | 1 | 1 to 1.2 |
| Unwanted movement while scrolling | 0 pt | **26,768 pt, every run** | 40 pt, one late frame |
| Reading line through 200 updates | 0 pt | 0 pt | 0 pt |

iPhone 15 Pro **simulator** (iOS 27.0, two runs each, one for SwiftUI from "Width changes"
down to "Scrolling through changed rows"). This is not a device result.

| | Own placement | UICollectionView | SwiftUI `LazyVStack` |
|---|---|---|---|
| Open the long session | 46 (51) ms | 82 (85) ms | 55 (57) ms |
| Scroll past the largest answer | 15 (16) ms | 17 (18) ms | 17 (17) ms |
| Write a 20,000 character answer | 15 (15) ms | 55 (57) ms | 14 (15) ms |
| Width changes | 7 (7) ms | 5 (5) ms | **262 ms, reading line lost** |
| Rows just above the reading line grow | 0 pt | 0 pt | **200 pt** |
| Scrolling through changed rows, text arriving | 0 pt | **269 pt** | **760 pt** |
| Jumps that missed their row | 0 of 20 | 0 of 20 | **1 of 20, and the jump to the middle in both runs** |
| Most rows kept | 34 | 48 | 29 |

Splitting large rows matters more than the list. With each answer and steps group as one
row, every list stalled for 104 to 129 ms at the 20,000 character answer with its table,
and for 92 to 96 ms on opening 2,000 steps (Mac, one run each).

## Why the others fall short

- `NSTableView` averages the heights of rows it has not asked about, and revises that while
  you scroll. Asking for every height again, or laying out at once, did not help.
- `UICollectionView` learns a row's height only once the row is on screen. This trial's
  layout did not hide that. A more elaborate one might.
- SwiftUI lays out again on every width change, and sometimes misses a jump. In early Mac
  runs its jump to the middle also missed, and later ones did not. The `ScrollPosition` it
  needs is missing on macOS 14 and iOS 17, which Graftty still supports.

Flicking was checked with real touches in the simulator: the flick slows evenly through
corrections to the scroll position.

## Not measured

A physical iPhone, dropped frames, VoiceOver, image decoding, an output of 150,000
characters and a line of 70,000.

## Running it

`build.sh mac|simulator|device OUT`, then `repeat.sh OUT SIMULATOR` or `device.sh OUT DEVICE`,
and `table.py FILE...`. A device build also needs a provisioning profile and a signature.
