# 103.007 — A9: Folder trust option for profiles

## Context

In the protocol spike ([002](002-protocol-spike.md), finding 5) a reviewer started in a new
worktree and stopped on the folder trust prompt of its runtime. Nothing told the lead or the
parent; the person found it by chance. A new worktree is a new folder for a runtime, so each
member that a Mission starts there can stop the same way. This slice gives a Profile the option
to answer that prompt for one launch, and records how each runtime with managed hooks stores and
asks for folder trust. The check before a Mission starts (B1b) and the "needs you" state of a
blocked pane (B4a) use these facts; they are not in this slice.

## The option

**Trust Project Folders** is a field of the Agent Profile (`trustsProjectFolders`, off by
default; a stored Profile without the field reads as off). It appears in the editor, in
`prowl profiles list` (`trust_project_folders`), and in the writes (`--trust-project-folders
true|false`) only for a runtime with a verified mapping, as the execution mode does
(`AgentRuntimeAdapter.projectTrust`). `prowl profiles runtimes` lists it as
`supports_project_trust`. A change of runtime turns it off.

| Runtime | Mapping | Since |
| --- | --- | --- |
| Pi | `--approve` (`-a`): trust the project-local resources of the launch folder for this process | Pi 0.79.0 |

Prowl does not test the installed version. A Pi older than 0.79.0 refuses the unknown option and
does not start: a failure that the person sees. The editor names the minimum version.

## The decision at launch

The plan of a Profile does not know its launch folder: the folder of the anchor pane, or
`--path`, is fixed only when the launch context is frozen. So the planner keeps the trust
arguments aside (`pendingProjectTrustArguments`), and
`WorktreeTerminalState.freezeAgentProfileLaunchContext` decides once, before the managed hook
changes the argv:

- The launch folder is trusted when it is the folder of the target Prowl worktree or inside it,
  that worktree is a Git checkout in the project model (`Worktree.isGitCheckout`), and its
  folder has a `.git` entry (a folder for a repository, a file for a linked worktree). A plain
  folder project or a workspace is not trusted, also after `git init` in it (decision of the
  brief, 2026-12-21: trust starts narrow; widening it is a separate slice after G1). The
  project kind is the one of this launch's target, which `prepareAgentProfileLaunch` passes to
  the freeze (both attempts). The cached terminal state of the path gives only the inherited
  folder: a refresh can turn a Git root into a plain workspace, or a plain folder into a Git
  project after `git init`, under the same ID (review of #1258, 2026-12-21).
- Both paths resolve their symbolic links first. A link inside the worktree that points out of
  it is not trusted. A folder that does not exist is not trusted.
- Only the target worktree counts. A pane that moved to another Prowl project with `cd`, or a
  `--path` outside the worktree, is not trusted.
- When trusted, the arguments go first in the argv: the prompt stays last, and argument carriers
  move with them. Otherwise they are dropped. Either way the decision is final for that plan.
- The command is typed into the shell of the new pane, after its startup files ran, and a
  startup file can change the folder. So a trusted line starts with `cd '<checked folder>' &&`
  (the folder with its links resolved): the runtime starts in the folder that Prowl checked,
  never in the folder that the shell moved to. `env -C` would keep the first token, but macOS
  gained it late (FreeBSD 14.2), so the shell's own `cd` is used.

The Launch Preview of the editor shows the command without the trust argument, because it has
no launch folder. Nothing is written to the runtime's own trust list: a later manual launch in
the same folder asks again.

A runtime whose argv can change its working directory (Oh My Pi `--cwd`) would need the
effective folder for this decision. No such runtime has a mapping today; a future mapping must
use the folder that `ManagedHookWorkingDirectory` resolves.

## Folder trust of the runtimes with managed hooks

Recorded on 2026-12-21. "Measured" runs used the installed binary on mini with an isolated
config home (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`, `PI_CODING_AGENT_DIR`), no credentials, and a
linked worktree made with `git worktree add` next to its repository, not inside it; every prompt
was answered "no" in the real homes, and their trust entries did not change. "Source" is the
bundled code or the code at the release tag; "docs" is the official documentation or changelog.

| Runtime | Asks when | Stored where | A new worktree of a trusted repository asks again | One-launch override | Basis |
| --- | --- | --- | --- | --- | --- |
| Claude Code 2.1.346 | Each interactive launch in a folder that is not trusted, with or without project files. Not with `-p` or a stdout that is not a terminal. | `.claude.json` of the config home: `projects["<path>"].hasTrustDialogAccepted`. A parent covers its folders; a worktree is stored as its main repository. | No | None for an interactive launch (`--trust-workspace` is refused) | Measured |
| Codex 0.177.3 | Each interactive launch in a Git repository (or another project root marker) with no entry. Never in a folder outside a project. | `config.toml` of `CODEX_HOME`: `[projects."<root>"] trust_level = "trusted"`, keyed by the project root; a worktree maps to its main repository. | No | `-c projects.<path>.trust_level=trusted` (not saved), but the `-c` parser splits keys on `.`, so a path with a dot cannot be given. `codex exec --trust` saves. | Measured, source |
| Oh My Pi 18.10.0 | Never: no project trust gate (`isProjectTrusted()` returns true). | — | No | Not needed | Measured, source |
| Pi 1.10.0 | Interactive, only when the folder has protected resources (`.pi/` settings, MCP, extensions, skills, prompts, themes, system files) or `.agents/skills` in it or an ancestor. Print, JSON, and RPC modes skip them unless `defaultProjectTrust` is `always`. | `~/.pi/agent/trust.json`: canonical path → yes or no. The nearest entry of the folder or a parent wins; no Git logic. | Yes, when it has protected resources | `-a`/`--approve` (since 0.79.0), not saved | Docs, source |
| OpenCode 1.19.6 | Never in the CLI or TUI (only the desktop app approves GUI plugins). | — | No | Not needed | Docs, binary |
| GitHub Copilot CLI 1.0.129 | Each interactive launch in a folder that is not trusted. Not with `-p`. | `~/.copilot/config.json` (or `COPILOT_HOME`): `trustedFolders[]`, equal or child; a worktree is stored as its main repository (since 1.0.60). | No | `--trust-folder` for `-p` only (since 1.0.100). `COPILOT_ALLOW_ALL=true` also approves all tools. | Docs, source of 1.0.62 |
| Factory Droid 1.38.0 | The TUI, in a folder that is not trusted (may depend on a feature flag or an organization policy). `droid exec` never asks. | `~/.factory/settings.json`: `trustedFolders`; a parent covers its folders. | Yes (since 1.21.0), except worktrees that Droid makes itself | `droid exec --trust-folder` (lifts `--require-folder-trust` only); none for the TUI | Docs, binary |
| Qoder CLI 1.2.2 | Interactive, in a folder that is not trusted. A run that is not interactive (CI, no terminal, `-p`) is trusted. | User settings: `permissions.trustDirectories[]`, the exact folder, prefix match. | Yes (from the code); its own `.qoder/worktrees` are inside the repository | None | Docs, source |

What this means for Missions:

- Members of Claude Code, Codex, and Copilot stop on a trust prompt in a new worktree only when
  the person never trusted the repository itself. Prowl cannot answer that prompt for one launch
  with an argument; B1b can tell the person before the start.
- Members of Pi, Droid, and Qoder stop in each new worktree outside the repository folder. Pi has
  the mapping of this slice. Droid and Qoder have no argument for an interactive launch.
- The Codex override is a candidate for a later mapping only with a way to give any path; it is
  not used now.

## Verification

Pi 1.10.0 on mbp14, in an isolated Debug instance built from `7e2313c8a` (the head after the
review; the final head only merges `main` with T1 into it). The repository had
`.agents/skills/x/SKILL.md` and `.pi/settings.json`, and the new worktree was a linked worktree
outside the repository folder. Every prompt was answered "Do not trust (this session only)", and
`~/.pi/agent/trust.json` had the same hash before and after.

| Case | Result |
| --- | --- |
| Option off, new worktree: the prompt is shown | PASS |
| Option on, new worktree: no prompt; the line starts with `cd '<worktree>' &&` and has `--approve` once, before the managed hook argument | PASS |
| Option on, `--path` to a folder outside all Prowl projects: no `--approve`, the prompt is shown | PASS |
| A plain folder project without `.git`: no `--approve`, the prompt is shown | PASS |
| A plain folder project with `.git` | SKIPPED: `prowl projects add` refuses it; `aPlainFolderProjectWithAGitEntryIsNotTrusted` covers it |

The pane text is in the pull request.

## Open items

- Plain folder projects (`Repository.Kind.plain`) are not trusted. onevclaw asks onevcat at G1
  whether to widen it.
- The editor toggle was not checked in the window; feature and CLI tests cover it. G1 adds a
  window image with the window export of T2.
- A Pi older than 0.79.0 was not run: the Pi of mini is broken and older than 0.79.0, and is not
  reinstalled for this slice.
- A mapping for another runtime needs a measured one-launch argument first; the table above
  names the candidates.
