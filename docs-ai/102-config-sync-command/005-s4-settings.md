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
- The page is busy from the first request of a chain (Connect, a sync, an abort) to the status read
  at its end, so its own status read never holds the lock when a button can start the next request.
  Connect fixes its request when it is pressed. A failed status read shows **Try Again**. Cancel
  reads the status again and waits (up to about 5 seconds) while the cancelled run still holds the
  lock. Connect, Sync Now and Stop Syncing are not offered while any Git operation or unmerged file
  is in the folder; Stop Syncing also waits while a conflict has no reliable status.
- `SettingsSection.sync` is in the top group after **Remote Mirror**. `SettingsFeature` makes the
  page state when the page opens first and keeps it: a request that the user started runs to its
  end when the user goes to another page or closes the window, and the page reads the status again
  when it shows.
- `gh` is found with `GithubCLIExecutableResolver`, as for the other GitHub features, through the
  bounded `ShellClient.probe()` runner, so a stalled login shell does not hold a sync.
- The conflict follows the backend's validated record (`head`, `merge_head`), not the file names:
  without a valid record, Finish is a pull, as in the backend. The diagnosis of the run that just
  stopped (kinds, a file staged with markers) stays. An error shows at least once: a new visit
  drops it only when the user had the page on screen with it. The section for other Git work has
  **Check Again** and the undo command of a known operation; a conflict without a known operation
  gets `git status`, not a reset.
- Tests: `App/Tests/SyncSettingsFeatureTests.swift` and a selection test in
  `App/Tests/SettingsFeatureTests.swift`.
- Docs: `docs/components/settings.md`, `docs/components/sync-settings.md`.

**Deviations from the plan.**

- **Send Anyway** repeats the run with the findings that the sheet showed (`approvedPushFindings`).
  When a finding entered later, the run stops again and lists the complete set; a commit finding
  always stops it. It
  is not bound to the remote tip; a push that the remote moved under is rejected anyway.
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
