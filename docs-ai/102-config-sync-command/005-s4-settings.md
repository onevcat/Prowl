# 102.005 — S4: Settings › Sync

## Context

S1 to S3 made the CLI. S4 gives the same functions to a user who does not use the command line.

## Change

- `App/Sources/Clients/ConfigSync/ConfigSyncClient.swift`: a dependency over the shared
  `ConfigSync` (status, setup, transfer, abort, disconnect), with the data root of the app
  (`ProwlPaths.baseDirectory`). The app's process has the launchd `PATH`, so the client puts
  `/opt/homebrew/bin` and `/usr/local/bin` in front to find `git` and `gh` as a terminal does.
  `ConfigSyncFailure` keeps the conflict and findings details for the page.
- `App/Sources/Features/Settings/Reducer/SyncSettingsFeature.swift` owns the page:
  - **Connect** runs the setup dry run first. `CHOICE_REQUIRED` gives an alert with **Merge Both**
    and **Use the Repository's Settings**. Setup is followed by the first sync.
  - **Sync Now** with **Only Bring In Changes** and **Only Send Changes**; **Cancel** cancels the
    running request.
  - A conflict shows its files, **Copy Prompt for an Agent**, **Undo the Pull**, and **Finish
    Pull** or **Finish Sync** from the stopped action. After the page opens again, the files come from
    the status, and the prompt is made again (without the conflict kinds).
  - `FINDINGS_BLOCK_PUSH` gives a sheet with **Send Anyway**. A commit finding has no
    "anyway": the page shows the error, and the user removes the value.
  - **Stop Syncing…** asks first.
- `SettingsSection.sync` is in the top group after **Remote Mirror**. `SettingsFeature` makes the
  page state when the page opens and removes it when the page closes, which cancels a running
  request.
- Tests: `App/Tests/SyncSettingsFeatureTests.swift` and a selection test in
  `App/Tests/SettingsFeatureTests.swift`.
- Docs: `docs/components/settings.md`, `docs/components/sync-settings.md`.

**Deviations from the plan.**

- **Send Anyway** repeats the run with the findings allowed. It does not bind the allowance to
  the remote tip and `HEAD` that the sheet showed. Only one sync operation runs at a time, and a
  new commit after the sheet would need a new edit.
- The replace choice does not list the profiles that go away. Its text says that this Mac's
  settings folder goes to the Trash.
- The page has no backend picker while Git is the only backend, and **Branch** is under
  **Options**. The copy leads with what a state means for the user (for example "Up to date",
  "This Mac has changes to send", "Some settings changed on two Macs"), with the detail in
  secondary text. A state that needs the user has a yellow icon.
- **Resolve with Agent** is not in S4: **Copy Prompt** covers the hand-off. The open question
  about edits during a pull stays open.

## Verification

Debug visual check in an isolated instance (`PROWL_DEBUG_DATA_DIRECTORY`): not connected; connect to
a local bare repository (setup and first push); connected ("Up to date"); a conflict from **Sync
Now** (with **Finish Sync** and the yellow warning icon); the conflict again after the page and the
app opened again; **Undo the Pull**; and the findings sheet for a token in an outgoing merge commit.

## Refs

PR (S4 of 102).
