# 099 — Mirror remote setup: Plan

| | |
| --- | --- |
| **Status** | In progress |
| **Anchor date** | 2026-12-05 |
| **Primary PRs** | #1193 (plan), #1194 (A3), #1195 (A1), #1197 (B1), #1199 (C1a), #1201 (D1), #1202 (D1 follow-up), #1203 (D3a), #1198 (A2), #1200 (B2), #1204 (C1b), #1205 (D2), #1206 (D3b), #1209 (setup polish) |
| **Related** | [053-agent-profiles](../053-agent-profiles/000-plan.md), [067-remote-mirror](../067-remote-mirror/000-plan.md), [084-ssh-remote-folders](../084-ssh-remote-folders/000-plan.md), [089-mirror-ios-redesign](../089-mirror-ios-redesign/000-plan.md), [098-mirror-demo-mode](../098-mirror-demo-mode/000-plan.md), [CLI governance](../060-prowl-cli-targeting-and-contract-governance/000-plan.md), `docs/remote-mirror.md`, `docs/remote-mirror-wire.md` |

## Background

Prowl Mirror can start a session only in a project that the Mac already has and with an
Agent Profile that the Mac already has. The phone can read both lists (`list`, `profiles`)
but cannot change them. Two cases stop a person who is away from the Mac:

- **After pairing.** New Session shows "Open a project in Prowl on the Mac, then refresh."
  or "Configure an Agent Profile in Prowl on the Mac, then refresh."
- **Later.** The repository or the Profile variant that the person needs is not there.

Three independent proposals agreed on the main path: add the
missing item where the person finds that it is missing, in New Session. onevcat's first idea
was two management tabs. The decision is to keep the app agents-first and to put management
on a secondary page (see Alternatives).

Facts from `main` (`6a63d800`) that shape the design:

| # | Fact | Effect |
| --- | --- | --- |
| F1 | Remote commands go through `MirrorCommandService` to `CLICommandRouter`. The allow-list has `list`, `profiles`, `create` and pane input | A new remote ability is a CLI command plus an allow-list entry |
| F2 | `AgentProfilesFeature` keeps a copy of the whole `UserGlobalSettings` and writes the whole value back on each edit. `AgentProfileEditorFeature` keeps a copy of the whole Profile and sends the whole Profile on each change (`profileEdited`) | A Profile written from the phone is lost when the Settings pane saves next. The same write also replaces other settings changed elsewhere in that time (custom commands, workflow settings), which is a defect today |
| F3 | `openRepositories` reports failures only in an alert on the Mac. It shares `CancelID.load` with every repository reload, with `cancelInFlight: true` | A remote add gets no result. Any reload cancels it, and it cancels a reload in progress |
| F12 | `MirrorHost` allows one command in progress per connection: a second, different command closes the connection. On a connection with a pane subscription, the only command without a pane that it accepts is `list` | Setup commands go on the roster connection, one at a time |
| F4 | `prowl open <path>` adds a new root, but it also brings the window to the front, changes the selection and opens a tab | It cannot serve a background add |
| F5 | The first launch seeds one Profile for each installed runtime | An empty Profile list is rare; the frequent need is a variant of a Profile |
| F6 | The Agents screen shows only projects that have a pane | A new project shows only in the New Session project menu |
| F7 | `MirrorLaunchModel` restores the selection from the panes of the project it came from, and the iOS view restores the last Profile | After a save, a reload can replace the new item with an old one |
| F8 | `RemoteFolderListing` lists one folder level with a POSIX `sh` script (name, repository, accessible, hidden; 2000 entries) | The same script can list local folders |
| F9 | Clone lives in `CloneRepositoryView`: no client, no progress, no cancel, no `GIT_TERMINAL_PROMPT=0` | Clone is out of scope (D4) |
| F10 | `MirrorCommand.swift` exists twice (`App/Sources/Features/RemoteMirror/`, `Mirror/iOS/ProwlMirror-iOS/Infrastructure/`) and the copies differ | Each new command would be added twice |
| F11 | The app is not sandboxed. Git on `~/Documents` and similar folders can fail with "Operation not permitted" or cause a macOS permission prompt | Nobody is at the Mac to answer a prompt |

## Goals

- A person with only the phone can add a folder that exists on the Mac as a project.
- A person with only the phone can create an Agent Profile, and edit the basic fields of one.
- After a save, New Session has the new item selected and keeps the typed message.
- A Mac with no project can start its first session from the phone.
- Hosts and clients of older versions keep their present behaviour.

