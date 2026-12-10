# 099.014 — F1: Android remote setup

## Context

Slice F1 of [000-plan.md](000-plan.md): the Android client gets the setup that iOS has since
D1–D3 ([008](008-d1-ios-profile-editor.md), [010](010-d2-ios-add-project.md),
[011](011-d3a-ios-profile-management.md), [012](012-d3b-ios-project-management.md)) and the
polish of [013](013-setup-polish-and-protected-folder-tries.md). The rules of the plan do not
change. The Android client also gets the empty-message Chat start of the iOS client
(docs-ai 089, follow-up "Chat first also without a first message").

## Change

- **Command queue** (`Session.command`): every command waits in one queue (a `Mutex`, so a
  cancelled caller leaves it). Before, a second command failed with "Host busy". On the
  roster connection, a command after a timeout or a cancellation goes on a new connection; a
  pane connection keeps the old rule and waits for the late reply. A write can keep its
  request ID and a `CommandRun`, which the session tests at the moment of the send.
- **Repeat rules** (`Setup.kt`: `SetupChannel.write`, `read`, `SetupAnswer`,
  `SetupCommands`): the same rules as `MirrorSetupChannel` on iOS. A cancelled write throws
  `CancellationException` instead of returning an outcome.
- **New Session** (`LaunchDialog`, `LaunchModel`): **Add Project…** ends the project menu and
  **Add Profile…** and **Edit “<name>”…** end the Profile menu, when the Host lists the
  capability. `LaunchModel` pins the saved Profile and the added project (or its root), with
  priority over the last Profile and the project the person started from. A failed load shows
  **Try Again**; the hints for an empty Mac become buttons; the screen says why no Profile can
  start.
- **Profile editor** (`ProfileEditor.kt`), **Add Project** (`AddProject.kt`), management pages
  (`HostProfiles.kt`, `HostProjects.kt`) and the first steps on the empty Agents screen
  (`MissingProfileStep`, `MissingProjectStep`): ports of the iOS models with their states and
  answers. Settings gets **Agent Profiles** and **Projects**, one row for each saved Host.
- **Demo**: `DemoProfileStore` and `DemoProjectStore` answer the setup commands in memory. The
  demo Host lists both capabilities and starts a session in a project that has no pane.
- **Chat start**: a Codex or Claude Code launch without a first message has an empty kickoff.
  The pane opens Chat when the Host reports the agent `pending` or `available`, and Chat says
  "Start the Conversation" while the session has only its start marks.

## Decisions

- **Full-screen dialogs, not bottom sheets.** New Session is a bottom sheet. A form with a
  Save action and a folder browser with its own back stack are Material full-screen dialogs:
  the close icon, the title and the action are in the top app bar, and the system back moves
  one screen back.
- **Refresh buttons, not pull to refresh**, on the setup pages, as in New Session.
- **Model and effort are text fields with a suggestion menu.** An editable exposed dropdown
  of this Material version can take the focus from the field.
- **The setup pages are not in the demo.** iOS shows them only for paired Macs. Instrumented
  tests cover them with the demo stores.

## Verification

- Unit (`./gradlew :app:testDebugUnitTest`): `SessionTest` (queue order, a cancelled waiter,
  a new connection after a timeout, the repeat on the same run, no repeat after a restart,
  the Chat start), `LaunchTest` (pins, a failed load), `ProfileEditorTest`,
  `HostProfilesTest`, `DemoProfileStoreTest`, `AddProjectTest`, `HostProjectsTest`,
  `DemoProjectStoreTest`.
- Instrumented (`./gradlew :app:connectedDebugAndroidTest`, API 36 emulator):
  `NewSessionSetupTest` (a suggested project and a new Profile are selected and the message
  stays), `HostSetupTest` (the first steps, the Profiles page, Done for a project that the
  Mac has).
- On the emulator with the demo: Suggested, Browse, a protected folder, Confirm, Add, Add
  Profile with the Unrestricted confirmation, Edit, a session in the added project, a session
  without a first message.
- Not done: a run against a real Host.
