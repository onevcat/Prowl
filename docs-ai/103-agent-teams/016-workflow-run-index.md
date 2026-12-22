# 103.016 — A7: Workflow run index in the coordination store

## Context

Each run folder held two metadata files, `history.json` and `navigation.json`, next to
`run.json`. The three files had to agree, so they had rules for pairs, file identity and
damaged files. Workflow History read all folders to make its list. The store of
[A3](006-coordination-store.md) can hold one row for each run and change it in one transaction.

## Ownership

Schema version 4 adds the table `workflow_runs`: ID, start time, change time, state, finish
time, the folder path relative to the history folder, and a JSON body with the facts that the
list shows. The store owns the index and the state. Files own the content: `run.json`,
`log.md`, `definition/`, `prompts/`, `skills/`, `deliveries/` and `actions/`.

`run.json` is version 2. It has no status, change time or finish time, because a second copy
could disagree with the row. A reader joins the record with the row. The last line of `log.md`
still tells a person how the run ended. An exported ZIP contains the row as `status.json`, so
the archive explains itself: state, start and finish time. For an interrupted run,
`before_interruption` has the step in progress and what it waited for (for example, the delivery
of a role). When the run needed attention, it has the reason and the message instead.

An event row is written only when the state of a run changes or its row is deleted.

## Order of writes

| Operation | Order | After a failure between the steps |
| --- | --- | --- |
| Start | Folder and `run.json`, then row | The start returns `WORKFLOW_FAILED` and removes the new folder. After a crash, the folder has no row and expires. |
| Change | `run.json`, then row | The row is saved also when the file fails, so the state stays correct. The last state of a run gets two more tries, 300 ms apart, before the run releases its folder. If all fail, Prowl sends a notification: the run appears as `interrupted` after a restart. |
| Delete, clear, cleanup | Folder, then row | The next cleanup deletes a finished row that has no folder. |

The store marks active rows `interrupted` when it opens, in one transaction with the events.
Only the owner of the store does this. The app then adds one line to the `log.md` of each run.

## Old runs

**After the upgrade, Workflow History does not show the runs of the last three days that an
earlier version recorded. Their folders stay in `~/.prowl/logs/workflow-runs/` for at most three
days after the run ended, and then Prowl deletes them.** There is no migration, because
history keeps only three days. This sentence belongs in the release notes.

A folder without a row can come from an earlier version, from a second instance or from a
crash during a start. The cleanup uses the modification date of `log.md` as the finish time
(Prowl writes its last line when a run ends), or the date of the folder when there is no log.
These folders count in the 5 GiB budget. They keep the 24-hour window and the protection of a
folder in use. A folder with a damaged record now also expires. Before, it stayed for ever.

## An app without the store

A second instance on the same data folder has no store (A3). An app that cannot open the
database has none either. Workflows still run there, and the app keeps their rows in memory.
Workflow History lists only these runs and shows the reason and the recovery: quit the other
app, then reopen this one. Delete, Clear History and the automatic cleanup are off, because
this app does not know which runs the owner has.

The owner sees the folders of a second instance as folders without a row. A run that is
active in the second instance holds the lock of its folder, so the cleanup of the owner does
not delete it, whatever its age. After the second app quits, the folder expires by age.

## CLI

No command reads history files. `status`, `run`, `cancel`, `deliver` and `read` go through the
socket. When the app is closed, `prowl workflow status <run-id>` returns `APP_NOT_RUNNING` with
a nonzero exit status, and never an empty result. `status` for a run of an earlier version
returns `RUN_NOT_FOUND`.

## Downgrade

An earlier app cannot read a version 2 `run.json`. Workflow History shows the folder as
"Unavailable Run", only under **All Runs**, and `status` returns `RUN_NOT_FOUND`. The app does
not delete the folder and continues the cleanup of its own runs. These folders stay on the
disk until a version with A7 runs again. Then their rows are still there and the normal rules
apply. An earlier app also refuses the version 4 database, as A3 specifies, so its dispatch
receipts are in memory only.

## Checks

- Unit tests: `WorkflowRunIndexTests` (rows, events, restart, second instance, failed store),
  `WorkflowHistoryRetentionTests` (budget, old folders, lost folders, folder in use, export),
  `WorkflowRunAdmissionTests` (failed row), `CoordinationStoreTests` (migration).
- End to end, with two real Debug apps (`main` before A7, and A7) on one temporary data folder:
  folders that the old app wrote, upgrade, `kill -9` and restart, failed row, second instance
  with an active run older than three days, 6 GiB of history, lost folder, closed app,
  downgrade and upgrade again.
- The acceptance pack also checks that no workflow run is active in the store after a restart.

## Not changed here

Two details were there before A7. The details of an interrupted run say "Finished in", with the
time until Prowl opened again. An exported ZIP contains the empty `.occupancy.lock` file.