### Non-goals

- Delete, reorder or disable from the phone. Icon, placement, Dedicated Home, Extra
  Arguments and environment values stay on the Mac.
- Clone from a URL (D4): it is the one long operation, and it needs its own progress,
  credentials and recovery rules. New folders on disk, SSH remote projects, workspaces,
  worktree creation.
- Per-launch overrides without a Profile. A share extension. Mac-as-client UI (the Mac
  client keeps New Pane as it is).
- A tab bar.

## Design / Approach

### Trust model

A paired device can already start any Profile, including an Unrestricted one, and run shell
commands (`shell-send`). This entry does not give it a new class of power. It keeps three
limits:

- **Secrets stay on the Mac.** No command returns an environment value. The phone cannot
  set environment values or Extra Arguments. A duplicate copies them on the Mac.
- **Unrestricted needs a confirmation, and the Host enforces it.** The rule applies to the
  mode that takes effect (`effectiveExecutionMode` of the stored result), not to the picker
  value: a duplicate keeps Extra Arguments, so a Profile that shows Standard can run
  unrestricted. See "Unrestricted" under Rules.
- **Changes are visible on the Mac.** Each remote change shows a toast in Prowl on the Mac
  ("iPhone added the project FengNiao") and writes one line to the unified log. There is
  no stored history.

There is no new switch on the Mac (D3).

### Mac commands

Public CLI commands; `MirrorCommandRequest.Command` gets the same case names. Names can
change in review of slice B1/B2.

| Command | Purpose | Receipt |
| --- | --- | --- |
| `profiles runtimes` | Per runtime: installed or not (starts the login-shell probe), which of model, effort and mode it has, and suggestions (adapter list, model catalog, values of other Profiles) | no |
| `profiles add` | Create from fields, or with `duplicate_of` on the Mac. The caller supplies the UUID | yes |
| `profiles update` | Change only the supplied fields of one Profile. Carries `base_revision` | yes |
| `projects suggest` | Git repositories next to the projects the Mac has (their parent folders, one level), not yet added; newest first, at most 50 | no |
| `folders list` | One folder level through the `RemoteFolderListing` script: name, repository, accessible, already added. No files | no |
| `projects resolve` | Read only. For one path: final name, kind, resolved root, already added or not, or `FOLDER_NEEDS_MAC` | no |
| `projects add` | Add one existing folder in the background, with the `expected_root` that `resolve` returned. Returns the worktree ID, kind, resolved root and whether it was already there | yes |

Rules:

- **Profile fields.** The phone reads and writes `name`, `runtime`, `model`,
  `reasoning_effort` and `execution_mode`. `profiles` also returns `revision`,
  `execution_mode`, `effective_execution_mode` and `has_advanced` (true when the Profile has
  environment rows, Extra Arguments or a Dedicated Home).
- **Revision.** `revision` is an opaque token: an HMAC of the whole stored Profile with a
  random key that the app makes at launch and never stores or sends. It changes when any
  field changes, also an advanced field edited on the Mac, and it does not let a client
  test guesses of a secret. After a restart of Prowl every token is new, so an old token
  gives a conflict and never a write. `update` cannot change `runtime`:
  a runtime change resets most fields, so the phone creates a new Profile.
- **Conflicts.** `update` with an old `base_revision` fails with `PROFILE_CONFLICT`. The
  phone reads the Profile again and keeps the person's edit on screen. `add` with
  `duplicate_of` carries the `source_revision` of the Profile the person saw. `add` looks
  for the UUID first: when a Profile with it exists, the Host returns that Profile and does
  not test `source_revision`. A repeat after a restart of the Host therefore returns the
  stored Profile and not a conflict.
- **Unrestricted.** The Host computes the effective mode of the Profile that a request
  would store (create, duplicate or update). When it is unrestricted and the request has no
  `confirm_unrestricted: true`, the Host stores nothing and answers
  `UNRESTRICTED_NEEDS_CONFIRMATION` with the effective mode and its cause (picker or Extra
  Arguments). The phone asks the person and repeats the request with the flag and the same
  revisions, so the confirmation is for the version the person saw. The toast on the Mac
  names the mode.
