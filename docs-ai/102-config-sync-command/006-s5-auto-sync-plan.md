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
  "pause": { "code": "MERGE_CONFLICT", "message": "…", "since": "2026-12-13T10:00:00Z" },
  "notified_code": "MERGE_CONFLICT"
}
```

- Setup in the app writes `enabled: true`; `prowl sync setup` writes `enabled: false`. A new setup
  replaces the object. Disconnect removes the file, so the setting with it.
- `ConfigSyncState` decodes and writes the object, so a CLI run keeps it. The CLI never shows it:
  not in `status`, not in the contract. A missing object means off (connections from S1–S4).
- `pause` is the stopped state; it survives a relaunch. `notified_code` is the code of the last
  notification; only a successful run clears it (see Notification).

### Engine

`ConfigAutoSyncFeature`, a child of `AppFeature`, starts from `AppFeature.task`. It uses
`ConfigSyncClient` (`transfer(.sync, [])`: an automatic run never approves a finding) and the
injected clock. The Settings page and the engine read one in-memory state with
`@Shared(.inMemory("configAutoSync"))`: `idle`, `running`, `waiting(retryAt)`, `paused(code)`. The
page shows "Syncing…" and turns off its buttons while the engine runs; the lock already stops two
runs at the same time (`SYNC_BUSY`).

A run happens only when all are true: connected, `enabled`, no `pause`, and no Git work in the
folder (`git_operation` empty, no unmerged path). Git work makes the engine skip without a pause
or a notification: the user is in the middle of it, and the page already shows it.

### Triggers

| Trigger | Rule |
|---|---|
| Launch | One run 15 s after `AppFeature.task`, so that the run does not compete with the start of the app |
| Local change | An FSEvents stream on `<root>` reports a change in `config/` (not in `config/.git/`, not `.DS_Store`). The run starts after 20 s with no new change, and at most 2 min after the first change of a burst |
| Back to the app | `appActivityChanged(isActive: true)` starts a run when the last run that reached the remote is older than 5 min |
| Retry | After a transient failure: 1, 5, 15, then every 60 min; a success resets it |

The local-change trigger first does a local check without the network and without the lock
(`git status --porcelain --no-optional-locks`, `git rev-list --count <cache>..HEAD`). It starts a
run only when there is something to send. The FSEvents watch is new: the store watch of 101
watches named files, not the folder tree.

### Loop avoidance

- **Own writes.** Events from the start of a run to 3 s after its end are dropped. The run commits
  what it saw, and the local check then decides whether a change is left.
- **Echo of a pull.** After a pull, the app's stores read the new files. A store that writes them
  again with other bytes makes a real change, and the next run sends it once. When both Macs write
  the same bytes, this ends after one round.
- **Breaker.** More than 12 automatic pushes in 60 min pause automatic sync with
  `AUTO_SYNC_LOOP` ("Your settings keep changing"). Manual runs do not count.

### Pause, notification, badge

| Failure | Result |
|---|---|
| `REMOTE_UNREACHABLE`, `TIMED_OUT`, `SYNC_BUSY`, `CHANGED_DURING_RUN`, `PUSH_REJECTED`, `BEHIND_REMOTE` | Transient: retry, no notification, no badge. After 24 h without a success, it becomes a pause with the last code (a revoked key looks like an unreachable remote) |
| Any other code (conflict, findings, identity, public remote, missing branch, origin mismatch, ignored file in the way, …) and `AUTO_SYNC_LOOP` | Pause |

- **Notification.** A pause sends one system notification ("Automatic sync is paused", with the
  reason), through `SystemNotificationClient`, only when `pause.code != notified_code`. A pause
  that comes back with the same code, after **Resume** without a fix or after a relaunch, sends
  none. Without notification permission, nothing is sent and nothing is asked.
- **Badge.** While `pause` is set, the **Sync** row of the Settings sidebar shows a badge, and the
  page shows a yellow headline with the reason and **Resume Automatic Sync**.
- **Resume.** A pause ends with:
  - any successful run from the page or the CLI (a `last_run` with `result: ok`, action `sync`,
    `pull` or `push`, after `pause.since`; the engine sees it through the FSEvents stream on
    `<root>`);
  - **Resume Automatic Sync**, which clears `pause` and runs once now;
  - turning automatic sync off.

  A success also clears `notified_code`. Finish Pull or Finish Sync after a conflict is such a
  success.

### Settings › Sync

A toggle **Sync automatically while Prowl is open**, with the dim text "When Prowl opens, after
you change a setting, and when you come back to Prowl." The state headline says
"Prowl syncs only when you ask." only when the toggle is off.

### Known limits

- An automatic pull while the user edits a setting: the stores refuse a save over a file that
  changed on disk (101), and the user saves again. S5 makes this case more frequent, not new.
- A Mac that stays in front for hours brings in remote changes only on a local change, a return to
  the app, or a launch.

### Tests

Reducer tests with `TestClock`: the launch delay, debounce and the 2 min limit, dropped own
events, the local check, the activation rule, the backoff and the 24 h rule, pause per code,
notify once per code, resume by success, Resume and toggle, and the breaker. Shared tests:
`auto_sync` survives a CLI run, setup from the CLI writes `enabled: false`, and the local check.
One test drives the FSEvents watch on a temporary folder. Debug visual check: the toggle, the
paused headline, and the badge.

### Alternatives

| Decision | Chosen | Rejected and why |
|---|---|---|
| Where the setting lives | `sync.json` | Global settings: those sync to the other Macs, and this setting is per Mac |
| Periodic pull while in front | No | A timer that runs Git all day for a change that the next return to the app brings |
| Transient failures | Silent retry, pause after 24 h | Badge on each offline run: a laptop is offline often |
| Watch | FSEvents on `<root>` | The 101 store watch: it reports only the files of the stores |

## Refs

PR (S5): to be opened, stacked on #1231.
