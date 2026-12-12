# 101.004 — Reload on External Change

## Context

After S1 the app read the split files at launch only. A user who pulls the config folder had
to start Prowl again. The cost of a watcher decided whether to remove that limit: it is
event-driven, so an idle app does no work.

## Change

- `SettingsFileStorage.watch` (optional; the live storage only) reports a change of a set of
  paths. The live one uses the existing `WorkflowChangeWatcher` (one vnode source per path)
  behind `SettingsFileChangeDebounce` (300 ms), because a checkout writes many files.
- `UserGlobalSettingsStore.watchedPaths()` gives the config folder, the profiles folder, the
  fixed files, and the folder and file of each profile. A folder reports entries that come and
  go, also an atomic replacement; a file reports a write in place.
- `UserGlobalSettingsStore.reloadIfChanged()` reads the files again and returns the value only
  when it differs from the value of the last load or save. The app's own saves change the
  files too, and give `nil`.
- `UserGlobalSettingsKey.subscribe` starts a `UserGlobalSettingsWatchSession`. After each
  change it reloads, yields a different value to the shared reference, and starts a new watch
  for the new set of paths.

The files win: if the shared value holds a change that the store could not save, the next
reload replaces it with the value on disk. Thus the Settings UI shows what is stored.

A save can have a value from before a reload. Compared with the new files, that value would
undo the change from outside (remove a pulled profile). The store refuses such a save
(`changedOnDisk`) in two cases: from a reload that found a different value until
`didPublishReload()`, and when a reload finished while the save waited for the store lock
(the save reads `reloadGeneration()` before the wait). The one edit is lost and the page shows
the new value. Not covered: a save whose value Sharing took before the update of the shared
reference, and whose call to the store starts after it.

## Known limits

The shared value changes at once, but some consumers keep a copy of it:

- The Global custom commands page takes the stored list at its next edit (that one edit is
  dropped), so that an old copy does not remove commands that came in the meantime.
- The commands and shortcuts of the selected worktree change at the next selection change.
- The Workflows page shows changed preferences after its next refresh.
- An open profile editor for a profile that another program removed stays open; its edits
  have no effect.

## Verification

In an isolated Debug instance with a copy of real data, `prowl profiles list` showed each of
these in 2 seconds or less, with no restart: an edit in place, an atomic replacement, a new
profile folder, and the removal of all profile folders.

## Refs

PR #1222
