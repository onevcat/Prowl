# 099 — Mirror remote setup: Plan

| | |
| --- | --- |
| **Status** | Planned |
| **Anchor date** | 2026-12-05 |
| **Primary PRs** | (this plan) |
| **Related** | [053-agent-profiles](../053-agent-profiles/000-plan.md), [067-remote-mirror](../067-remote-mirror/000-plan.md), [084-ssh-remote-folders](../084-ssh-remote-folders/000-plan.md), [089-mirror-ios-redesign](../089-mirror-ios-redesign/000-plan.md), [098-mirror-demo-mode](../098-mirror-demo-mode/000-plan.md), [CLI governance](../060-prowl-cli-targeting-and-contract-governance/000-plan.md), `docs/remote-mirror.md`, `docs/remote-mirror-wire.md` |

## Background

Prowl Mirror can start a session only in a project that the Mac already has and with an
Agent Profile that the Mac already has. The phone can read both lists (`list`, `profiles`)
but cannot change them. Two cases stop a person who is away from the Mac:

- **After pairing.** New Session shows "Open a project in Prowl on the Mac, then refresh."
  or "Configure an Agent Profile in Prowl on the Mac, then refresh."
- **Later.** The repository or the Profile variant that the person needs is not there.

Three independent proposals (onevclaw, onevfur, onevpaw) agreed on the main path: add the
missing item where the person finds that it is missing, in New Session. onevcat's first idea
was two management tabs. The decision is to keep the app agents-first and to put management
on a secondary page (see Alternatives).

Facts from `main` (`6a63d800`) that shape the design:

| # | Fact | Effect |
| --- | --- | --- |
| F1 | Remote commands go through `MirrorCommandService` to `CLICommandRouter`. The allow-list has `list`, `profiles`, `create` and pane input | A new remote ability is a CLI command plus an allow-list entry |
| F2 | `AgentProfilesFeature` loads the whole `UserGlobalSettings` once and writes the whole value back on each edit. `UserGlobalSettingsKey.subscribe` does nothing | A Profile written from the phone is lost when the Settings pane saves next |
| F3 | `openRepositories` reports failures only in an alert on the Mac, and runs with `cancelInFlight: true` | A remote add gets no result, and a second add cancels the first |
| F4 | `prowl open <path>` adds a new root, but it also brings the window to the front, changes the selection and opens a tab | It cannot serve a background add |
| F5 | The first launch seeds one Profile for each installed runtime | An empty Profile list is rare; the frequent need is a variant of a Profile |
| F6 | The Agents screen shows only projects that have a pane | A new project shows only in the New Session project menu |
| F7 | `MirrorLaunchModel` restores the selection from the panes of the project it came from, and the iOS view restores the last Profile | After a save, a reload can replace the new item with an old one |
| F8 | `RemoteFolderListing` lists one folder level with a POSIX `sh` script (name, repository, accessible, hidden; 2000 entries) | The same script can list local folders |
| F9 | Clone lives in `CloneRepositoryView`: no client, no progress, no cancel, no `GIT_TERMINAL_PROMPT=0` | Clone needs its own slice |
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
- New folders on disk, SSH remote projects, workspaces, worktree creation.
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
- **Unrestricted needs a confirmation** on the phone, as the Mac editor needs one.
- **Changes are visible on the Mac.** Each remote change shows a notification on the Mac and
  is kept on the device's row in **Paired Devices** (device, time, what changed).

There is no new switch on the Mac in this plan (see D3).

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
| `projects add` | Add one existing folder in the background. Returns the worktree ID, kind, resolved root and whether it was already there | yes |
| `projects clone` | Start a clone job (slice E1) | yes |

Rules:

- **Profile fields.** The phone reads and writes `name`, `runtime`, `model`,
  `reasoning_effort` and `execution_mode`. `profiles` also returns `revision` (a hash of
  the stored Profile), `execution_mode` and `has_advanced` (true when the Profile has
  environment rows, Extra Arguments or a Dedicated Home). `update` cannot change `runtime`:
  a runtime change resets most fields, so the phone creates a new Profile.
- **Conflicts.** `update` with an old `base_revision` fails with `PROFILE_CONFLICT`. The
  phone reads the Profile again and keeps the person's edit on screen.
- **Idempotency.** A repeated `profiles add` with the same UUID and the same fields returns
  the stored Profile. `projects add` is idempotent by resolved path. A client repeats an
  uncertain request with the same request ID; `MirrorCommandService` already returns the
  first result for it. A reload of the list is not proof that an add succeeded.
