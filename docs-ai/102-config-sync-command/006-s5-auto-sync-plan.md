# 102.006 — S5 plan: automatic sync while Prowl is open

## Context

S1–S4 sync only when the user asks: Connect, **Sync Now**, or `prowl sync`. onevcat asked for a
sync without a button while the app is open: once at launch and after each local change. Decisions
of onevcat (2026-12-13):

- A connection made in the app has automatic sync on. A connection made with the CLI has it off.
  The CLI has no option for it, so that no user thinks that the CLI syncs by itself.
- When automatic sync stops, Prowl sends one notification, and no more until the problem is fixed.
- While it is stopped, the **Sync** row of the Settings sidebar has a badge.
- Loops that the sync itself causes, and the stopped state, need a design.

This amendment replaces the non-goal "Automatic or scheduled sync" for the app. A schedule or a
daemon for the CLI stays a non-goal.

## Change

### Stored setting

`sync.json` gets `auto_sync`, written by setup, read and changed only by the app:

```json
"auto_sync": {
  "enabled": true,
  "destination": "github.com/me/prowl-settings",
  "pause": { "code": "MERGE_CONFLICT", "message": "…", "since": "2026-12-13T10:00:00Z" },
  "episode": { "since": "2026-12-13T09:00:00Z", "notified": true }
}
```

- Setup in the app writes `enabled: true`; `prowl sync setup` writes `enabled: false`. A new setup
  replaces the object. Disconnect removes the file, so the setting with it.
- `destination` is the redacted origin (no credentials) at the time automatic sync was turned on.
- `ConfigSyncState` decodes and writes the object, so a CLI run keeps it. The CLI never shows it:
  not in `status`, not in the contract. A missing object means off (connections from S1–S4).
- `pause` is the stopped state. `episode` is one failure episode: it starts at the first failed
  automatic run (transient or not), holds the one notification latch, and ends only at a recovery
  (see Recovery). Both survive a relaunch, and the engine reads them at launch.
- Only the shared library changes `auto_sync`, under the operation lock, in the same `recording`
  step as `last_run`: the app never saves a snapshot that it read earlier.

### Engine

`ConfigAutoSyncFeature`, a child of `AppFeature`, starts from `AppFeature` `.appLaunched`. It uses the
injected clock and a new `ConfigSync.automaticSync()`: an automatic run never approves a finding.
`automaticSync()` checks again under the operation lock, after the delay, and stops without a
change when one is false:

- `auto_sync.enabled` is true and `pause` is empty (a CLI setup in the meantime turns it off);
- the redacted origin equals `destination`; otherwise it pauses with `ORIGIN_CHANGED` (a remote
  that was pointed to another repository gets nothing without the user);
- no Git work is in the folder: an automatic run never finishes a merge or touches another
  operation.

It then runs the normal `sync` and writes the result, the pause and the episode in one step. The Settings page and the engine read one in-memory state with
`@Shared(.inMemory("configAutoSync"))`: `idle`, `running`, `waiting(retryAt)`, `paused(code)`. The
page shows "Syncing…" and turns off its buttons while the engine runs; the lock already stops two
runs at the same time (`SYNC_BUSY`).

A run is scheduled only when all are true: connected, `enabled`, no `pause`, no Git work in the
folder, and no retry wait (see Triggers). Git work:

All of the automatic state (pause, badge, Resume, `PULL_UNDONE`) applies only while
`auto_sync.enabled` is true, and comes from one function of `enabled`, `pause` and the validated
conflict. The manual Finish and Undo controls of S4 stay as they are, also with automatic sync
off.

- **A sync conflict** (a valid `pending_conflict`), also one from Connect, Sync Now or the CLI,
  counts as a pause for the badge and the page. It sends a notification only when an automatic run
  made it.
- **Other Git work** (a rebase, a merge without a record) makes the engine skip without a pause or a
  notification: the user is in the middle of it.
- **Undo the Pull** of a sync conflict writes the pause `PULL_UNDONE` without a notification:
  otherwise the next run makes the same conflict again. The user runs Sync Now or Resume when ready.

When an engine run ends, an open Settings › Sync page reads the status again, so that Finish and
Undo show for a conflict that the engine made.

### Triggers

| Trigger | Rule |
|---|---|
| Launch | One run 15 s after `.appLaunched`, so that the run does not compete with the start of the app |
| Local change | An FSEvents stream on `<root>/config` and `<root>/sync.json` reports a change in `config/` (not in `config/.git/`, not `.DS_Store`). The run starts after 20 s with no new change, and at most 2 min after the first change of a burst |
| Back to the app | `appActivityChanged(isActive: true)` starts a run when the last run that reached the remote is older than 5 min |
| Retry | After a transient failure: 1, 5, 15, then every 60 min. While a retry waits, the other triggers wait for it too; a success resets it |

