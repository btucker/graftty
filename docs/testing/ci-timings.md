# Measuring CI latency

Run `python3 -B scripts/ci/ci_timings.py --limit 80` with an authenticated
GitHub CLI. The command reads CI run, job and step metadata. It makes one
request for the runs and normally one per run for the jobs. It needs no logs,
artifacts or write access. The time goals are 10 minutes for first feedback,
15 for a warm PR and 30 for a cold PR. They do not gate merges.

## Reading the results

- A PR observation is a CI workflow run for a PR update. Latency goes from
  run creation to the final update, including human delay before a rerun.
  A partial rerun can repeat earlier jobs with new creation timestamps.
  Phase measurements use only attempt one. Extra attempts and time after
  attempt one are shown separately.
- First feedback is the first failed check or a successful substantive job
  such as specs or web. It can precede any app tests. Successful classification
  and native preparation alone do not count.
- Dispatch is the delay before GitHub creates the first job. Dependencies
  measure the additional time until it creates a downstream job. Queue is
  job creation to start. These are estimates from GitHub timestamps. Concurrent
  jobs overlap, so the medians do not add up to total latency. Steps measure elapsed time including
  failures. Linux runs build and tests in one step.
- Warm means the first attempt skipped native preparation on evidence of a
  verified hit. Cold means it reached the native build step, which can
  itself reuse compiled inputs. Neither term describes the SwiftPM cache.
  Missing evidence is unknown. Active and canceled runs contribute to cache
  counts, but their incomplete timings are excluded from latency percentiles.
- Workflow variants are identified by job names, steps and runner labels.
  Minor revisions with the same structure are pooled. The p95 uses nearest
  rank, so for fewer than 20 observations it is the maximum.

## Baseline before shared waits

The 80 runs sampled from December 14 at 21:34 through December 18 at 02:41
UTC, 2026 included 65 PR updates and 15 pushes. Of the PRs, 22 succeeded,
5 failed, 32 were canceled and 6 were still active. There were 14 additional
attempts. The native lookup was warm in 34 PRs, cold in 27 and unknown in 4.
One completed PR lacked both cache and initial feedback evidence.

| PR metric across variants, minutes | n | Median | p95 |
| --- | ---: | ---: | ---: |
| First feedback | 26 | 0.38 | 0.95 |
| Total latency | 27 | 71.67 | 160.32 |
| Warm latency | 17 | 39.95 | 121.42 |
| Cold latency | 9 | 108.47 | 160.32 |
| Time to cancellation | 32 | 75.48 | 286.78 |
| Time after first attempt on completed reruns | 4 | 45.26 | 63.43 |
| Native queue | 25 | 0.05 | 24.80 |
| Native compile | 9 | 46.35 | 58.05 |
| Native gates | 9 | 15.88 | 18.38 |
| Mac dependency wait | 26 | 1.75 | 92.27 |
| Mac queue | 26 | 0.21 | 21.88 |
| Mac build | 26 | 15.47 | 20.20 |
| Mac tests | 25 | 16.83 | 19.77 |

| Workflow variant, PR latency in minutes | n | Median | p95 |
| --- | ---: | ---: | ---: |
| Mac lookup, hosted iOS | 21 | 44.38 | 110.40 |
| Mac lookup, hosted iOS shards | 1 | 71.67 | 71.67 |
| Mac lookup, mini | 3 | 128.78 | 160.32 |
| Ubuntu lookup | 1 | 27.23 | 27.23 |
| Incomplete job inventory | 1 | 208.58 | 208.58 |

The three mini runs were all cold and spent a median 92.27 minutes waiting
for Mac prerequisites. Their iOS tests took a median 4.17 minutes compared
with 15.78 for the earlier hosted all-in-one runs (20 samples). The samples
differ in code, cache state and runner availability. They do not establish
a speedup. Keep iOS on the mini for trusted runs, keep forks hosted, and
leave Mac tests on their separate runner. Moving more work to the mini
would serialize it with iOS. Keep all test batches. Selecting tests by paths
alone misses shared Swift code, generated projects and native inputs.

## Native handoff and failure replay

[Main run 50191955744](https://github.com/btucker/graftty/actions/runs/50191955744)
spent about 70 minutes waiting before native preparation began, 41.32
minutes compiling and another 15 minutes in the gates. The zmx 0.5 check
failed before publication. No verified archive could be shared. The error
was a missing session. Locally a list probe removed a bound socket before
it began listening. The test now waits for a shell acknowledgement or
snapshot header before listing. The precise cause on the historical runner remains uncertain.

A 150-minute wait would have held PR run 50198632689 from 01:10 until main
failed at 02:31, even though its own native job actually finished at 02:23.
The Ubuntu poll now allows 15 minutes for a queued producer and 75 minutes
total for a running one. A miss after waiting adds a per-run delay of up
to ten minutes and a final lookup. Polls can add latency if the producer
fails. The delay spreads requests but cannot ensure exclusive access.

For a successful producer, each exact hit can avoid the whole native job.
For a failed gate, a reusable main compilation could have avoided around
41 minutes of compilation per matching consumer in this example, before
transfer and setup costs. Each consumer must still pass both gates. These
are estimates. The historical run did not publish a compilation cache.
Only main writes that separate cache, and reruns bypass it. It costs an
extra upload and cache space on a cold main build.
[GitHub scopes PR caches to the merge ref](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#restrictions-for-accessing-a-cache).
Without an accessible main entry, siblings must independently build and
verify. No PR artifacts cross branches.
