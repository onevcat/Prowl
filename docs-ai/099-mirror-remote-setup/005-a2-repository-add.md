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
- `saveRepositoryEntries` now throws when the file cannot be written, and the live client then
  puts the previous list back in memory. An add whose save fails reports each folder as
  `failed`, and a retry saves it (it does not see an `alreadyAdded` that only memory had).
- The entry upgrade of `loadPersistedRepositoryEntries` (kind and root from the disk) still
  runs its Git checks outside the lane. It then applies the upgrades to the list as it is
  at save time, so an add or a removal that saved meanwhile stays.
- `addRepositoryEntries(_:)` resolves each folder as before, saves all of them in one step and
  returns a `RepositoryAddOutcome` for each requested path: `added`, `alreadyAdded`,
  `invalid` or `failed(message)`. It shows nothing and selects nothing.
- An add is no longer part of `CancelID.load`. The add (`openRepositories`,
  `openRemoteRepository`, `addRepositoriesInBackground`) saves first and sends
  `repositoriesAdded`. Then a load on `CancelID.load` runs and ends in
  `openRepositoriesFinished`. That load reads the saved list when it starts (with the entry
  upgrade of every load), so a newer load that replaces it still shows the add.
- A removal works the same way: it saves outside `CancelID.load`, then sends
  `repositoryEntryRemoved`, which starts the load of the list that it saved. A load that
  replaces the removal's work no longer leaves the removed project on screen. The removal
  loads the list that it saved and does not read it again: any change saved after it reports
  later and starts a newer load. The fallback to
  the roots on screen applies only when the saved list was empty also when the removal read
  it.
- `addRepositoriesInBackground(requestID:_:)` is the add for B2. Its outcomes go to
  `backgroundRepositoryAddOutcomes[requestID]` until `backgroundRepositoryAddOutcomesConsumed`.
  It shows no alert and does not change the selection.
- An add from the Mac shows its failures when it has saved (the same alert text) and puts the
  projects that it saved (`added`) in `repositoryIDsToSelectAfterAdd`.
  The first load that shows one of them selects it, by ID, also when an earlier load already
  showed it: the add's own load, or a removal's load that replaced it. A project that a
  background add saved at the same time does not take the selection.
- `openRepositoriesFinished` loses `invalidRoots` and `openFailures`: the alert comes from
  `repositoriesAdded`.

## Deviations

- The plan puts adds, reloads and the list changes in one serial lane. Only the list changes
  are serial. A load still replaces an older load (`cancelInFlight`): a load starts only after
  the change that it shows is saved, and reads a list at least that new, so the newest load
  shows every saved change. A serial lane
  for loads would make an add wait for a slow remote host (up to `remoteLoadDeadline`) with
  no gain.
- A removal also saves through the lane, so it cannot drop an add, and it no longer
  cancels an add. `RepositoriesOpenReloadRaceTests.removalThatReplacesAnAddLetsLaterReloadsRun`
  asserted the old result (the removal dropped the add). It is now
  `removalDuringAnAddKeepsBothChanges`.
- An add no longer upgrades the saved entries before it saves. The load after it does, as
  every load does.
- Re-adding a folder that is saved but did not load no longer selects it. Only a folder that
  the add saved takes the selection.

## Left for B2

- A background add can arrive before the first live load. Its load then replaces the launch
  load and ends in `openRepositoriesFinished`, which skips the work that only
  `repositoriesLoaded` does. B2 holds a remote add until the launch load is done.
- `backgroundRepositoryAddOutcomes` keeps an outcome until its caller sends
  `backgroundRepositoryAddOutcomesConsumed`. The B2 command sends it also when it times out
  or is cancelled.

## Verification

- New `RepositoriesBackgroundAddTests`: a background add keeps the selection and shows no
  alert, with an outcome per folder; a saved folder reports `alreadyAdded` and saves nothing;
  two overlapping adds keep both folders and get their own outcomes; only the project that
  the Mac added takes the selection, also when another load showed it first; an entry upgrade
  during an add keeps the add; two list changes that overlap run one after the other.
- New race tests `addThatEndsDuringARemovalKeepsTheProjectRemoved` and
  `removalThatReplacesTheLoadOfAnAddSelectsTheAddedProject`; `aFailedSaveReportsTheFolderAsFailed`;
  `RepositoryPersistenceClientTests.aFailedSaveOfRepositoryEntriesThrowsAndKeepsTheList`.
- Updated tests for the new action order: the open tests in `RepositoriesFeatureTests`, the
  folder-open, remote-add and race tests.

## Refs

PR: #1198.