The local check runs without the network and without the lock. It uses the backend's
`changedPaths()` (which runs `git --no-optional-locks status`) and counts commits ahead of the
cache ref. It gives one of three answers:

- **yes**: a changed path, or commits ahead of the cache ref;
- **no**: a clean tree and no commit ahead, also a clean tree with an unborn `HEAD` (nothing to
  send);
- **maybe**: commits but no cache ref (a first push, or a branch that the remote does not have),
  or a failed check.

The check answers "is there anything to send?", never "is there anything to receive?": only a run
fetches. So each trigger has one rule by intent:

| Intent | Triggers | Rule |
|---|---|---|
| Bring in remote changes | Launch, return to the app (5 min rule), retry, **Resume** | Runs without the local check |
| Send a local change | A change event in `config/` | Runs on **yes** or **maybe** |
| Follow-up of a run | The check at the end of a run's own window (below) | Runs only on **yes** |

The gates (enabled, pause, Git work, retry wait) apply to all of them. A run never starts the next
run on uncertainty, so a clean empty folder makes one launch run and then waits for an edit. The FSEvents watch is new: the
store watch of 101 watches named files, not the folder tree.

### Loop avoidance

- **Own writes.** Events from the start of a run to 3 s after its end are not triggers. At the end
  of that window the engine always does the local check once, so a user edit during the run is not
  lost.
- **Echo of a pull.** After a pull, the app's stores read the new files. A store that writes them
  again with other bytes makes a real change, and the next run sends it once. When both Macs write
  the same bytes, this ends after one round.
- **Breaker.** An *echo push* is an automatic push whose change arrived less than 60 s after a run
  that brought in changes. Five echo pushes in 60 min pause automatic sync with `AUTO_SYNC_LOOP`
  ("Your settings keep changing"). Ordinary edits, however many, do not count.

### Stale saves after an automatic pull

The stores of 101 refuse a save while a reload is not published, but the reload comes 300 ms after
the change on disk. In that window a save writes the store's old value over the pulled file, and
the next run pushes the reversal. S5 makes this window frequent, so S5 closes it.

`baseline` cannot be the reference: it is the encoded model (defaults for a missing commands file,
normalized JSON), not the bytes on disk. `UserGlobalSettingsStore` gets a second record, `onDisk`:
for each file, what the last actual read found (the bytes, *absent*, or *unreadable*), updated
after each successful write or removal. Before it writes or removes a file, the store reads it
again and refuses with `changedOnDisk` when the result differs from `onDisk`. `baseline` still
selects which files to write. This also covers a manual or CLI pull.

### Pause, notification, badge

| Failure | Result |
|---|---|
| `REMOTE_UNREACHABLE`, `TIMED_OUT`, `SYNC_BUSY`, `CHANGED_DURING_RUN`, `PUSH_REJECTED`, `BEHIND_REMOTE` | Transient: retry, no notification, no badge. After 24 h without a success, it becomes a pause with the last code (a revoked key looks like an unreachable remote) |
| Any other code (conflict, findings, identity, public remote, missing branch, ignored file in the way, …), `ORIGIN_CHANGED` and `AUTO_SYNC_LOOP` | Pause |

The 24 h count starts at `episode.since`, which survives a relaunch, so daily restarts do not
reset it.

- **Notification.** An episode sends at most one system notification ("Automatic sync is paused",
  with the reason), through `SystemNotificationClient`, when it first becomes a pause. A later
  pause in the same episode, with the same code or another one, sends none. Without notification
  permission, nothing is sent and nothing is asked. The tap opens Prowl.