- **Idempotency and repeats.** A repeated `profiles add` with the same UUID returns the
  stored Profile. `projects add` is idempotent by resolved path. `MirrorCommandService`
  returns the first result for a repeated request ID, during one run of the app. Today the
  iOS client makes a new ID for each call and `commandReceipt` needs a pane subscription,
  so D1 and D2 keep a write request and its ID until a result arrives, and C1 binds a
  retained setup receipt to the device that sent it.
  - The client repeats a write by itself only when the `hostRunID` of the new connection is
    the one it had when it sent the request. Then the same request ID gives the first
    result and no second write.
  - When `hostRunID` differs, the client sends no write. It reads, and the save is done
    only when the read shows the result of that request:
    - `profiles add`: `profiles` has a Profile with the UUID the client made;
    - `profiles update`: each field of the request has the requested value in `profiles`;
    - `projects add`: `projects resolve` reports the expected root as already added.
    In every other case (no match, a partial match, a failed read) the draft stays on
    screen, with the present values of the Mac where they differ, and the person decides
    to submit again.
  - These rules are for the new setup writes. `create` of New Session keeps its present
    behaviour: an uncertain result blocks another creation and is never repeated.
  - A request ID belongs to one request body. The submit after an Unrestricted confirmation
    has a different body, so it gets a new request ID and keeps the revisions.
  - A reload of the list alone is not proof that an add succeeded.
- **Background.** No command changes the selection, the focus or the front window.
- **One command at a time (F12).** The Host rule does not change, so every Host version
  behaves the same. One queue serves every `command` on the roster connection, with one in
  flight: the present `list`, `profiles` and `create` of New Session and the new commands.
  A read that the person no longer needs (they left the screen) leaves the queue. A client
  timeout ends only the wait on the phone; the Host can still be at work on that command.
  So after a timeout the client closes the roster connection and opens a new one before it
  sends the next command, and a write that timed out follows the repeat rules above.
- **Duplicate and Dedicated Home.** A duplicate does not copy Dedicated Home: the new UUID
  would get an empty home without a login. The result has Dedicated Home off, and the phone
  says before the save that the copy uses the default account.
- **Folders that can prompt.** One path policy on the Mac serves `folders list`,
  `projects suggest`, `projects resolve` and `projects add`. A protected location is
  `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library` (which holds iCloud Drive in
  `~/Library/Mobile Documents`) or `/Volumes/*`, unless the path is
  inside a project the Mac already has. The list is provisional (see Open questions). The
  policy is applied before any read, and to every path a command would read:
  - the requested path, after symbolic links are resolved;
  - each child that a listing would probe. The present `RemoteFolderListing` script tests
    every child and its `.git`, so a listing of the home folder would read inside
    `~/Documents`. The local listing does not probe a protected child or a child that is a
    symbolic link into a protected location; it returns the name with `needs_mac`;
  - the Git root that `resolve` or `add` finds. A root in a protected location is refused.
  A refused path answers `FOLDER_NEEDS_MAC`. `projects add` runs the policy again and fails
  with `PROJECT_TARGET_CHANGED` when the root differs from `expected_root`; the phone then
  shows the confirmation again. Every folder command has a timeout.
- **Mirror validation.** `MirrorCommandService.validate` rejects a Profile request that
  carries a field outside the list above, and paths that are not absolute.

Capabilities: `profile-edit-v1` and `project-add-v1`. A client shows
an entry only when the Host lists the capability. On an older Host the present texts stay,
with "Update Prowl on the Mac".

### iOS

**New Session** (main path). The project menu ends with **Add Project…**; the Profile menu
ends with **New Profile…** and **Edit "<name>"…**. Each opens a sheet over New Session. After a
save the sheet closes, and the returned worktree ID or Profile ID is selected. This choice
has priority over the restore logic of F7, and the message stays. The two "…on the Mac, then
refresh" hints become buttons. The screen separates three states: loading, load failed (with
Retry), and no items. When every Profile is unavailable, the screen says why.

**Add Project.**

| Part | Content |
| --- | --- |
| Suggested | The `projects suggest` rows, one tap to add. This is the first screen |
| Browse | Folders from the home folder and from the parents of known projects; one level per screen; marks for repository, already added and no access. A field takes a pasted path |
| Confirm | Before the add, from `projects resolve`: final name, kind and full path. A subfolder of a repository shows the repository root. A name the Mac already has shows its parent path |

**Profile editor.** Agent (installed runtimes first), Name (filled from agent and model),
Model, Reasoning Effort and Mode. Fields follow `profiles runtimes`. **Duplicate** is the
first choice when a Profile exists. An edit sends only changed fields, and says that the
change is saved on the Mac for later sessions. A Profile with `has_advanced` shows "This
Profile has more settings on the Mac."

