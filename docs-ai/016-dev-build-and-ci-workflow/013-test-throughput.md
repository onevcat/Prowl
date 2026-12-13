# 016.013 — Build and test throughput

## Context

The previous shard design resolves the workspace for enumeration and for every test
process. The three groups with real I/O deadlines run one after the other after all
bulk shards finish. CI also builds the embedded executables separately from the CLI
tests. In run 49116857179, preparation took 304 s and the build and tests took 637 s.
That change added Shared sources and recompiled the app and test modules.

## Approach

Measure empty DerivedData, retained data with two implementation edits and a test edit,
and interface changes separately. Use the same test inventory and check every result.
Keep the I/O suites in separate processes. Measure runner preparation, compilation and
test execution separately from the parallel checks. Use cache entries only for the
inputs that produced them and keep a working miss path.

## Change

- The Debug XCTest host initializes AppKit and libghostty without launching a workspace in
  every test process. The host checks for a loaded XCTest class because child shells can
  inherit the session environment. Make also removes the parent session from its commands.
- The test build uses its own DerivedData directory per checkout. It omits indexing and
  debug symbols. The local compilation cache survives removal of that directory. CI
  disables it to keep the transferred state small. Normal Debug builds keep their settings.
  Enumerate and execute from the generated run specification. Disable Xcode worker pools inside
  the shards. The three isolated passes can run
  beside the bulk shards. Wait for every process and fail if any pass fails.
- The late-save test advances the injected time when the add starts. It previously polled
  for 30 s of real time. The timeout response and subsequent notification are still checked.
- In CI, run package tests independently of the checks. The app job can restore the exact
  embedded tools and generated workspace. On a miss it builds the tools or runs Tuist.
  Xcode restores its own Shared and relay input times after SwiftPM finishes. The CLI
  job keeps its separate history. Each restore checks file content against its manifest.
- Make checks the source names, contents, compiler and embedded executable before starting
  SwiftPM. A source deletion or a Release copy invalidates the debug stamp.
- Use four SwiftPM workers for CLI unit tests. Keep real socket integration tests serial.
  A four-worker trial missed five socket requests on this Mac.
