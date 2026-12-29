# 016.013 — Native test bundles and CI build slices

See [014](014-test-maintenance.md) for the measurements, rejected alternatives and upgrade checks.

## Context

[011](011-test-shards.md) divided test execution after one build. At 5,433 tests, a
two-file app edit and a test edit took 176 s locally. Emitting the two modules took
45 s of the 64 s Xcode build. Compiling the three changed files took 2.4 s.
An app interface change could also invalidate nearly the entire test module.
In a trial with cross-module incremental imports, the driver still queued 472 of 473
test files after the addition of one member.

The hosted runner has a second cost. In run 49121707509, six separate test commands
took 46 to 67 s to reach the first suite. In the second attempt they took 89 to 130 s,
and a mirror case exceeded its deadline. This ruled out simply overlapping every pass.

## Design

- The Prowl scheme still has a single ProwlTests target. Use it for a debugger,
  `-only-testing`, and the existing benchmark and contract commands.
- `make test` uses the hidden ProwlChecks scheme. Xcode builds and runs nine bundles
  in one action. Each gets its own app host and main thread. The Swift Testing width
  is one per host. This keeps TCA's main serial executor out of concurrent I/O tests
  and avoids starting a worker pool for each shard.
- CI uses two parallel jobs for the Mac suite (three before [015](015-shared-acceptance-app.md)).
  Each uses ProwlCIChecks to compile three bundles. Source checks start immediately. A Linux job selects independent
  App and CLI jobs from the merge tree. Each test source belongs to one bundle
  across the jobs. The jobs share the same app and package definitions.
- `scripts/test-slices.py` groups files that share fixtures and distributes the slowest
  suites. A stable hash assigns other files. Add a new test normally. Keep fixture
  consumers in the same group or extract the fixture into a file in `SUPPORT`. Never
  put test cases there. Keep the benchmark extensions together with their root suite.
- Make supplies exclusions in a generated xcconfig. The extra targets exclude Swift
  files by default. There is no source roster in the generated project to refresh.
  Make passes the digest of the configuration as a build setting. This changes
  the build plan when a suite moves or a compiler option changes. Two compiler
  batches per test module limit repeated parsing of the same imports.
- After the run, compare each target's actual SwiftFileList with the planned inputs.
  Require each bundle in xcresult, reject repeated case identifiers and check the
  total against the result summary. The logs artifact includes the sorted identifier
  list. Parameterized cases count once per test in this list.
- A static library linked into ProwlTests preserved the enumeration, but a command
  selecting one of its suites reported success with zero cases. Use native unit-test
  targets instead. Compare executed identifiers as well as counts when changing this.

## Host and build state

The Debug test host initializes AppKit and libghostty without launching a workspace.
It checks for a loaded XCTest class because a child shell can inherit the session
environment. Make also removes inherited XCTest session variables. A stale session
left SwiftPM's XCTest process waiting for the IDE before it ran the first test.

Normal Debug builds retain their Xcode settings. Test builds use a separate DerivedData
directory per checkout and omit indexing and debug symbols. The local compiler cache
survives removal of the test directory. CI disables compiler caching and restores
incremental state for the slice. Only main publishes large cache entries.

The app jobs restore the generated workspace and the two embedded tools on exact input
matches. Prepare SwiftPM products before restoring Xcode's content-checked timestamps
for Shared and the relay. Keep the PATH passed to Xcode stable. Moving an existing
directory to the front forced 68 links instead of two and rebuilt macro consumers in
run 49123583338. The CI tools now share the existing swift-format directory.

Only the test xcconfig optimizes SwiftSyntax and the compiler plugins that use it.
The compiler runs these tools when it emits Prowl, even after a function-body edit.
The app, runtime libraries and tests keep their inherited optimization level.

The late-save test advances its injected time at the start of an add. The remote
watcher test still crosses the 300 s safety refresh without driving thousands of
unnecessary poll cycles.

`make test-cli` builds and lists the package tests once. It distributes XCTest
methods among a small number of processes and leaves Swift Testing to SwiftPM.
Run eight workers locally and four on hosted Macs. Set `PROWL_CLI_TEST_WORKERS`
to adjust the limit. The separate unit and integration targets still work.
Check the actual XCTest method names against discovery and the Swift Testing
count against its summary. The relay remains a separate package.

Each mock server unlinks its own socket. The cleanup for a killed process checks
the PID in the filename and the file type and owner. Removing all files with the
same prefix can disconnect another worker during an active test.

The real terminal tests also exposed a race in the Mac display replica. Ghostty
reports a requested surface size before its IO thread has resized the terminal.
A large initial frame can scroll its first rows into history. The replica checks
the viewport cell offsets on the first frame and grid changes under the existing
parse deadline. A steady grid keeps the direct send path. The regression test
enlarges a quiet host and compares the complete VT snapshot without another write.
The parse timeout uses the injected clock. Polling a real terminal uses the real
clock, so a test can keep its timeout clock still during a resize.
