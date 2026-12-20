# iPhone Home decision attachments

The Harbor question opens its decision sheet. The document row opens the named file. Both buttons measure 344 × 44 points on the 402-point iPhone 18 Pro simulator running iOS 27.0.

| Before, `981635dba` | After |
| --- | --- |
| ![The filename and Decide appear as adjacent pills.](images/iphone-home-preview/before.png) | ![A chevron marks the question. A document button fills the next line.](images/iphone-home-preview/after.png) |

## Replay

1. Tap **schedule-diff.html** once. The viewer showed **Evening berths**, North at **18:10** and revision **HBR-7462**. The file was second in its collection. A newer collection contained a different file. The catalog logged one read of the requested offer, and the 491 downloaded bytes matched the disposable HTML source by SHA-256.
2. Revise the open file. The same offer updated to **HBR-7463** in place. Tap **Done**. The Home capture matched the pre-tap PNG byte for byte. The question still waited for input, with zero answers and zero dismissals.
3. Tap the question. The **dock-summary** composer opened. Close it and tap **When should berth arrival alerts fire?** above it. That decision had no attachment and expanded its two options inline. Both checks left the answer count at zero.
4. Constrain Home to 320 points and use Dynamic Type `accessibility1`. The filename wrapped to five lines. The question and attachment remained separate accessibility buttons. The long attachment opened its HTML and remained visible after a trip to the simulator Home Screen and back.

| File tap | Question tap | 320-point Home with larger text |
| --- | --- | --- |
| ![The named HTML shows the Friday schedule.](images/iphone-home-preview/content.png) | ![The question opens the reply composer.](images/iphone-home-preview/decision.png) | ![The long filename wraps below its question.](images/iphone-home-preview/large.png) |

## Fixture boundary

The replay used synthetic project data and the production Home view, worktree preview catalog, file downloader, preview collection and HTML renderer. A local adapter handled management requests against the disk-backed catalog in the simulator. The fixture recorded answer calls. It did not connect to a paired Mac or a live agent. The narrow capture shows the cards after scrolling past the existing filter strip, which still wraps at this size.