**Management page** (secondary). Settings → Hosts → a Mac → **Profiles** and **Projects**
lists, reached like the per-Mac notification page. It uses the same sheets.

**After pairing.** When the Host has no project or no available Profile, the empty Agents
screen shows the missing steps with their buttons. A runtime that is installed but has no
Profile shows a one-tap **Add**.

`MirrorDemoHost` and `MirrorUIFixture` answer every new command (their switches are
exhaustive), with state held in memory.

### Slices

One PR for each slice. `main` stays releasable after each.

| Slice | Content | Needs | Behaviour change |
| --- | --- | --- | --- |
| P0 | This plan | — | none |
| A1 | Mac: one Profile write layer (normalize, sanitize, runtime reset, environment policy). The Settings reducers hold `@Shared(.userGlobalSettings)` with no copy. The editor writes by field: each change is merged into the shared Profile by ID, and the values it shows come from the shared Profile, so a change from another writer shows in an open editor and an edit on the Mac replaces only the field the person changed (F2). The one draft that stays local is a name that is empty while the person types; `sanitizedForPersistence` handles it as today | — | fixes the lost-write defect of F2 |
| A2 | Mac: a repository-add function with a result per path, no alert and no selection change. Adds, reloads and the read-change-write of `repository-entries.json` run in one serial lane, so none cancels another (F3). The present UI calls it | — | none intended |
| A3 | Move `MirrorCommand.swift` to `Mirror/Shared` (F10) | — | none |
| B1 | CLI `profiles runtimes / add / update`, `revision` on `profiles`; contracts, `docs/components/cli.md`, prowl-cli skill | A1 | new CLI commands |
| B2 | CLI `projects suggest / resolve / add`, `folders list`; the path policy; same four layers | A2 | new CLI commands |
| C1 | Mirror Host: allow-list, validation, capabilities, device-bound setup receipts, the Unrestricted rule for remote requests, the toast and log line on the Mac; wire and security docs | A3, B1, B2 | Host accepts remote setup |
| D1 | iOS: the command queue of the roster connection and the repeat rules; Profile editor, New Session entries, selection priority, three load states; demo and fixture | C1 | iOS UI |
| D2 | iOS: Add Project (suggested, browse, paste, confirm) on the queue and repeat rules; demo and fixture | C1 | iOS UI |
| D3 | iOS: management page and the after-pairing steps | D1, D2 | iOS UI |
| F1 | Android: the same contract in `LaunchDialog.kt` and Settings | D1, D2 | Android UI |

A1, A2 and A3 can run in parallel; so can B1 and B2. D1 and D2 can run in parallel after
the queue of D1 is agreed; the first of them to merge carries it. iOS is the first
client: the first release is complete at D2 (D3 follows). F1 follows iOS.

### Acceptance

- A Mac with an installed runtime, no project, and a repository in a folder that is not
  protected: pair, then start the first session with only the iPhone. A Mac without any
  runtime says so. A Mac whose only repositories are in protected folders says that the
  folder must be added on the Mac once, and causes no prompt on the Mac.
- A duplicate of a Profile whose Extra Arguments make it unrestricted is not stored until
  the person confirms the effective mode.
- With a typed message, add a project that has no pane and a new Profile. The session
  starts in that folder with that Profile; the message and the Mac's selection are kept.
- The Settings pane is open on the Mac during a remote Profile add: both edits survive.
  The Mac editor is open on the Profile that the phone edits: the editor shows the phone's
  change, and no field of either side is lost without a visible conflict.
- Fast taps (Suggested, then Browse, then a save while `profiles runtimes` runs): the
  connection stays open and each command gets its result.
- A slow command reaches the client timeout and the person sends the next command at once:
  the next command gets its result, and a write that timed out is not stored twice.
- A protected folder, a lost response during a save, a Host restart before the retry, and
  an old Host with a new client: no silent overwrite, no duplicate, and existing sessions
  keep working.
- Released iOS, Android and Mac clients with a new Host: `list`, `profiles` and `create`
  work as before, and the clients ignore the new capabilities and fields.

## Alternatives & decisions