- **Background.** No command changes the selection, the focus or the front window.
- **Folders that can prompt.** `folders list`, `projects suggest` and `projects add` do
  not touch `~/Desktop`, `~/Documents`, `~/Downloads`, `~/Library` or `/Volumes/*` unless the
  path is inside a project the Mac already has. They answer `FOLDER_NEEDS_MAC`. Every folder
  command has a timeout. The list is provisional (see Open questions).
- **Mirror validation.** `MirrorCommandService.validate` rejects a Profile request that
  carries a field outside the list above, and paths that are not absolute.

Capabilities: `profile-edit-v1`, `project-add-v1`, later `project-clone-v1`. A client shows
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
| Confirm | Before the add: final name, kind and full path. A subfolder of a repository shows the repository root. A name the Mac already has shows its parent path |
| Clone from URL | Slice E1 |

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
| A1 | Mac: one Profile write layer (normalize, sanitize, runtime reset, environment policy) used by the Settings reducers; the Settings pane follows the shared settings (F2) | — | none |
| A2 | Mac: a repository-add function with a result per path, no alert, no selection change, serialized (F3). The present UI calls it | — | none |
| A3 | Move `MirrorCommand.swift` to `Mirror/Shared` (F10) | — | none |
| B1 | CLI `profiles runtimes / add / update`, `revision` on `profiles`; contracts, `docs/components/cli.md`, prowl-cli skill | A1 | new CLI commands |
| B2 | CLI `projects suggest / add`, `folders list`; protected-folder rule; same four layers | A2 | new CLI commands |
| C1 | Mirror Host: allow-list, validation, capabilities, Mac notification and device record; wire and security docs | A3, B1, B2 | Host accepts remote setup |
| D1 | iOS: Profile editor, New Session entries, selection priority, three load states; demo and fixture | C1 | iOS UI |
| D2 | iOS: Add Project (suggested, browse, paste, confirm); demo and fixture | C1 | iOS UI |
| D3 | iOS: management page and the after-pairing steps | D1, D2 | iOS UI |
| E1 | Clone: Mac clone client (no prompt, timeout, stages), `projects clone`, pending state in `list`, iOS screen | A2, C1 | clone from the phone |
| F1 | Android: the same contract in `LaunchDialog.kt` and Settings | D1, D2 | Android UI |

A1, A2 and A3 can run in parallel; so can B1 and B2, and D1 and D2.

### Acceptance

- A Mac with an installed runtime and no project: pair, then start the first session with
  only the phone. A Mac without any runtime says so.
- With a typed message, add a project that has no pane and a new Profile. The session
  starts in that folder with that Profile; the message and the Mac's selection are kept.
- The Settings pane is open on the Mac during a remote Profile add: both edits survive.
- A protected folder, a lost response during a save, and an old Host with a new client:
  no silent overwrite, no duplicate, and existing sessions keep working.

## Alternatives & decisions

- **Two tabs for Profiles and Repos** (onevcat's first idea) — not chosen: watching agents
  happens on every open and setup happens rarely, and each list belongs to one Mac, so a tab
  needs a Host switcher. The management page can become a tab later.
- **Private Mirror commands** (as `promptRespond`) — not chosen: two entry points for the
  same writes, and agents and scripts get nothing. The CLI route costs the four layers of 060.
- **Allow `prowl open`** — not chosen (F4).
- **Per-launch model and effort** — not chosen now: "Profile settings determine model and
  permissions" stays true.
- **Write-only environment values from the phone** (onevfur) — not in this entry: duplicate
  covers the frequent case without a secret on the wire.

Decisions for onevcat, with the default this plan uses:

| # | Question | Default |
| --- | --- | --- |
| D1 | Can the phone create an Unrestricted Profile? | Yes, with a confirmation on the phone and a notification on the Mac |
| D2 | Public CLI commands or private Mirror commands? | Public CLI |
| D3 | A Mac switch "Let paired devices add projects and Profiles"? | No switch; visibility instead. onevfur proposes a switch that is on by default |
| D4 | Is clone in the first release? | No; E1 follows D2 |

## Open questions

- F11 is read from code and documents. Which folders prompt, and whether a listing alone
  prompts, must be measured on a Mac before B2 fixes the protected list.
- The names of the commands and capabilities.
- Where the device record of remote changes is stored, and how long it is kept.

## Amendments
