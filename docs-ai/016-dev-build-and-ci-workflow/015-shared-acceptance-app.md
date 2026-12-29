# 016.015 — One App For Acceptance

> Superseded for the pack: pull requests and `main` no longer run it ([016](016-fewer-mac-runs.md)). The two `build`
> slices stay.

## Context

GitHub runs at most five Mac jobs at the same time for this repository. On 2026-12-29 these five
were busy for 90% of a 6.5-hour window, and a `build` job waited 10 to 20 minutes for a Mac. The
queue was the bottleneck, not the tests.

Each of four `build` jobs compiled the app. Three of them also compiled and ran a third of the App
tests, and all four ran a quarter of the acceptance pack. Medians of 17 runs that compiled the app:

| Work | Seconds |
| --- | ---: |
| Prepare one job (checkout, caches, toolchain) | 70 |
| Compile the app module, in each job | 150 |
| Compile all App tests, sum of the slices | 295 |
| Run all App tests, sum of the slices | 230 |
| Run the acceptance pack, sum of the shards | 820 |

## Change

- Two `build` slices compile and run the App tests. `CI_SLICES` in `scripts/test-slices.py` joins
  the nine groups of files into three bundles for each slice. It balances the source size and the
  slowest host. The local `make test` keeps nine bundles.
- Slice 0 packs its Debug app as a tar archive, because an artifact keeps no symbolic links or file
  modes. The archive does not contain the test bundles.
- Four `scenarios` jobs start when both slices pass. They download the app, so they restore no
  caches and compile nothing except the stub agent.
- A draft pull request does not run the pack. `scope` reports `acceptance=draft`, and the
  `acceptance` check is skipped. A skipped check is not a pass, but GitHub shows it as one. When the
  change is in the scope of the pack, merge only when all four `scenarios` jobs and `acceptance`
  passed in the newest ready run of the current head. A change outside of that scope has no
  `scenarios` jobs.
- main saves two App caches for each commit instead of four.

## Rejected

| Idea | Reason |
| --- | --- |
| One job compiles and runs all App tests | It needs the fewest Mac minutes, but its estimate is 13 minutes before acceptance can start, against 9 for two. Overlapping the test passes on one Mac made a mirror case miss its deadline ([013](013-test-throughput.md)). |
| Three slices and a shared app | It repeats the app compile once more, for a result about 1.5 minutes earlier. |

## Measurements

Hosted runs on 2026-12-29. The first two rows are the old layout, and the last two are this one.
"Wall" is from the start of the run to its last check, so it has the queue behind other runs.

| Run | Mac minutes | Wall |
| --- | ---: | ---: |
| Pull request, four shards (52470372943) | 50.8 | 25.5 min |
| `main`, four shards, warm caches (52474146860) | 44.2 | 17.9 min |
| Draft (52465187117) | 19.8 | 14.8 min |
| Ready pull request (52473980799) | 39.6 | 21.8 min |

- The draft run is red because of one benchmark, which measured 2.8x on a busy Mac and needed 3x. It
  needs 2x now. All tests ran.
- The archive is 48 MB. Slice 0 needs 8 seconds to pack it and 3 to upload it. A download takes 6
  seconds or less.
- The `scenarios` jobs waited 167 to 467 seconds for a Mac, because runs of other branches were in
  the queue between them and the slices. A run alone would need about 14 minutes. This second wait
  is the price of the shared app.
- No run started without caches, so a cold run has no number.
