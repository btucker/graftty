# iPhone chat replay, December 3, 2026

The baseline and candidate ran the shared Mac and GrafttyMobile chat view and model on the same iPhone 17e Simulator. The local Finch fixture controls the submission result and the timing of transcript updates. The baseline came from `54656bad80afe47953909ce40f26c338be120cf7`.

## Delayed confirmation

One tap on Send produced one submission and one recipient receipt. While Finch was busy, a user row carrying the submission ID arrived 2.08 seconds after submission. The candidate cleared the warning and untouched draft. After Finch replied and returned to idle, the composer remained empty and Send stayed disabled.

| After Finch returned to idle on the baseline | After Finch returned to idle on the candidate |
| --- | --- |
| ![The sent message remains in the composer with a warning and an enabled Send button](images/chat-send-and-contrast/before-send.png) | ![The confirmed message and reply are in the transcript and the composer is empty](images/chat-send-and-contrast/after-send.png) |

| Candidate control | Recipient receipts | Composer after the turn |
| --- | ---: | --- |
| Ordinary accepted send | 1 | Empty |
| Uncertain send with no echo | 0 | Original text and warning |
| Identical text under an earlier submission ID, no echo for this send | 0 | Original text and warning |
| Appended “Next: review Bay.” before the echo | 1 | Entire edited draft, including the original text |

## Work details

Each measurement uses the original 1170 × 2532 PNG. The trial sampler converts the embedded color profile to sRGB, takes the most frequent background color in the Work details label rectangle (112, 692) to (382, 759), and compares its relative luminance with the highest-contrast glyph color. In each candidate screenshot, 1,926 pixels had that glyph color.

| Theme | Background | Baseline glyph and contrast | Candidate glyph and contrast |
| --- | --- | --- | --- |
| Dark fallback | `#0d0d19` | [`#76767c` · 4.27:1](images/chat-send-and-contrast/before-dark.png) | [`#dedede` · 14.34:1](images/chat-send-and-contrast/after-dark.png) |
| Xcode Light | `#ffffff` | [`#929292` · 3.11:1](images/chat-send-and-contrast/before-light.png) | [`#262626` · 15.13:1](images/chat-send-and-contrast/after-light.png) |

In each theme, tapping **Work details** and then **Show output** revealed the failed `harbor-east` check with 48 expected rows and 45 observed. [Command output screenshot](images/chat-send-and-contrast/command-output.png)