- **Badge.** While a pause is set or a sync conflict is in progress, the **Sync** row of the
  Settings sidebar shows a badge, and the page shows a yellow headline with the reason and
  **Resume Automatic Sync**. Resume is off while Git work is in the folder ("Finish or undo the
  pull first").
- **Recovery.** A successful `sync` (from the page, Finish Sync, `prowl sync`, or an automatic
  run) ends the episode and the pause: only `sync` both brings in changes and sends with the
  outgoing scan. A pull or push alone does not end it. The engine finds a recovery that happened
  while Prowl was closed when it reads `sync.json` at launch, and a live one through the FSEvents
  stream on `<root>`.
- **Resume Automatic Sync** clears the pause (not the episode) and runs once now. Turning automatic
  sync off clears both.

### Settings › Sync

A toggle **Sync automatically while Prowl is open**, with the dim text "When Prowl opens, after
you change a setting, and when you come back to Prowl." The state headline says
"Prowl syncs only when you ask." only when the toggle is off.

### Known limits

- An automatic pull while the user edits a setting: the store refuses the save (see Stale saves),
  and the user makes the edit again on the new value.
- A Mac that stays in front for hours brings in remote changes only on a local change, a return to
  the app, or a launch.

### Tests

Reducer tests with `TestClock`:
- the launch delay, the debounce and the 2 min limit;
- dropped own events, and a single edit during a run that the end-of-window check still sends;
- the activation rule, and a retry wait that gates activation and local changes;
- a conflict from the first Connect, an automatic conflict with the page open, Resume before the
  fix, Undo and then the debounce and activation, and Finish Sync;
- one notification per episode with codes that change (A → B → A), and a pull that does not end
  a push-finding episode;
- the breaker with 13 ordinary edits (no pause) and with repeated echo pushes (pause), then
  Resume.

Shared tests, with real Git:
- `auto_sync` survives a CLI run, and a CLI setup writes `enabled: false`;
- `automaticSync()` makes no commit and no push after a CLI setup in the meantime, with a staged
  merge, and with an origin that points to another repository;
- the local check with an unborn `HEAD`, a missing cache ref and a dirty tree;
- a recovery written while the app is closed, and an episode older than 24 h at launch;
- an empty local folder and an empty remote: one launch run, then no run through several windows
  and debounce periods, until an edit, which is sent;
- a clean second clone with a commit only on the remote: a launch, and a return to the app after
  5 min, each bring the file in (the test checks the file, not only the timer).

Store tests: replace a profile file after load, save another field before the watcher callback,
and get `changedOnDisk` with the pulled file unchanged. The first save of commands and workflow
preferences on a fresh Mac works (the files are absent on disk and in `onDisk`). An edit and a
removal of a valid file that is not in the normalized form work.

Reducer tests also cover a CLI connection (automatic sync off): a conflict, then Undo, and turning
automatic sync off during a conflict. The manual controls stay; no pause, badge or Resume shows.

One test drives the FSEvents watch on a temporary folder. Debug visual check: the toggle, the
paused headline, and the badge.

### Alternatives

| Decision | Chosen | Rejected and why |
|---|---|---|
| Where the setting lives | `sync.json` | Global settings: those sync to the other Macs, and this setting is per Mac |
| Periodic pull while in front | No | A timer that runs Git all day for a change that the next return to the app brings |
| Transient failures | Silent retry, pause after 24 h | Badge on each offline run: a laptop is offline often |
| Unattended authority | Check again under the lock in `automaticSync()` | The app checks before it calls `transfer`: a CLI setup or an origin change can come between the check and the run |
| Loop breaker | Count echo pushes only | Count all pushes: a user who edits often would trip it |
| Watch | FSEvents on `<root>/config` and `<root>/sync.json`, not on `<root>`: the default worktrees are in `<root>/repos`, and a stream there gets the file events of every build | The 101 store watch: it reports only the files of the stores |

## Implementation notes

- Shared: `Shared/Sources/ProwlCLIShared/ConfigSync/ConfigSyncAutomatic.swift` (`ConfigSyncAutoSync`,
  `automaticSync()`, `setAutomaticSync`, `resumeAutomaticSync`, `pauseAutomaticSync`,
  `automaticSnapshot()`, `localCheck()`); `ConfigSync.recordingLocked` applies the episode rules
  in the one save of each run. Tests: `CLI/Tests/ProwlCLITests/ConfigSyncAutomaticTests.swift`.
- Store: `UserGlobalSettingsStore.onDisk` and the check before a write or removal. Tests in
  `App/Tests/UserGlobalSettingsStoreTests.swift`.
- App: `App/Sources/Features/ConfigAutoSync/Reducer/ConfigAutoSyncFeature.swift` (a child of
  `AppFeature`, started on `.appLaunched`, told on `appActivityChanged(isActive: true)`),
  `App/Sources/Clients/ConfigSync/ConfigSyncWatch.swift` (FSEvents; the root goes through
  `realpath`, because FSEvents reports `/private/var/…`). The page and the sidebar read
  `@Shared(.inMemory("configAutoSync"))`; the page reads the status again after each engine run.
  Tests: `App/Tests/ConfigAutoSyncFeatureTests.swift`.
- The automatic pause codes `ORIGIN_CHANGED`, `AUTO_SYNC_LOOP` and `PULL_UNDONE` are app-only:
  they are not in the CLI contract.
- Change in the review of the code: the local check tells an edit (`edited`, not committed) from a
  clean tree with commits ahead (`committed`). A change event sends only `edited` (or `unknown`);
  the follow-up only `edited`. A clean tree with commits ahead is also what a manual pull leaves, so
  it waits for the next remote refresh. This replaces a time window around manual runs. A skipped
  run (Git work, off, paused) has no own window and no follow-up. A successful manual pull, push
  or sync counts as a remote contact for the 5 min rule, and the engine reads the snapshot before
  it decides on a return to the app.

## Refs

PR (S5): to be opened, stacked on #1231.
