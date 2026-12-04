# 099.005 — A2: a repository add with a result per folder

## Context

Finding F3 of [000-plan.md](000-plan.md): `openRepositories` showed failures only in an
alert on the Mac, and it shared `CancelID.load` with every reload and removal, with
`cancelInFlight: true`. A reload, a removal or a second add could cancel an add before it
saved its folders. Each writer of `repository-entries.json` also read the list, changed it
and saved it in separate steps, so two writers that overlapped could drop the change of the
other one. Slice B2 needs an add that reports what it did and does not touch the selection.
This slice adds it and moves the present add on the Mac to it. The Mac's add keeps its
behaviour.

## Change

- `RepositoryPersistenceClient.updateRepositoryEntries` reads, changes and saves the saved
  list as one step. `RepositoryEntriesLane` runs these steps one at a time, in the order they
  arrive, and a step runs to its end also when its caller is cancelled. Every writer of the
  list uses it: an add, a removal, and the entry upgrade of a load.
- The entry upgrade of `loadPersistedRepositoryEntries` (kind and root from the disk) still
  runs its Git checks outside the lane. It then applies the upgrades to the list as it is
  at save time, so an add or a removal that saved meanwhile stays.
- `addRepositoryEntries(_:)` resolves each folder as before, saves all of them in one step and
  returns a `RepositoryAddOutcome` for each requested path: `added`, `alreadyAdded`,
  `invalid` or `failed(message)`. It shows nothing and selects nothing.
- An add is no longer part of `CancelID.load`. The add (`openRepositories`,
  `openRemoteRepository`, `addRepositoriesInBackground`) saves first and sends
  `repositoriesAdded`. Then a load on `CancelID.load` runs and ends in
  `openRepositoriesFinished`. That load reads the saved list when it starts, so a newer load
  that replaces it still shows the add.
- `addRepositoriesInBackground(requestID:_:)` is the add for B2. Its outcomes go to
  `backgroundRepositoryAddOutcomes[requestID]` until `backgroundRepositoryAddOutcomesConsumed`.
  It shows no alert and does not change the selection.
- An add from the Mac shows its failures when it has saved (the same alert text) and puts the
  projects it asked for in `repositoryIDsToSelectAfterAdd`. `openRepositoriesFinished` selects
  the first new project from that list only, so a project that a background add saved at the
  same time does not take the selection. `repositoriesLoaded` clears the list.
- `openRepositoriesFinished` loses `invalidRoots` and `openFailures`: the alert comes from
  `repositoriesAdded`.

## Deviations

- The plan puts adds, reloads and the list changes in one serial lane. Only the list changes
  are serial. A load still replaces an older load (`cancelInFlight`), because each load
  reads the list when it starts and the newest load shows every saved change. A serial lane
  for loads would make an add wait for a slow remote host (up to `remoteLoadDeadline`) with
  no gain.
- A removal also saves through the lane, so it cannot drop an add, and it no longer
  cancels an add. `RepositoriesOpenReloadRaceTests.removalThatReplacesAnAddLetsLaterReloadsRun`
  asserted the old result (the removal dropped the add). It is now
  `removalDuringAnAddKeepsBothChanges`.
- An add no longer upgrades the saved entries before it saves. The load after it does, as
  every load does.

## Verification

- New `RepositoriesBackgroundAddTests`: a background add keeps the selection and shows no
  alert, with an outcome per folder; a saved folder reports `alreadyAdded` and saves nothing;
  two overlapping adds keep both folders and get their own outcomes; only the project that
  the Mac added takes the selection; an entry upgrade during an add keeps the add; two list
  changes that overlap run one after the other.
- Updated tests for the new action order: the open tests in `RepositoriesFeatureTests`, the
  folder-open, remote-add and race tests.

## Refs

PR: (this PR).