- **Two tabs for Profiles and Repos** (onevcat's first idea) — not chosen: watching agents
  happens on every open and setup happens rarely, and each list belongs to one Mac, so a tab
  needs a Host switcher. The management page can become a tab later.
- **Private Mirror commands** (as `promptRespond`) — not chosen: two entry points for the
  same writes, and agents and scripts get nothing. The CLI route costs the four layers of 060.
- **Allow `prowl open`** — not chosen (F4).
- **Per-launch model and effort** — not chosen now: "Profile settings determine model and
  permissions" stays true.
- **Write-only environment values from the phone** — not in this entry: duplicate
  covers the frequent case without a secret on the wire.

Decisions by onevcat (2026-12-05):

| # | Question | Decision |
| --- | --- | --- |
| D1 | Can the phone create an Unrestricted Profile? | Yes, with a confirmation on the phone |
| D2 | Public CLI commands or private Mirror commands? | Public CLI |
| D3 | A Mac switch "Let paired devices add projects and Profiles"? | No switch |
| D4 | Clone from the phone? | Not in this entry, to keep it simple |

## Open questions

- F11 is read from code and documents. Which folders prompt, and which reads prompt (a
  listing, a test for `.git`, a symbolic link), must be measured on a Mac before B2 fixes
  the protected list.
- The owner accepts the prompt risk: the worst case equals the present state, where the
  folder is added on the Mac once. A remote request must still never cause the first prompt
  for a folder class: a person who returns to an unexplained prompt can deny it, macOS
  remembers the denial, and Prowl on the Mac then loses that class until System Settings
  is changed. So there is no probe of a class without consent.
- B2 measures whether macOS grants per folder class (all of `~/Documents` after one
  consent) and to Prowl as the responsible process. If it does, B2 narrows the policy: a
  class is open when a project the Mac already has is in it, or when Prowl has read it in
  this run; only a class never used in Prowl answers `FOLDER_NEEDS_MAC`, and that message
  can name Full Disk Access as the permanent option. Until the measurement, the rule above
  stays. B2 also measures two cases in which a registered project may not prove access:
  - the project was added with the open panel or by a drag, and macOS recorded consent for
    that folder only;
  - the app was signed again after the project was added (an ad-hoc Debug build asks for
    Desktop, Documents and Downloads again; see `AGENTS.md`).
  If either holds, a registered project is only a start point for browsing, and a class is
  open only on evidence from the present run: Prowl has read it successfully.
- The names of the commands and capabilities.

## Amendments

- 2026-12-05: slice A3, one `MirrorCommand.swift` — see [002-a3-shared-mirror-command.md](002-a3-shared-mirror-command.md)
- 2026-12-05: slice A1, Profile write layer and an editor without a copy — see [003-a1-profile-write-layer.md](003-a1-profile-write-layer.md)
- 2026-12-05: slice B1, `profiles runtimes`, `profiles add`, `profiles update` — see [004-b1-profiles-cli.md](004-b1-profiles-cli.md)
- 2026-12-05: slice C1 is delivered as C1a (Profile half and the shared parts) and C1b (project half) — see [007-c1a-host-profile-setup.md](007-c1a-host-profile-setup.md)
- 2026-12-05: slice D1, iOS command queue and Profile editor — see [008-d1-ios-profile-editor.md](008-d1-ios-profile-editor.md)
- 2026-12-05: slice D3 is delivered as D3a (Profile half) and D3b (project half) — see [011-d3a-ios-profile-management.md](011-d3a-ios-profile-management.md) and [012-d3b-ios-project-management.md](012-d3b-ios-project-management.md)
- 2026-12-05: slice A2, a repository add with a result per folder — see [005-a2-repository-add.md](005-a2-repository-add.md)
- 2026-12-05: slice B2, `projects suggest`, `projects resolve`, `projects add`, `folders list` — see [006-b2-projects-cli.md](006-b2-projects-cli.md)
- 2026-12-05: slice C1b, the Mirror Host accepts project setup — see [009-c1b-host-project-setup.md](009-c1b-host-project-setup.md)
- 2026-12-05: slice D2, iOS Add Project — see [010-d2-ios-add-project.md](010-d2-ios-add-project.md)
- 2026-12-05: setup polish on iOS, and protected folders are tried when the caller names them (replaces "never cause the first prompt" in Open questions) — see [013-setup-polish-and-protected-folder-tries.md](013-setup-polish-and-protected-folder-tries.md)
- 2026-12-08: slice F1, the Android client — see [014-f1-android-setup.md](014-f1-android-setup.md)
