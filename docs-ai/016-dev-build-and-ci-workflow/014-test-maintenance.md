# 016.014 — Maintaining fast Mac test builds

[PR #1233](https://github.com/onevcat/Prowl/pull/1233) · December 2026 ·
[Build design](013-test-throughput.md)

## Reference measurements

Use these as starting points for a new comparison. The local and hosted
measurements use different machines. Record the same inputs and cache state
when comparing two revisions.

| Whole command or workflow | Earlier sample | At `7401de098` |
| --- | ---: | ---: |
| Local `make test`, empty build and compiler cache | 282.17 s | 175.94 s |
| Local `make test`, two function bodies and one test edited | 175.70 s | 62.45 s median of five edits |
| Local `make test`, no edit | — | 36.46 s |
| Local rebuild with compiler cache | — | 62.96 s |
| Local clean Debug app build | — | 95.91 s |
| Warm PR workflow including scheduling | 9m14s median of four earlier small PRs | 4m38s median of three attempts |

The [first attempt](https://github.com/onevcat/Prowl/actions/runs/49188010215/attempts/1)
took 4m40s, or 4m45s from push completion. The repeats took
[4m33s](https://github.com/onevcat/Prowl/actions/runs/49188010215/attempts/2)
and [4m38s](https://github.com/onevcat/Prowl/actions/runs/49188010215/attempts/3).
Each used all five Mac jobs and the preceding PR caches. Two implementation
files and four tests differed from the cached inputs. The earlier PRs ran
under different loads and each reported fewer than 500 compile steps.
The local goals of 120 s cold and 45 s edited remain open.

## Measure the delay a developer sees

Time the whole command. Include staging, package resolution, compilation, test
execution and result validation. Use one machine and the same checkout path for
each pair. Keep the test DerivedData directory separate from the one Xcode indexes.
Record the Xcode build, CPU count, cache state, test inventory and any concurrent
builds. The Mac and the hosted runner are separate comparisons.

- **Cold** starts with an empty test DerivedData directory and no usable compiler
  cache. These measurements already have package checkouts and GhosttyKit.
  First-time dependency downloads need their own measurement.
- **Rebuild** starts with empty test DerivedData and retains compiler outputs.
  A fresh directory alone does not measure a cold compiler.
- **Edited** changes two function bodies and one test. Use a new variation for
  each compiler-cache trial. Restoring previously compiled contents can be a hit.
- **No edit** measures the fixed cost of planning the build, launching the hosts,
  running all tests and checking the results. Measure declaration changes separately.
  Adding even one visible member can invalidate importers in all nine bundles.

The local probes used a 12-core M2 Pro with 32 GB of memory and Xcode 27.2
(27B52). They changed the implementations in `ActiveAgentEntry.swift` and
`ProwlPaths.swift` and a title input and its expectations in
`ActiveAgentEntryPaneTitleTests.swift`. The initial baseline also restaged the
two embedded debug tools. Use a disposable path to measure a cold build.
Never clear shared Xcode storage to measure one checkout.

Use `make benchmark-build` for a repeatable comparison. Test scenarios call
`make test`, including result validation. Earlier versions used the single
Prowl scheme. The new samples and private build state live under
`.build-benchmark/build-time/native/`. The default `ci` sequence measures
local cold and warm compiler-cache builds, both with empty DerivedData.
It does not emulate a hosted runner. Each sample has a log, the sorted test
identifiers, timing data and its own result bundle. Check the JSONL
`status` before comparing times.

```bash
make benchmark-build BUILD_BENCHMARK_SCENARIO=test-cas-cold
# Change two implementation files and one test, then measure the first build.
make benchmark-build BUILD_BENCHMARK_SCENARIO=test-incremental
# Keep the same input for three more samples.
make benchmark-build BUILD_BENCHMARK_SCENARIO=test-incremental BUILD_BENCHMARK_SAMPLES=3
# Measure a compiler-cache rebuild separately.
make benchmark-build BUILD_BENCHMARK_SCENARIO=test-cas-warm
```

To isolate one trial without the benchmark driver, use a disposable directory.

```bash
root="$(mktemp -d)"
/usr/bin/time -p make test PROWL_DERIVED_DATA_PATH="$root/dd" \
  PROWL_CI_BUILD_SETTINGS="COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH=$root/cas COMPILER_INDEX_STORE_ENABLE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO"
python3 scripts/summarize-xcode-build.py build/test-results/prowl-tests.xcresult.*.json
```

Keep the same paths for the edited and no-edit samples. Move just `$root/dd`
aside for a rebuild. For an uncached incremental comparison set
`COMPILATION_CACHE_ENABLE_CACHING=NO` from the start. Copy each log, identifier
list and timing JSON before the next run. Task durations overlap. Use the build
wall time, first suite start and action end to locate a regression.

## Local results

These are elapsed seconds from individual whole-command trials on the same Mac.
Each configuration ran 5,433 unique test identifiers. The normal 12 disabled
cases stayed disabled. The baseline commit was `8b5741bc9`.

| Configuration | Cold | Edited | No edit | Rebuild |
| --- | ---: | ---: | ---: | ---: |
| Previous test launcher | 282.17 | 175.70 | — | — |
| Nine native bundles | 190.14 | 85.24 | 49.66 | 80.43 |
| Optimized macros, new suite distribution, compiler cache off | 156.42 | 63.94 | 40.88 | — |
| Same changes, compiler cache on | 163.98 | 65.51 | 40.83 | 72.70 |
| Local Git probes and isolated test hosts with stable paths | 163.08 | 61.09 | 37.59 | 66.52 |
| Repeat after the styled terminal capture fix | 160.17 | 60.69 | 38.35 | 67.50 |
| Process notifications, rebalanced hosts and no local system log archive | 152.22 | 57.51 | 36.80 | 61.04 |
| Repeat with a stable benchmark output path | 155.96 | 58.14 | 32.83 | 61.51 |

Keep the local compiler cache. In the paired cache trials it cost about 8 s on a cold
build and less than 2 s on the edit. It saved about 90 s when test build
state was lost. Restoring a previous source revision took 50.65 s. That
result used existing compiler entries. In the edited trial the Xcode build
took 27.5 s, including 12.4 s to emit Prowl. Executing the tests and closing
the action took another 29.1 s. Staging, resolution and result checks accounted
for the remaining wall time.

An additional trial used the default `make test` paths and different edits to
the same files. It took 61.70 s after the edits, 44.18 s when restoring the
earlier contents and 38.06 s with no edits. The 120 s cold and 45 s edited
goals remain open. In the last two rows the cold Xcode builds alone took
118.6 and 119.3 s. The edited builds took 28.0 and 27.8 s.

Adding a computed property to `ActiveAgentEntry` in the same edit triggered
545 test source compilations, including repeated support files. That trial
took 112.23 s with the compiler cache and 106.65 s without it. Both settings
invalidated every bundle. Keep a declaration change in the benchmark set to
detect a change in Swift's dependency tracking.

A private declaration can matter too. Adding a file-level Git marker helper and
an import changed the emitted module. The hosted jobs compiled 200, 176 and
169 test sources. On the same Mac, the helper alone had one caller. Moving it
inside that function and using the existing imports made `Prowl.swiftmodule`
byte-for-byte identical to the build before the Git change. Compare module
hashes from the same path, Xcode build and flags before drawing this conclusion
for another edit. Keep helpers at file scope if several callers need them.

The separate CLI build, smoke, unit and integration commands took 31–44 s in
warm trials. The combined `make test-cli` target initially took 22–31 s, excluding
smoke. The initial separate commands took 187 s under a different machine load.
Both command sequences verified 373 XCTest units, 75 Swift Testing tests,
117 socket tests and 8 relay tests.

The CLI and relay have independent SwiftPM build directories. Running
the two test packages in sequence took 25.89 and 25.48 s. Overlapping them
with `make -k -j2` took 22.88 and 21.49 s. Keep `set -o pipefail` on the
relay pipeline. In a test with a failing relay and a successful CLI, GNU Make
3.81 returned success when the recipe relied only on `.SHELLFLAGS`.

Most of the remaining CLI test time came from config sync. The fixtures
ran hundreds of real Git commands. They used the system Git shim for setup
and preferred Homebrew Git for sync. Resolve `xcrun --find git` once and use
that executable for both operations in the test. The next two warm runs
took 17.07 and 16.46 s. Running with the temporary repository's automatic
maintenance disabled gave no consistent gain, so keep the default.
Direct `swift test` still falls back to an installed Git. Recheck the
selected versions if the fixtures start exercising a new Git feature.

`make check` first formats changed files. It then runs the Python tests,
measurement fixtures, parallel swift-format lint and SwiftLint concurrently.
The naming and localization checks use the same worker pool. Two samples took
27.02 and 26.63 s, down from about 70 s. `make check-ci` stages the manual
and runs the previous read-only checks with three workers.

## The first edit after a compiler-cache rebuild

Do the edit before discarding DerivedData if the question is how long an
ordinary edit takes. On the default paths a fresh three-file edit took 59.76 s,
restoring earlier contents took 42.93 s and the next no-edit run took 34.14 s.
Only three Swift files compiled for the fresh edit.

A different sequence first removed DerivedData and reused the compiler
cache. The next three-file edit took 92.95 s. The driver scheduled all 711
app sources and the 61 inputs of the edited test bundle. This measurement
preceded the system log change below. Repeating with fresh source contents
after that change took 79.33 s. To reproduce the scheduling decision,
add `-driver-show-incremental` to the Swift flags of Prowl and ProwlTests
for the rebuild and both edits. Inspect the raw Xcode log and cache counts.

In the traced rebuild we counted 985 Swift cache hits. The next edit and its
reverse each reported 772 noncascading inputs. In that experiment the compiler
had already seen both versions. All 33 Swift jobs hit the cache on each edit
and the commands took 46.75 and 47.86 s. A scheduled input does not always
mean the compiler ran its frontend.

The open-source Swift driver records the
[input status](https://github.com/swiftlang/swift-driver/blob/680a1c2f45c7055e770ce03fde69ba7f0157e2d1/Sources/SwiftDriver/IncrementalCompilation/InputInfo.swift#L102-L113)
separately from its timestamp. The [first scheduling pass](https://github.com/swiftlang/swift-driver/blob/680a1c2f45c7055e770ce03fde69ba7f0157e2d1/Sources/SwiftDriver/IncrementalCompilation/FirstWaveComputer.swift#L362-L379)
can skip an unchanged input only when its status is up to date.
Recheck this distinction on the installed Xcode after an upgrade. Do not
edit the driver's build records. Preserve the checkout's test DerivedData
between edits.

## After the last test

Compare the end of the last launch in the action log with the end of the
test action. On a loaded development Mac the interval grew from about 0.6 s
to 8–10 s. A process sample showed `xcodebuild` idle. The system log showed
that `testmanagerd` requested a system log archive at 05:26:07.126 JST and
finished at 05:26:15.220, after all the test hosts had exited.

The same 5,433 cases took 43.74 s with `-collect-test-diagnostics on-failure`,
36.51 s with `never` and 42.82 s with the Xcode default. The result bundle
sizes were 133, 53 and 133 MB. On this Xcode version even the successful
on-failure run produced a large archive. Keep `never` for local tests.
`make test PROWL_TEST_DIAGNOSTICS=on-failure` restores verbose diagnostics.
Hosted runners kept a short interval, so they retain the extra diagnostics.
Keep the test failure details, case inventory and build and action logs in
both modes. Repeat the comparison after an Xcode upgrade.

Keep the generated test xcconfig inside test DerivedData. Use a stable
result path too. Changing just the results directory still caused Xcode
to recreate the build description even with no source changes. That step
took 2.4 s. Reusing both paths reduced a repeated no-change build from
7.3 to 5.0 s. The benchmark moves the finished bundle and logs into the
sample directory after it stops the clock.

## Local build environment

Compare runs from separate commands as well as a loop in one shell.
Xcode 27.2 included `CODEX_TOOL_CALL_ID` in both environment maps in
`description.signature`. In a controlled replay those were the only fields
that changed. A new identifier created a new plan. Restoring the earlier
identifier reused the original plan. Make omits this per-command value
and preserves `CODEX_THREAD_ID`, which identifies the session to Prowl.

Four pairs of warm `make build-app` runs used the same checkout and the
same embedded executables. With a different command ID on each invocation
the times were 12.21, 13.21, 12.28 and 11.78 s. With that variable absent
they were 9.10, 8.79, 8.62 and 8.58 s. None built a SwiftPM executable.
After the Make change, four fresh IDs gave 8.42, 8.35, 8.32 and 8.32 s.
The first run after changing the Makefile took 26.62 s and restaged both
tools. Keep that sample separate from the warm comparison.

For the full test command, three edited runs with a fresh ID took
57.84–59.21 s. Three interleaved edits with that variable absent took
52.75–54.02 s. Four new edits with Make removing the ID took 54.16,
54.26, 56.59 and 52.91 s. Each used new function bodies, a new test string
and the existing build directory. The median was 54.21 s. Preparing the
build description fell from 2.32 s to 0.23 s at the median. The build
still took 25.61 s, including 11.57 s for the app module. The tests took
another 20.68 s. All four runs kept the original 5,433 identifiers.

Recheck the fields when the launcher or Xcode changes. Compare hashes
without printing the environment. Preserve variables that select tools,
build inputs, signing, or session identity.

The shared compiler cache on this Mac occupied 117 GiB. Compare a
fresh project cache before blaming the size. Five pairs of matching
edits alternated the first build of each variation between the shared
and isolated caches. Each cache kept its own build state at the same
path. Each edit scheduled three Swift inputs and verified the same
identifiers. The medians were 60.52 and 60.07 s. The difference did
not justify a second persistent cache. Leave the shared cache intact.

## Incremental dependency scans

Test `SWIFT_ENABLE_INCREMENTAL_SCAN` with the same command environment
in both runs. An early trial took 57.93 and 56.64 s with the setting on,
compared with 57.10 and 55.83 s with it off. The first pair also
recreated the build description. The second pair reused it.

After controlling the environment, repeat the four edits from the
previous section with a separate build directory and compiler cache.
The same edits took 53.49, 52.39, 53.54 and 52.27 s with the setting on.
The median fell from 54.21 to 52.94 s. The median planning tasks for
the app and the edited test bundle fell from 3.00 and 1.27 s to 2.54
and 0.93 s. A cold run took 157.17 s with the setting on and 153.34 s
with it off. Prefer the saving on repeated edits.

The Swift driver validates earlier dependency information. On Xcode 27.2,
look for `-incremental-dependency-scan` in the app driver invocation and
`Prowl-primary.swiftmoduledeps` in the target's object directory. Repeat
the experiment with a new import. Adding `import NaturalLanguage` to
`ProwlPaths.swift` scheduled 588 Swift inputs with either setting. Removing
it also scheduled 588. The two additions took 95.32 and 98.41 s, the
removals 91.96 and 90.63 s. Only a body edit can be expected to keep
the small input set in this comparison. Check the input counts and
invalidation behavior again after a Swift or Xcode upgrade.

On the `xcode-27` image used in [run 3784](https://github.com/onevcat/Prowl/actions/runs/49179843166),
Xcode 27.1 printed the setting from the xcconfig. All nine app driver
commands omitted the flag. After a new build description in
[run 3786](https://github.com/onevcat/Prowl/actions/runs/49186605568),
the same version passed the flag. The [incremental build](https://github.com/onevcat/Prowl/actions/runs/49188010215/attempts/1)
also used the flag on all three Macs. Inspect the actual driver command
before attributing a result to a setting or to the Xcode version.

Across nine app jobs each in runs 3784 and 3787, the median app planning
task fell from 12.28 to 8.17 s. The median of the longest test planning
task on each Mac fell from 5.00 to 2.08 s. App module emission took
36.45 and 36.09 s at the median. Other setup and test changes also
contributed to the workflow times.

The earlier comparison reused three plans prepared before the scan
change. Run 3786 also changed the environment of the test runners.
It compiled 1,831, 1,806 and 1,801 Swift inputs and saved the three
new archives in 12m02s. Keep this cost separate from a routine PR.
Budget for a rebuild when changing the flags of the app and its packages.

An additional series on the development Mac illustrates the variation
between sessions. Four cold tests used the same paths, empty build and
compiler caches, and the same 2,173 Swift inputs. The command took 181.88,
175.14, 177.07 and 176.09 s with the setting off, on, on and off. The
slowdown relative to the earlier series occurred in both configurations.
With the normal checkout paths, four new edits took 62.75–64.94 s. One
previous edit took 79.87 s after a build with twelve cache hits. That edit
scheduled the whole 61-file test bundle as well as the two app inputs.
Record the actual input count for each trial.

Keep failed launches separate from successful timings. One local trial
failed before the first case of ProwlTests8. LaunchServices returned
`-600` (`procNotFound`) about 10 ms after launchd reported the process.
Eight other hosts completed. The missing host was suspended, and Make
failed the benchmark. A fresh run of all four scenarios passed. Check
the launch sections of the action log and the system log if this recurs.
Do not count a partial suite as a faster run.

## Short-lived child processes

Measure both the command and the wait for its exit. A loop of 45 calls to
`/usr/bin/git --version` took 3.19 s with `Process.waitUntilExit()` and
0.42 s with a termination handler. For `/usr/bin/true`, the median time per
call fell from 71 ms to 1 ms. Polling `isRunning` every 20 ms took longer.

Install the handler before launching. In the synchronous test fixtures, signal
a semaphore on exit. Drain the shared Git output pipe while the child runs.
Use a separate signal and a bounded wait for the launcher's output reader,
because descendants can hold the pipe open. Keep the process deadline and
the checks on exit status and output. The app's asynchronous ShellClient
has separate cancellation requirements.

The 21 remote launcher tests fell from 12.77 to 3.53 s. Ten repetitions
passed. The 117 CLI socket tests took 6.71 s before and 3.76 s after the
change on four workers. A separate single-worker run took 12.62 s.
Rebalance the bundles after this type of improvement. A faster suite on a
worker that already finishes early does little for the whole command.

The workflow executor already uses nonblocking pipes. In a separate probe
of 1,280 short processes, only three polls ran after every pipe was closed.
Shortening the first empty poll from 20 to 1 ms did not give a consistent
improvement. Leave the executor and its timeout behavior unchanged.

Use the Git executable from the selected Xcode for real Git fixtures in
the Mac tests as well. Make passes the path to the hosts. Put its directory
first in the simulated remote shell after any deliberate test wrapper.
Keep normal discovery available for direct Xcode tests and leave the
mocked command paths unchanged. The 54 remote repository host tests took
10.68 and 10.47 s with ordinary discovery, and 7.36 and 7.30 s with the
explicit executable. The same binary ran all four trials. Check both
paths and the failing worktree creation cases after a Git update.

## Growth across local runs

The temporary directory on the development Mac grew past 108,000 entries.
More than 91,000 were `co.pointfree.Sharing.*.plist` files. Swift Sharing
2.10.1 creates a file-backed suite for `UserDefaults.inMemory` on this OS.
One test run produced 849 such files. No prior files were removed.

Two costs compounded. Git discovery enumerated every ancestor directory to
check three names. Two plain-folder tests took 10.86 and 9.94 s in a loaded
run. Opening each directory and calling `fstatat` on just the marker names
reduced them to 0.001 and 0.002 s on the same machine. Keep the checks for a
dangling `.git` link, a bare repository, a missing directory and a symlinked
ancestor. An error other than a missing marker is inconclusive.

The test hosts now use a new directory for every local run.
`TMPDIR` alone did not change `NSTemporaryDirectory()` on macOS 27.
`scripts/with-test-temp.sh` sends both `TMPDIR` and
`DIRHELPER_USER_DIR_SUFFIX` through Xcode's `TEST_RUNNER_` environment.
The suffix also moves the Darwin user and cache directories. The wrapper
creates all three children and removes only the ones it created. Reuse the
name for one checkout so the build environment stays stable. If a directory
already exists, leave it intact and use a fresh name instead. A nine-byte
suffix made the SSH control path plus the SSH suffix reach 105 bytes. The
seven-byte suffix fits the 104-byte socket field including its terminator.
Hosted Macs already get a fresh user, so they bypass the wrapper.

Recheck this OS-specific behavior after an SDK, macOS or Swift Sharing update.
Count the matching files in `getconf DARWIN_USER_TEMP_DIR` before and after two
complete runs. The count stayed at 93,933 across the two verification runs.
Check the socket limit and the cleanup path after an intentional failure.
Do not sweep the user's temporary directory. Xcode runs started outside Make
do not use this wrapper.

## Login shells left by tests

Opening a native Ghostty surface can start a login shell, including the
developer's normal startup files. The last test of
`WorktreeTerminalManagerTests` only checked the busy and blocked flags.
It created a tab with a real shell. A process trace recorded the shell's
`login` parent starting during that case. The test host exited a few
milliseconds later. The login process moved to launchd and its idle
shell stayed alive. Repeated runs left more processes and pseudo-terminals.

Use `skipsSurfaceCreationForTesting: true` when testing model state, pane
IDs, tab layout, focus routing and observation. Keep the AppKit view,
bridge, split tree and callbacks. The native launch, font adjustment,
mirror and VT integration cases still use real surfaces. One fixture
asserts that the tab has the correct context without a native handle.

To check this after a change, record new `login` process IDs, parent IDs
and start times while the hosts run. Join the parent IDs and times to
the worker and test intervals in the action log. Compare the surviving
processes before and after the full command. Sampling can miss short
processes. Eight full runs observed 91–103 distinct launches per run
before this change. Four repeats observed 36–37, all in the integration
cases, and left no new detached login. All 5,433 identifiers matched.
Do not terminate a shell on the basis of its name or parent ID alone.

## Verify event delivery

The [second attempt of run 3785](https://github.com/onevcat/Prowl/actions/runs/49184469766/attempts/2)
expected three pull request refreshes after selecting a second worktree.
The collector had recorded two. Both the producer and the collector ran
on the main actor. Twenty yields still did not guarantee delivery.
Delaying collection of the third event by 32 turns reproduced the failure
in ten of ten local trials.

Selection commands emit these events synchronously. Subscribing to the
watcher again finishes its previous stream. Read the buffered events of
that stream to completion at each assertion. All three cooldown cases
passed 100 delayed and 200 normal repetitions each. Adding two extra
refreshes produced a count of five and failed the expected count of three.
If the watcher changes to multicast or asynchronous delivery, replace the
stream boundary with an explicit completion signal.

## Decisions and experiments

| Experiment | Result and decision |
| --- | --- |
| Run the previous Xcode passes concurrently | On a hosted Mac, each pass took 46–67 s to reach its first suite, then 89–130 s on a repeat. One mirror test timed out. Keep one action per Mac. |
| Compile tests into a static library behind one bundle | Enumeration looked correct. A focused suite ran zero tests and returned success. Keep native test bundles and the single-target Prowl scheme for focused runs. |
| Vary process count, batch size and Swift Testing concurrency | A wide in-process pool interfered with process cancellation and TCA tests. Nine independent hosts with one Swift Testing worker each let real I/O proceed independently. Two compiler batches per test bundle reduced repeated imports. |
| Increase to twelve native bundles | All four runs matched the inventory. The edited Xcode command alone took 60.01 s. Adding three targets gave little benefit after result checks. Two in-process workers still caused cancellation failures after 30 and 60 s. A mixed-width trial took 34.08 s for execution alone. |
| Compile the app in twelve batches and each test bundle in one | The clean Xcode build took 116.6 s, compared with 112.7 s using the default app batches and two per test bundle. Keep the smaller test batches. |
| Use whole-module compilation for each test bundle with one compiler thread | The cold build took 118.0 s and the full command took 167.68 s. One test edit recompiled the entire affected bundle. The edited run took 95.00 s. Keep incremental compilation. |
| Enable cross-module incremental imports | An added app member still scheduled 472 of 473 test files. Narrow modules limit the cost of test edits. The app interface remains a broad dependency. |
| Disable explicit modules or request partial module emission | Disabling explicit modules did not improve the edited build. The integrated driver appended its own separate emission flag after the override. Keep Xcode defaults. |
| Skip more non-inlinable function bodies during module emission | A direct replay took 12.48 s against 12.03 s with the standard setting. Keep the default. |
| Enable lazy type checking | A compiler trace attributed 11.1 s of a 14.0 s app module emission to semantic analysis. The compiler ignored the lazy option without library evolution. Enabling both took 12.9 s in a direct replay and produced compatibility warnings for app dependencies. Keep normal app semantics. |
| Upgrade SwiftSyntax 602 to 604 for its prebuilt library | SwiftPM staged MacroSupport, but the Xcode graph still compiled SwiftSyntax from source. The cold and edited runs took 195 and 86 s. Keep the existing pin. |
| Build macro executables by hand | Replaying one module emission took 20.03 s with Debug tools and 11.91 s with optimized plugins. Xcode-built optimized tools reproduced the improvement at 21.12 to 12.44 s. Use the generated test xcconfig and let Xcode own the dependency graph. |
| Start the full workspace in every host | Debug tests need AppKit and Ghostty. Skip repository startup. Check for a loaded XCTest class as well as the environment because shells can inherit session variables. |
| Wait for a new animation on every layout callback | A callback that leaves hover unchanged creates no transaction. Assert the return value of each callback and keep the frames from the actual resize. Still drive AppKit through real hover and layout transitions. |
| Reject any occurrence of the digits 7501 in plain-shell output | A working directory can contain those digits. A path ending in `/7501` reproduced the failure. Check for the OSC introducer, number and delimiter together. |
| Use real time for simulated deadlines | Move injected clocks past the deadline at the state transition under test. The late-save test still checks its error code. The watcher still crosses the 300 s safety refresh. Preserve real child processes, socket I/O and AppKit presentation frames. |
| Poll for a child process with yields only | Two hosts that waited for Git at the same time used about 1.3 cores each at priority 46. Git and its scripts ran at priority 31. In 18 of 41 hosted runs `WorktreeCreateIntegrationTests` and `WorktreeListIntegrationTests` stalled together, and three waits passed 30 s. After 10,000 polls, `waitUntil` sleeps 5 ms between polls. Loops that wait for a process or a file event use the same interval. Keep yields for work inside the process. |
| Wait ten scheduler turns for a subscription | [Run 3779](https://github.com/onevcat/Prowl/actions/runs/49168315535/attempts/1) saw one subscription after an overflow instead of two. Delivering the overflow after 100 yields reproduced the failure five times. Use the existing bounded `waitUntil` helper for registration, resubscription and cancellation. Keep the exact count assertions. The delayed case passed 150 repetitions and the three ordinary cases passed 100 each. |
| Run each CLI XCTest in a separate SwiftPM process | Batch methods to avoid hundreds of launches. A four-worker direct run of 117 socket cases took 6.92 s, down from 22.88 s serially. The old teardown removed other workers' sockets and caused five failures. Keep the process ownership check. |
| Parse concatenated CLI logs as one report | The formatter counted only the last XCTest batch and Swift Testing. Format each process separately. Compare the multiset of completed XCTest methods to discovery, even on a zero exit status. |
| Lengthen Mirror waits or start the display earlier | An enlarged 99×46 frame reached a 99×35 terminal. A 99×35 first frame could reach a 49×17 grid. Starting the replica early and isolating its config both failed. Wait for Ghostty's IO grid before sending a frame. Retain full byte equality and the existing deadline. |
| Poll the terminal with the parser deadline clock | The injected clock stayed still during real IO in `MirrorReplicaInputTests`. Both title variants timed out when the grid changed. Keep polling and deadline clocks separate. |
| Let mock workflow scripts exit without reading the request | A delay of 50 ms before process registration reproduced the empty output logs. The child could exit before the app recorded its identity. Read the request in the fixture and verify both the error type and raw output. The registration delay was only a diagnostic. |
| Close the replica as soon as its text matches | Local reflow can show the expected text before the new frame has arrived. A thread sample showed the main thread waiting in `ghostty_surface_free`. Wait for the larger frame's acknowledgement and compare the full VT bytes before forcing the disconnect. The focused case passed 100 repetitions. |
| Read a styled snapshot after seeing the first row | A 200 ms gap between PTY writes reproduced the missing paste marker from a hosted run. Wait for the header and footer in the same styled capture, then pass that capture to the real parser. Both cases passed 80 repetitions. |
| Test late sample attachment with a 0.4 s scheduling margin | Delaying the mock CLI by 0.85 s reproduced the runner failure. Set the fake sample header relative to the capture script's actual answer marker for this case. The separate early and late cases must still reject the response. |
| Use live Git discovery with synthetic repository roots | A hosted selection test waited five seconds for `repositoriesLoaded`. The action arrived after the assertion. Supply root lookup, pruning and web URL results for these synthetic paths. The real Git tests still exercise plain, linked, bare and damaged repositories. |
| Mock only the GitHub CLI when testing pull request mutations | [Run 3775](https://github.com/onevcat/Prowl/actions/runs/49163059966/attempts/1) timed out waiting for the success toast. A six-second delay in `git -C /tmp/repo remote` reproduced the same assertion and two similar failures. Return no Git remote for the synthetic directory, exercise the CLI fallback and check its value in the mutation. All three cases passed 100 repetitions each with no Git process. |
| Put a new tools directory first on PATH | The linker scheduled 68 links instead of two. Relinking the plugins rebuilt their consumers. Add the tools to the existing swift-format directory and keep the order stable. |
| Restore only SwiftPM build products for the embedded executables | A miss required two builds per runner. Cache exact binaries from the smoke job. Retry after the SwiftPM download, then fall back to a local build without depending on another job. |
| Rebuild both package products before every smoke test | With empty build directories, CLI test discovery produced the CLI executable and the relay tests built the relay. On a binary cache hit, run smoke against those tested products. A miss still builds and smoke-tests the tools early so the app jobs can reuse them. |
| Use one large cache for every PR revision | Large entries compete with the default branch's reusable entries. Only main publishes the large caches. Use distinct input timestamps for App and CLI builds. |

## Inspect a hosted attempt

Use the run ID and the attempt number together. For an initial run, measure from
`created_at` to `updated_at`. For a rerun, use the attempt's `run_started_at`.
The original creation time survives every retry. Compare each job's creation,
start and completion. A dependency can delay job creation. Do not add concurrent
job durations to obtain elapsed time.

```bash
run=49134324138
attempt=3
api="repos/onevcat/Prowl/actions/runs/$run/attempts/$attempt"
gh api "$api" --jq '[.created_at,.run_started_at,.updated_at,.conclusion]'
gh api "$api/jobs" --jq '.jobs[] | [.name,.created_at,.started_at,.completed_at,.conclusion] | @tsv'
```

[Run 3759](https://github.com/onevcat/Prowl/actions/runs/49134324138) illustrates
the distinction. UTC times are on 2026-12-13. Push completed at 16:29:06.
The first result arrived 5m34s later. The third finish was 19m09s after the
original trigger. The third attempt waited 4–8 s per job. The remaining time
included the first two attempts and the gaps between reruns.

| Attempt | UTC start to finish | Wall | Inputs |
| --- | --- | ---: | --- |
| [1](https://github.com/onevcat/Prowl/actions/runs/49134324138/attempts/1) | 16:29:11–16:34:40 | 5m29s | Warm app, first manifest save |
| [2](https://github.com/onevcat/Prowl/actions/runs/49134324138/attempts/2) | 16:35:23–16:41:09 | 5m46s | Warm app |
| [3](https://github.com/onevcat/Prowl/actions/runs/49134324138/attempts/3) | 16:41:29–16:48:20 | 6m51s | Deliberate miss for embedded tools |
| [4](https://github.com/onevcat/Prowl/actions/runs/49134324138/attempts/4) | 16:49:04–16:54:14 | 5m10s | Warm app |

The four attempts used the first native bundle configuration. The PR temporarily
populated its own three large caches to model builds after a merge. An unrelated
PR cannot populate the default branch's cache. Budget for the first build after
a merge, eviction, a toolchain change or a dependency change.

After optimizing the macro tools, [the last cache fill](https://github.com/onevcat/Prowl/actions/runs/49142046916)
took 8m33s, including a tools miss and compilation of a missing slice.
[Run 3763](https://github.com/onevcat/Prowl/actions/runs/49143326254/attempts/1)
changed the terminal grid check and an input test. It took 4m25s from creation
to success, or 4m30s from the end of the push. The
[repeat](https://github.com/onevcat/Prowl/actions/runs/49143326254/attempts/2)
took 5m31s. The three build jobs on that attempt took 151, 298 and 321 s.
The slowest job sets the wait, even with matching cache keys.

For a matched incremental comparison, [run 3773](https://github.com/onevcat/Prowl/actions/runs/49160284471)
built a variation of the same two function bodies and one test used on the
development Mac. A temporary rule let only this PR populate its own three
app caches. The next commit restored the previous source and cache policy.
Check for the preceding slice key in each restore log. The app and the
changed test must compile. The setup run includes a miss for the embedded
tools and the time to write all three archives. Report it separately.
After a merge, main supplies the reusable state for ordinary PRs.

Before moving the SDK scan and changing the tool downloads, the next
three attempts took [5m27s](https://github.com/onevcat/Prowl/actions/runs/49161079672/attempts/1),
[5m29s](https://github.com/onevcat/Prowl/actions/runs/49161079672/attempts/2)
and [4m45s](https://github.com/onevcat/Prowl/actions/runs/49161079672/attempts/3).
Each compiled the two changed app sources on every Mac and the one changed
test on slice 0. The three app jobs in the first attempt took 311, 212
and 132 s. The slowest Mac spent 39 s emitting the app module. The fastest
one took 15 s for that task.

## Reusing the Xcode build description

The next comparison included the PR mutation fixture change. Run 3776 took
[5m00s](https://github.com/onevcat/Prowl/actions/runs/49164465136/attempts/1),
[5m39s](https://github.com/onevcat/Prowl/actions/runs/49164465136/attempts/2)
and [4m40s](https://github.com/onevcat/Prowl/actions/runs/49164465136/attempts/3).
The three jobs ran 3, 2 and 3 Swift compile tasks.
The build description took 9.1–15.5 s to create on each runner.

[Run 3777](https://github.com/onevcat/Prowl/actions/runs/49166299052)
temporarily enabled `EnableDebugActivityLogs=YES` for the build process.
The extra log output makes this a diagnostic run. Compare hashes of the
fields in `XCBuildData/*.xcbuilddata/description.signature` across jobs.
Keep the raw contents private. They include process environment values.
See the [Swift Build signature inputs](https://github.com/swiftlang/swift-build/blob/f73113b154a7a06bbbaf1d3166562befd34914ec/Sources/SWBTaskExecution/BuildDescriptionSignature.swift).
The schema and setting can change between Xcode releases.

Even a Mac-only scheme includes the project settings of the iOS client.
In the first trace, the only differences were the expected test slice and
the settings signature for ProwlMirror-iOS. In a local build, changing only
the timestamp of `Mirror/iOS/Config/Project-Debug.xcconfig` invalidated
the build description. Restoring that timestamp brought back the original
signature and Xcode reused the description from disk. A separate probe
changed the inode of the generated test xcconfig without changing its
contents. Xcode reused the description.

Include `Mirror/iOS/Config` among the app's timestamp inputs. Only restore
times for regular tracked files that match the saved content hash. The app
cache key includes the settings and the timestamp script. The Mac build
still ignores the iOS client source files. Check the project list
again when adding a workspace member or a configuration include. Keep the
normal Xcode validation of a restored plan.

In the second diagnostic attempt, the settings signature of ProwlMirror-iOS
was the only change for each corresponding slice. [Run 3778](https://github.com/onevcat/Prowl/actions/runs/49167644942)
prepared new app caches with the iOS settings timestamps. Restoring them
on three new Macs reduced the build description tasks to 0.40, 0.26 and
0.66 s with the same 3, 2 and 3 Swift compile tasks. That first run exposed
the observation test above. Exclude it from successful workflow times.
The [repeat](https://github.com/onevcat/Prowl/actions/runs/49168315535/attempts/2)
took 4m29s. Each build description task took 0.50–0.65 s.

## Invalidate the plan when the generated configuration changes

An unchanged path can hide changed settings. In a local Xcode 27.2 probe,
`build-for-testing` used the same workspace, checkout, command, environment
and build directory. Only the contents of `ProwlTestSlices.xcconfig` changed.
Adding `ActiveAgentEntryPaneTitleTests.swift` to the exclusions kept the
old build description signature. Xcode reported `Using on-disk description`
and the file remained in `ProwlTests.SwiftFileList`. Make checks the file
lists after a test run, but a compiler option can be stale even when every
source is present.

`scripts/test-slices.py --config` returns the SHA-256 of the generated
configuration. Make passes it as `PROWL_TEST_CONFIG_SHA` on the Xcode
command line. In the probe, the changed digest selected a new description
and the file disappeared. Restoring the original settings and digest
brought it back. The next unchanged build reused the description.

For an end-to-end check, move an existing suite to a different entry in
`GROUPS` without adding, renaming or removing any files. Run `make test`.
Confirm the new target in both its Swift input list and the xcresult
action log. Move the suite back, repeat and check plan reuse on one more
unchanged run. Keep the digest independent of wall time, process ID and
revision. Otherwise every edit discards the plan.

In the validation run, `ActiveAgentEntryPaneTitleTests` went from
`ProwlTests` to `ProwlTests1` and back. All four runs matched the same
5,433 identifiers. The first two build description tasks took 2.55 and
2.68 s. Returning to the original plan took 0.30 s, and the next
unchanged run took 0.27 s for this task.

## Asset catalog inputs

The last comparison before this optimization changed two implementation
files and four test files. The three app jobs ran 3, 4 and 3 Swift compile
tasks. The full workflows took
[5m09s](https://github.com/onevcat/Prowl/actions/runs/49169481623/attempts/1),
[4m35s](https://github.com/onevcat/Prowl/actions/runs/49169481623/attempts/2)
and [4m45s](https://github.com/onevcat/Prowl/actions/runs/49169481623/attempts/3).
The median was 4m45s. Each Mac waited 2–8 s for a runner.

Restoring only regular files left one repeated input change. In the first
two [runs with the subscription fix](https://github.com/onevcat/Prowl/actions/runs/49169481623),
Xcode still generated symbols for the same asset catalog in 2.38–7.26 s and
compiled it in 2.08–6.36 s. The tasks can overlap other build work.

Changing only the timestamp of `Assets.xcassets` reproduced both tasks on
the development Mac. Changing just the timestamp of a nested color set did
the same. The timestamp manifest now fingerprints the tracked file paths,
contents and directory names of each catalog. Restore directory times only
when the entire tree matches. Skip the directory restore for additional
files, links and changed, missing or renamed assets. This also lets the
normal Xcode rules detect changes inside an existing group.

In the local experiment, changing all 54 directory timestamps and restoring
them against the same 113 files eliminated both tasks. A color edit that
kept the file size constant ran both tasks and changed `Assets.car`.
Restoring the original color restored the original compiled asset hash.
Check the raw build
log for `GenerateAssetSymbols` and `CompileAssetCatalogVariant` after an
Xcode or catalog layout change. Also check a real asset edit and the
same-size, new file, removed file and symlink cases in
`scripts/test_ci_source_mtimes.py`.

The [matched hosted comparison](https://github.com/onevcat/Prowl/actions/runs/49171918153)
ran the asset tasks on zero of nine Macs, down from nine of nine.
Each attempt compiled 3, 4 and 3 Swift inputs on the three runners.
The workflows took 5m10s, 4m50s and 4m43s, including queue time.
The push to the first green result took 5m15s. The median increased
from 4m45s to 4m50s. The task logs establish less work. They do not
establish an elapsed-time improvement for this particular change.

## Cache restore order

On the first [matched edit](https://github.com/onevcat/Prowl/actions/runs/49161079672/attempts/1)
the SDK file scan took 7.8, 11.4 and 15.3 s on the three Macs. The build
database included a stat cache, but the file system was different on the
new runner. Run the selected Xcode's `clang-stat-cache` while the archives
download. Use a separate directory until the scan and restores finish.
Replace only one matching cache for the selected SDK version and build.
Keep Xcode's own check. A failed scan, missing path or ambiguous match
leaves preparation to Xcode. On the development Mac a separate 1.59 s
scan produced a cache that the same tool validated in 0.02 s.

Starting the scan after the Metal check still left a wait of 10.5–23.0 s
in the nine app jobs of run 3784. Start the scan alongside the Metal
check. The macOS SDK lives outside the Metal volume. Wait for both tasks
before the app build. Compare the completion messages and the time
between the last archive restore and the end of the Metal step.
In the six app jobs of [run 3785](https://github.com/onevcat/Prowl/actions/runs/49184469766)
the median wait fell from 11.91 to 0.54 s. Both attempts finished setup.
Only the first passed all tests, in 4m33s.

SwiftPM also keeps an SDK cache for each package under `.build/out`.
The standalone CLI job can scan the SDK while the packages download.
On an app job that needs a local build of the embedded tools, reuse the
app's scan. Give each build directory an independent copy. A local
probe built two packages, replaced their stale entries with copies of
one scan, and compiled a change in each. Validation took 0.02 and 0.01 s.
If the scan is unfinished, the path is missing or the SDK identifiers
differ, let SwiftPM prepare the cache. Recheck its directory layout
and the `Prepared` messages on both package paths after a toolchain change.

The app runners previously downloaded more than 1 GB each. One [sequential restore](https://github.com/onevcat/Prowl/actions/runs/49149810387)
took 80–91 s per Mac. The local Node action uses the
[Actions cache library](https://github.com/actions/toolkit/tree/main/packages/cache)
to start independent restores together. In the [first trial](https://github.com/onevcat/Prowl/actions/runs/49151178634/attempts/1)
one runner restored the executables, Ghostty, package checkouts and build
state in 2.2, 4.5, 25.4 and 39.9 s respectively. These times overlap.
The full setup still took 63 s including the initial client install, and
the workflow took 6m24s. Include the whole workflow when judging a change.

The full Mise archive was 136.8 MB on the runner. The standalone xcsift
archive was 1.11 MB. After restoring the
workspace and Ghostty, the test command needs only xcsift. Fetch the
generated projects and a copy of xcsift alongside the other archives.
Require exact hits and check the files before skipping the tool install.
Keep the PATH entry for swift-format in place even on this path. Project
generation needs Tuist, and a Ghostty source build needs Zig. Both cases
must be able to use the regular setup. The two-revision comparison still
uses the full tool archive because each checkout can change the project.

The tool archives can also overlap these downloads. Keep the cache keys and
ordered path lists identical to the save steps. A prefix match for build state
is useful, but it must leave the exact-hit flag false. Use only exact matches
for executables. Retain the CLI retry when another worker publishes the
products after the first lookup. The comparison workflow builds two revisions,
so it skips the early binary lookup. A cold runner needs Node and npm for
`npm ci --ignore-scripts`. The checked-in lockfile is local to the action.

The implicit Clang module directory was 310 MB on one Mac, about 146 MB
compressed. Without it a two-file app edit and one test edit regenerated
16 MB and passed the full suite. The trial took 60.76 s. The reverse edit
with the cache restored took 57.73 s. Keep the explicit SDK modules, Swift
products and build database. Check the size and recompilation cost again
if the SDK, module format or C dependencies change.

The three hosted archives fell from 606–607 MB to 486–488 MB.
[Run 3772](https://github.com/onevcat/Prowl/actions/runs/49154999657/attempts/1)
took 5m31s and its [repeat](https://github.com/onevcat/Prowl/actions/runs/49154999657/attempts/2)
took 5m14s. The [untrimmed run](https://github.com/onevcat/Prowl/actions/runs/49153775100)
took 5m12s. The compile task counts stayed the same on all three slices.
The measured benefit is less cache storage and traffic. These samples do
not establish a wall-time reduction.

When package resolution slows down despite a manifest cache hit, compare the
time from the start of the test step to the start of the Xcode action. After
introducing a shell wrapper, this rose from about 10–20 s to 41–48 s on some
runners. The local resolution probe took 2.51 s on a hit, 4.32 s on switching
launchers and 2.54 s on the next invocation through the wrapper. A restored
SwiftPM database can contain entries for an old environment. Include the
launch scripts and Makefile in the cache key so the new entries can be saved.

Concurrent PRs can queue for much longer. Across PRs #1220, #1222, #1223 and
#1224, the last [build and checks](https://github.com/onevcat/Prowl/actions/runs/49051198269)
waited 338 and 689 s. Replaying the four file lists with the scope rules selects
5, 4, 4 and 1 Mac jobs instead of 5 each. This is a job-count comparison.
Measure the next real burst before estimating a queue-time improvement.

## Optional interaction comparison

Keep the [interaction workflow](../057-performance-benchmark-suite/003-interaction-call-path-counts.md)
separate from ordinary PR measurements. In the
[two-revision comparison](https://github.com/onevcat/Prowl/actions/runs/49173621652)
the two apps finished building at 22:49:33 UTC. After the artifact upload,
the job spent another 127 s saving the full tool archive. The progress log
stayed at 50.9% for most of that interval. A slow cache upload can delay
dependent jobs even after both builds succeeded.

Time the first sample separately. LLDB used to handle breakpoints for
all 16 warm-up switches before each app's first sample. In the same run
that sample arrived 284 s into the measurement step on macOS 26 and
187 s into it on macOS 27. The two jobs took 24m51s and 20m45s. Attach after
those switches and keep the settling period. Run the LLDB and timing
comparisons in parallel on separate machines. Keep all timing blocks for
one OS on the same machine. Check for five count samples and twelve
timing samples per interaction and revision. Confirm the revision in
each JSON report against the build artifact.

The [first parallel comparison](https://github.com/onevcat/Prowl/actions/runs/49181503146)
took 24m07s including the 12m45s build job. The two earlier sequential
workflows took 31m03s and 38m53s. The first count samples arrived 87 and
105 s into their measurement steps. The two count jobs took 10m02s and
11m13s. Both timing jobs finished within 7m16s. All four jobs started
within one second of each other. Check the additional runner demand
when using the `perf` label on several PRs at once.

## Upgrade checks

- **Xcode and Swift Testing.** Inspect the Swift driver command lines for
  `SwiftSyntax`, each macro executable, `Prowl` and `ProwlTests`. Check the
  inherited Debug settings. Recheck whether Xcode actually links MacroSupport
  before changing the SwiftSyntax pin. Revalidate
  `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`, language, region and
  `-only-testing` with the trailing parentheses of a Swift Testing method.
- **Tuist and test inventory.** Keep the nine targets, two hidden schemes,
  `GROUPS`, `RUNNERS`, Make worker limits and workflow matrix in sync.
  Verify that the generated project excludes tests from extra targets outside
  the check schemes. Check SwiftFileList paths and the xcresult schema after an
  Xcode update. Add a failing canary, correct it and remove it. Compare sorted
  case identifiers with the regular scheme after each change. Do not hardcode a
  permanent count. A parameterized test is one identifier.
  Xcode's result readers run concurrently after the test action has closed.
  Reading timing logs and validating the same result took 0.71–0.73 s
  together and 1.39–1.47 s in sequence. Test both a missing bundle and
  a failing summary check. A successful metrics export must not mask either.
- **New suites and shared fixtures.** Only source files without cases belong in
  `SUPPORT`. Co-locate internal fixture consumers. Compare the slowest hosts on
  both machines before moving a suite. Balance compile work as well as execution.
  Recheck tests that share ports, defaults, temporary files or the main executor.
- **CLI discovery.** Check the SwiftPM product path, test identifier syntax,
  `xctest -XCTest` selectors, completion lines and Swift Testing count after a
  toolchain change. Compare `make test-cli` with the two separate targets.
  Leave time for process startup on the hosted runner. Verify that concurrent
  runs preserve each other's sockets and still clean up files after a failure.
  Force one failure in each package while the other succeeds. Recheck the
  timing of `Process.waitUntilExit()` and exit notifications after macOS updates.
- **Runner image and Actions.** Check the Xcode build number, absolute workspace
  path, Metal toolchain path, PATH order and macro link count. Remove the Metal
  workaround when fresh images have a stable path. The December runners
  reported that they ran the v4 cache and artifact actions on Node 24
  despite those actions declaring Node 20. Recheck the action runtimes and
  the Node override when updating them. Confirm that restored archives preserve executable
  bits, symlinks, modification times and the expected SwiftPM checkout layout.
- **Cache keys.** Update the generated workspace inputs for new Tuist globs,
  project manifests or generated resources. Update both the local staging
  script and CI tree hash for new package or tool inputs. Use exact keys for
  executable products and generated projects. On a prefix hit for build state,
  restore timestamps only for unchanged content. Test misses as well as hits.
  Check the Node runtime and run
  `node --test .github/actions/restore-macos-caches/restore.test.mjs` when
  updating the cache client. Confirm each restore key in the hosted logs.
- **Job selection.** Revisit `scripts/ci_test_scope.py` if CLI tests read app
  sources, app tests read CLI fixtures, documentation becomes executable, or
  another job embeds a new resource. Preserve both sides of renames. Unknown
  inputs, a missing comparison base and pushes to main run the full workflow
  when it is triggered. Source checks and documentation staging always run.
- **Terminal updates.** When changing Ghostty, repeat startup, relay replacement
  and window growth with no further host output. Confirm the first row, grid
  size and complete VT bytes. Surface size alone does not establish readiness.
