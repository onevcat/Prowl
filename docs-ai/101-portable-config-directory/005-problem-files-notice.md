# 101.005 — Notice for Files with a Problem

## Context

The store does not save a change that belongs to a file that it cannot read or write. Before
this change only the log said so: the Settings pages showed the edit as if it was stored. A
synced folder makes such files (conflict markers) more frequent.

## Change

- `UserGlobalSettingsStore.problemFiles()` gives the unreadable files and the files of the
  last save that were not stored.
- `UserGlobalSettingsKey` publishes their paths in `@Shared(.userGlobalSettingsProblemFiles)`
  (in memory) after each load, save and reload.
- `UserSettingsProblemsSection` (`App/Sources/Features/Settings/Views/UserSettingsProblemsSection.swift`)
  shows the paths at the top of the Agent Profiles, Global custom commands and Workflows pages.

With the reload of [004](004-reload-on-external-change.md), an edit that was not stored goes
back to the stored value in the page, and the notice goes away when the file is repaired.

## Open questions

- The notice was not checked in a running Debug app. Its tests cover the published paths.

## Refs

PR: (fill in)
