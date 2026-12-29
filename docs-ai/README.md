# docs-ai — Curated Product and Design Records

This directory is Prowl's curated, durable record of how the onevcat fork evolved. Each
numbered folder documents a substantial feature or a non-trivial, decision-shaping fix: the
plan that preceded the work and the resulting implementation. It exists so that humans and
agents can answer "why is it built this way?" without archaeology through git history.

It is not a working-note archive. Reviews, audits, routine investigations, status reports,
test runs, and small/docs-only changes stay in their normal task or Git context unless
onevcat explicitly asks for a `docs-ai/` record.

## Structure

```
docs-ai/NNN-<slug>/
  000-plan.md      # plan before implementation (RFC-like)
  001-action.md    # what was actually done, verified against the code
  002-<topic>.md   # amendments: follow-up waves, corrections, or one record per slice of a multi-PR entry (indexed in 000-plan.md)
  <living>.md      # non-numbered = living doc (runbook/ledger/reference), updated in place
```

Rules for writing new entries live in the `write-ai-doc` skill
(`.claude/skills/write-ai-doc/SKILL.md`). In short: select only qualifying product work,
then plan first, act second, amend in place for in-frame follow-ups, and open a new numbered
entry for large pivots. An entry delivered across several PRs records each slice as an
amendment (`002+`, shipped with its PR) and writes `001-action.md` once, when the last slice
lands, summarizing them. Numbered files are immutable history; non-numbered files are living
documents.

Entries `001`–`045` were backfilled on 2026-07-12 from PRs, commits, and the former
`doc-onevcat/` directory, which was dissolved into this one (historical plans were
absorbed into the entries; operational docs became living files — see the index below;
originals remain in git history). Backfilled plans are retrospective reconstructions;
each is marked as such.

Living documents hosted here:

- `001-fork-bootstrap-and-release-pipeline/release-runbook.md` — release runbook
- `007-ghostty-embedding-integration/ghostty-fork-sync.md` — Ghostty fork/submodule upgrade runbook
- `012-keybinding-system/architecture.md` — keybinding system reference
- `013-prowl-cli/contracts/` — normative CLI contracts
- `020-observability/runbook.md` — observability/diagnostics runbook
- `063-agent-workflows/dsl-spec.md` — Agent Workflow DSL (`prowl.workflow/v1`) normative spec
- `063-agent-workflows/release-plan.md` — release/order plan shared by 063 and 064
- `064-agent-completion-signals/research-agent-completion-signals.md` — per-runtime completion-signal matrix
- `064-agent-completion-signals/agent-contracts-runbook.md` — runtime contract inventory, low-cost model routes, implemented inventory/preflight and eight-runtime headless checks, plus remaining interactive acceptance
- [068 agent state providers](068-agent-state-providers/000-plan.md) — shared architecture and one living contract/plan per runtime
- `070-app-localization/glossary.md` — Simplified Chinese glossary for the String Catalog

Some entries also host verbatim historical attachments migrated from doc-onevcat (e.g.
`023-shelf-mode/jank-investigation.md`, `017-.../batch-2026-07-06-post-v0.10.5.md`,
`045-.../research-cli-session-identity.md`); they are frozen records, not living docs.

What is *not* here: reviews, audits, routine investigations, test reports, working notes,
small polish PRs (git history covers them), and current user-facing behavior (`docs/` is the
agent-facing manual for that).

## Paths in entries before 074

Entry [074](074-project-restructure-and-tuist/000-plan.md) (2026-10) renamed the project from
`supacode` to `Prowl` and moved the folders. Numbered files are immutable, so entries `001`–`073`
keep the old paths. Use this table to find a file that an old entry names:

| Old path or name | Now |
| --- | --- |
| `supacode/…` | `App/Sources/…` |
| `supacodeTests/…` | `App/Tests/…` |
| `supacode/CLIService/Shared/…` | `Shared/Sources/ProwlCLIShared/…` |
| `supacode/Features/RemoteMirror/RelayWire/…` | `Mirror/Relay/Sources/MirrorRelayProtocol/…` |
| `supacode/Info.plist`, `supacode/*.entitlements` | `App/Config/Info.plist`, `App/Config/Prowl*.entitlements` |
| `supacode/App/supacodeApp.swift`, `SupacodePaths`, `SupaLogger` | `App/Sources/App/ProwlApp.swift`, `ProwlPaths`, `ProwlLogger` |
| `Resources/…`, `Frameworks/…` | `App/Resources/…`, `App/Frameworks/…` |
| `Resources/git-wt` | `ThirdParty/git-wt` |
| `ProwlCLI/…`, `ProwlCLIContracts/…`, `ProwlCLITests/…`, root `Package.swift` | `CLI/Sources/prowl/…`, `CLI/Sources/ProwlCLIContracts/…`, `CLI/Tests/ProwlCLITests/…`, `CLI/Package.swift` |
| `MirrorRelay/…`, `MirrorRelayTests/…` | `Mirror/Relay/Sources/prowl-mirror-relay/…`, `Mirror/Relay/Tests/MirrorRelayTests/…` |
| `MirrorClient/…` | `Mirror/…` |
| `bins/…` | `scripts/bin/…` |
| `supacode.xcodeproj`, scheme and module `supacode`, target `supacodeTests` | Generated `Prowl.xcworkspace` (`make generate`), scheme and module `Prowl`, target `ProwlTests` |
| `~/Library/Caches/supacode-spm-cache`, `build/supacode.xcarchive` | `~/Library/Caches/prowl-spm-cache`, `build/Prowl.xcarchive` |

## Index

| # | Entry | Anchor | Topic |
| --- | --- | --- | --- |
| 001 | [fork-bootstrap-and-release-pipeline](001-fork-bootstrap-and-release-pipeline/000-plan.md) | 2026-02-26 | Independent fork: sync scripts, notarized date-based releases, Sparkle appcast, Homebrew cask |
| 002 | [custom-commands](002-custom-commands/000-plan.md) | 2026-02-27 | Repo-scoped custom command buttons and their evolution |
| 003 | [diff-window](003-diff-window/000-plan.md) | 2026-03-06 | Local diff window (YiTong), external diff tools, render/cache fixes |
| 004 | [prowl-rebrand](004-prowl-rebrand/000-plan.md) | 2026-03-17 | Supacode → Prowl user-facing rebrand; settings migration; upstream-PR guard |
| 005 | [canvas-live-sessions](005-canvas-live-sessions/000-plan.md) | 2026-03-17 | Canvas v1: all tabs as draggable/zoomable cards |
| 006 | [startup-performance](006-startup-performance/000-plan.md) | 2026-03-19 | Parallel repo loading, direct `wt`, snapshot startup cache |
| 007 | [ghostty-embedding-integration](007-ghostty-embedding-integration/000-plan.md) | 2026-03-21 | Ghostty action routing, callbacks, theme handling, safety backports |
| 008 | [terminal-notifications](008-terminal-notifications/000-plan.md) | 2026-03-22 | Command-finished notifications and the notification UX line |
| 009 | [terminal-surface-lifecycle](009-terminal-surface-lifecycle/000-plan.md) | 2026-03-23 | Blank-surface/reattachment investigation; occlusion; leaks |
| 010 | [plain-folder-support](010-plain-folder-support/000-plan.md) | 2026-03-24 | Plain (non-git) folders alongside repositories |
| 011 | [canvas-multiselect-broadcast](011-canvas-multiselect-broadcast/000-plan.md) | 2026-03-25 | Multi-select cards, broadcast input |
| 012 | [keybinding-system](012-keybinding-system/000-plan.md) | 2026-03-27 | Config-driven keybindings M1–M3, recorder UI, Ghostty key ownership |
| 013 | [prowl-cli](013-prowl-cli/000-plan.md) | 2026-03-30 | Contract-first `prowl` CLI: socket service, v1 commands, hardening, agents, [`worktree create`](013-prowl-cli/003-worktree-command.md) |
| 014 | [terminal-layout-persistence](014-terminal-layout-persistence/000-plan.md) | 2026-03-31 | Layout snapshot save/restore; font-size persistence; launch races; provisional restore from the cached list |
| 015 | [repositories-feature-refactor](015-repositories-feature-refactor/000-plan.md) | 2026-04-03 | TCA decomposition of RepositoriesFeature and later code-health splits |
| 016 | [dev-build-and-ci-workflow](016-dev-build-and-ci-workflow/000-plan.md) | 2026-04-04 | Build/test tooling, CI parallelism, Debug identity, incremental caching, Shared module boundary, CAS fallback and cache save scope, test hang watchdog, stable incremental state in CI, test shards, lighter build job, [test throughput](016-dev-build-and-ci-workflow/013-test-throughput.md), [experiments and upgrade checks](016-dev-build-and-ci-workflow/014-test-maintenance.md) |
| 017 | [upstream-sync-process](017-upstream-sync-process/000-plan.md) | 2026-04-08 | Upstream review discipline, baselines, batch decisions (retired 2026-10-18) |
| 018 | [archived-worktrees](018-archived-worktrees/000-plan.md) | 2026-04-09 | Archived worktree discoverability and auto-delete |
| 019 | [worktree-creation-and-lifecycle](019-worktree-creation-and-lifecycle/000-plan.md) | 2026-04-12 | Creation/merge flows, safe deletion, Add-to-Prowl redesign |
| 020 | [observability](020-observability/000-plan.md) | 2026-04-18 | Sentry + PostHog wiring; the App-Hang enable→tune→remove arc |
| 021 | [sparkle-update-ux](021-sparkle-update-ux/000-plan.md) | 2026-04-18 | Update badge, Sparkle 2.9.2, background downloads, confirm-install |
| 022 | [tab-title-and-icon](022-tab-title-and-icon/000-plan.md) | 2026-04-18 | Tab titles/icons: manual, auto-detected, pinned, persisted |
| 023 | [shelf-mode](023-shelf-mode/000-plan.md) | 2026-04-21 | Shelf mode, jank investigation, and spine animation boundary |
| 024 | [canvas-interaction-evolution](024-canvas-interaction-evolution/000-plan.md) | 2026-04-25 | Canvas v2 UX: zoom/pan, expand-in-place, spatial navigation |
| 025 | [repo-identity-appearance](025-repo-identity-appearance/000-plan.md) | 2026-04-27 | Per-repo icon/color/title identity |
| 026 | [sidebar-container-refactor](026-sidebar-container-refactor/000-plan.md) | 2026-05-03 | Sidebar container/presentation refactor |
| 027 | [split-pane-ux](027-split-pane-ux/000-plan.md) | 2026-05-04 | Unfocused-pane dimming, divider config, split-zoom |
| 028 | [pr-status-tracking](028-pr-status-tracking/000-plan.md) | 2026-05-08 | GitHub PR state pipeline: batching, correctness, flicker fixes |
| 029 | [active-agents-panel](029-active-agents-panel/000-plan.md) | 2026-05-09 | Active Agents panel UI |
| 030 | [agent-status-detection](030-agent-status-detection/000-plan.md) | 2026-05-09 | Per-pane agent detection: pid API, heuristics, OSC, scheduling |
| 031 | [command-palette-architecture](031-command-palette-architecture/000-plan.md) | 2026-05-16 | Palette rebuild: categories, suggestions, action factories |
| 032 | [performance-hardening](032-performance-hardening/000-plan.md) | 2026-05-21 | App-hang storm fix; event coalescing; render cost reductions |
| 033 | [ui-refresh-2026-05](033-ui-refresh-2026-05/000-plan.md) | 2026-05-24 | Community UI refresh: tab bar, sidebar, chrome tint |
| 034 | [worktree-watcher-correctness](034-worktree-watcher-correctness/000-plan.md) | 2026-05-25 | Watcher/discovery correctness incl. symlinked roots and the app activity signal |
| 035 | [protected-terminal-close](035-protected-terminal-close/000-plan.md) | 2026-05-25 | Confirm-before-close for protected terminal work |
| 036 | [window-management-hardening](036-window-management-hardening/000-plan.md) | 2026-05-26 | Main-window surfacing, fullscreen edge cases, stall diagnostics |
| 037 | [line-diff-tracking](037-line-diff-tracking/000-plan.md) | 2026-05-28 | Sidebar line-diff badge pipeline and adaptive debounce |
| 038 | [docs-agent-manual](038-docs-agent-manual/000-plan.md) | 2026-06-07 | docs/ agent manual, sync-docs skill, in-app docs |
| 039 | [gh-cli-hardening](039-gh-cli-hardening/000-plan.md) | 2026-06-08 | gh/git robustness; per-repo GitHub identities |
| 040 | [automatic-open-in](040-automatic-open-in/000-plan.md) | 2026-06-13 | Project-aware Automatic Open In; editor/app additions |
| 041 | [ghosttykit-prebuilt-artifacts](041-ghosttykit-prebuilt-artifacts/000-plan.md) | 2026-06-14 | Prebuilt GhosttyKit downloader (no local Zig needed) |
| 042 | [project-workspaces](042-project-workspaces/000-plan.md) | 2026-06-17 | Workspace grouping of repos/folders |
| 043 | [canvas-tile-layout](043-canvas-tile-layout/000-plan.md) | 2026-06-24 | Tile layout + default-layout setting |
| 044 | [foundation-model-branch-names](044-foundation-model-branch-names/000-plan.md) | 2026-06-27 | On-device FM branch-name suggestions |
| 045 | [native-agent-session-detection](045-native-agent-session-detection/000-plan.md) | 2026-07-12 | Native agent session identity (successor to 030's heuristics) |
| 046 | [cli-short-handles](046-cli-short-handles/000-plan.md) | 2026-07-13 | Session-scoped tab and pane handles for CLI targeting |
| 047 | [cross-agent-handoff](047-cross-agent-handoff/000-plan.md) | 2026-07-17 | Durable artifact-based task handoff across coding agents (legacy CLI/HUD retired 2026-09-10; see 063.020) |
| 048 | [agent-runtime-adapters](048-agent-runtime-adapters/000-plan.md) | 2026-07-18 | Protocol-backed agent session resume and configurable launch invocations |
| 049 | [agents-toolbar-entry](049-agents-toolbar-entry/000-plan.md) | 2026-07-20 | Agents status capsule toolbar entry (its staged handoff HUD was retired 2026-09-10; see 063.020) |
| 050 | [sidebar-expand-active-and-worktree-tab-badges](050-sidebar-expand-active-and-worktree-tab-badges/000-plan.md) | 2026-07-25 | Sidebar Expand Active third state + per-worktree tab count badges |
| 051 | [repository-icon-detection](051-repository-icon-detection/000-plan.md) | 2026-07-25 | High-confidence local repository icon detection on add; deferred, reviewable Foundation Model recommendations |
| 052 | [sidebar-context-menus](052-sidebar-context-menus/000-plan.md) | 2026-07-27 | Sidebar context menu overhaul: worktree terminal actions, header/workspace path actions, PR click-through |
| 053 | [agent-profiles](053-agent-profiles/000-plan.md) | 2026-07-29 | Agent Profile V1: preset-first Claude Code/Codex launch profiles, opt-in account isolation, path routing, and future handoff seam |
| 054 | [native-settings-navigation](054-native-settings-navigation/000-plan.md) | 2026-07-30 | SwiftUI-owned singleton Settings window, native sidebar/detail navigation, and Agent Profile drill-ins |
| 055 | [agent-profile-runtimes](055-agent-profile-runtimes/000-plan.md) | 2026-08-01 | Capability-based runtime adapters and Agent Profile support across Prowl's recognized agent catalog |
| 056 | [performance-optimization-2026-08](056-performance-optimization-2026-08/000-plan.md) | 2026-08-01 | August performance review series: exact cached line counts, opt-in Debug TCA logging, and agent screen-scan memoization |
| 057 | [performance-benchmark-suite](057-performance-benchmark-suite/000-plan.md) | 2026-08-02 | Ratio-assertion benchmarks pinning the #644–#665 hot paths, `make bench` absolute-number reporting, and live measurement wrappers |
| 058 | [unified-toolbar-layout](058-unified-toolbar-layout/000-plan.md) | 2026-08-07 | Remove redundant branch/title toolbar items and align the Agents + notifications cluster across Normal, Shelf, and Canvas |
| 059 | [agent-transcript-snapshots](059-agent-transcript-snapshots/000-plan.md) | 2026-08-11 | Immediate Codex/Claude agent snapshots with trustworthy transcript results and actionable blocker text |
| 060 | [prowl-cli-targeting-and-contract-governance](060-prowl-cli-targeting-and-contract-governance/000-plan.md) | 2026-08-16 | Unified target grammar, CLI contract rebaseline, and durable documentation governance |
| 061 | [native-toolbar-controls](061-native-toolbar-controls/000-plan.md) | 2026-08-17 | Native macOS toolbar grouping, Liquid Glass ownership, and review standards |
| 062 | [workspace-child-diff](062-workspace-child-diff/000-plan.md) | 2026-08-19 | Per-repository diff for workspace children via unified DiffTarget routing |
| 063 | [agent-workflows](063-agent-workflows/000-plan.md) | 2026-08-21 | Agent Workflows: YAML-declared, profile-bound multi-agent orchestration (runner, `prowl workflow` CLI, status center, built-in handoff/Review Loop); successor to 047's fixed handoff flow; [action bundles and control-flow design](063-agent-workflows/015-action-bundles-and-control-flow.md), [implementation contract](063-agent-workflows/017-action-bundle-implementation.md), [personal history and retention](063-agent-workflows/018-history-storage-plan.md), [naming contract](063-agent-workflows/019-workflow-naming.md), [step history UI plan](063-agent-workflows/021-step-history-ui.md), [release UI polish](063-agent-workflows/022-release-ui-polish.md), [Review Loop](063-agent-workflows/023-review-loop.md) |
| 064 | [agent-completion-signals](064-agent-completion-signals/000-plan.md) | 2026-08-22 | Layered agent signal bus (cooperative / launch-scoped hooks / transcript+process+OSC / heuristic), `prowl agents signal` + `agents wait` with source/confidence, per-runtime hook research, [T1 contract-test plan](064-agent-completion-signals/016-t1-contract-test-plan.md), [planned log/screen state decision](064-agent-completion-signals/017-agent-state-decision.md), [foreground/subagent findings](064-agent-completion-signals/018-foreground-and-subagent-findings.md), [foreground identity contract](064-agent-completion-signals/019-foreground-identity-contract.md), [selection channels/fallback](064-agent-completion-signals/020-selection-channel-research.md), [provider/state-machine design](064-agent-completion-signals/021-provider-state-machine-design.md), and [implementation/acceptance](064-agent-completion-signals/022-provider-implementation.md), and [continuity hardening](064-agent-completion-signals/023-provider-continuity-hardening.md), and [capture/emission corrections](064-agent-completion-signals/024-observation-order-and-emission.md), and [dispatch evidence invalidation](064-agent-completion-signals/025-dispatch-evidence-invalidation.md) |
| 065 | [bundled-agent-skills](065-bundled-agent-skills/000-plan.md) | 2026-08-22 | Bundle Prowl's official agent skills into the app, `prowl skills` install/uninstall via symlinks into agent skill folders, Agent Skills section on Settings › CLI & Skills, shared registry for 063 |
| 066 | [agent-island](066-agent-island/000-plan.md) | 2026-09-01 | Notch-aware Active Agents island, global keyboard entry, Agents Display settings, and hover-revealed floating placement |
| 067 | [remote-mirror](067-remote-mirror/000-plan.md) | 2026-09-09 | App-owned Host and native remote terminal mirrors; [macOS UX and viewport](067-remote-mirror/006-macos-ux.md), [Mac pane creation](067-remote-mirror/008-client-pane-launch.md), [QR pairing](067-remote-mirror/010-qr-pairing.md), [explicit scrolling](067-remote-mirror/012-scroll-controls-and-report-feedback.md) |
| 068 | [agent-state-providers](068-agent-state-providers/000-plan.md) | 2026-09-14 | Shared [architecture](068-agent-state-providers/architecture.md), released [Codex provider](068-agent-state-providers/codex.md), and [Claude native adapter](068-agent-state-providers/claude.md); [staged acceptance](068-agent-state-providers/002-native-runtime-implementation.md), [acceptance complete](068-agent-state-providers/001-action.md); fullscreen case excluded by owner |
| 069 | [undo-close-terminal](069-undo-close-terminal/000-plan.md) | 2026-09-16 | Undo a pane or tab close with ⌘Z within Ghostty’s `undo-timeout`: closed surfaces stay alive off-tree and restore into their original tab and split position |
| 070 | [app-localization](070-app-localization/000-plan.md) | 2026-09-18 | Simplified Chinese UI from a String Catalog; translations sync at release time through the `sync-l10n` skill (nothing blocks everyday work); compiler-based coverage audit plus a baseline for unlocalized copy; living [glossary](070-app-localization/glossary.md); language choice stored only in the per-app `AppleLanguages` default |
| 071 | [git-environment-recovery](071-git-environment-recovery/000-plan.md) | 2026-09-20 | Working Git selection, safe repository classification, recovery guidance, and plain-folder Shelf entry |
| 072 | [workspace-editing](072-workspace-editing/000-plan.md) | 2026-09-25 | Edit a workspace after creation: metadata, member repositories (add, remove, reorder, roles) through one editor sheet reached from the sidebar, detail view, Settings, palette, and menu |
| 073 | [codex-daemon-caller-identity](073-codex-daemon-caller-identity/000-plan.md) | 2026-09-29 | CLI callers under Codex's shared app-server daemon: cut the ancestry at the daemon and map `CODEX_THREAD_ID` to the driving pane through the TUI session log; `prowl list` reports the caller; daemon-mode log detection, [transcript resolution](073-codex-daemon-caller-identity/003-daemon-transcript-resolution.md), [explicit workflow source fallback](073-codex-daemon-caller-identity/004-explicit-workflow-source.md), and [revoked daemon descriptors](073-codex-daemon-caller-identity/005-revoked-daemon-descriptor.md) |
| 074 | [project-restructure-and-tuist](074-project-restructure-and-tuist/000-plan.md) | 2026-10-03 | Tuist-generated macOS and iOS mirror projects (no `.xcodeproj` in Git), `supacode` → `Prowl` for targets, module, and types, and a root folder for each product (`App`, `CLI`, `Mirror`, `Shared`); no user-visible change |
| 075 | [terminal-config-source](075-terminal-config-source/000-plan.md) | 2026-10-05 | Dedicated Ghostty config file for Prowl (#693) through one `GhosttyConfigSource`; CJK font fallback when the active config sets no fonts |
| 076 | [devin-cli-support](076-devin-cli-support/000-plan.md) | 2026-10-06 | Process and native session detection, screen state, Profiles, and workflow integration |
| 078 | [ghostty-1-4-upgrade-rehearsal](078-ghostty-1-4-upgrade-rehearsal/000-plan.md) | 2026-10-10 | Fork patch set replayed on upstream tip (Zig 0.16), Prowl adapted to the 1.4 embedded C API, launch crash fixed, live verification record; tagged `v1.4.0` port with Zig 0.17 (2026-10-30) |
| 079 | [program-status-osc-7501](079-program-status-osc-7501/000-plan.md) | 2026-10-10 | OSC 7501 program status: fork action `GHOSTTY_ACTION_PROGRAM_STATUS` + Swift copy (slice 1), producer baselines for Claude Code and Pi, a root-record state provider with a delegated detection schedule, command-finished release, and a per-producer verified table (slice 2), and Claude Code and Pi flipped to verified after their baselines replayed inside Prowl (slices 3 and 4), then Oh My Pi (006), Codex (007), Amp, Antigravity, Devin, Droid, and Grok Build (008), and Copilot, Qwen Code, and Qoder (009) |
| 080 | [neutral-user-settings](080-neutral-user-settings/000-plan.md) | 2026-10-10 | Neutral user settings filenames; non-destructive migration, strict error handling, and symlink preservation (#751) |
| 081 | [canvas-layout-modes](081-canvas-layout-modes/000-plan.md) | 2026-10-12 | Canvas remembers the chosen layout (Arrange / Organize / Tile / freeform), places new cards without overlap, follows newly created cards, and exposes `prowl canvas` layout commands (#760) |
| 082 | [ssh-remote-agents](082-ssh-remote-agents/000-plan.md) | 2026-10-16 | SSH remote agents in three layers: SSH-transparent detection (pane id via `LC_PROWL_PANE`, a piped `sh` probe over a Prowl ControlMaster, remote-origin isolation), remote folders over ssh (local/remote location dimension, host execution boundary, capability resolution), and Prowl-managed tmux persistence (default on when available, close detaches); no remote daemon; spike record for all layers |
| 083 | [trae-cli-support](083-trae-cli-support/000-plan.md) | 2026-10-12 | TraeCode CLI (`traecli`) at the Antigravity tier: process and native session detection, legacy screen state, Profiles (`TRAE_HOME` isolation), tab icon, `trae` skill target, and workflow integration; no managed hook channel |
| 084 | [ssh-remote-folders](084-ssh-remote-folders/000-plan.md) | 2026-10-22 | Remote folders over ssh (082 L1a–L1e, calibrated after L0): `ssh:<uuid>:<path>` IDs as encoded `RepositoryLocation`, capabilities before the host boundary, a command lane on the shared connection, per-host consent on add, tracked counts plus untracked file count, launcher files staged over the side channel for remote terminals; on since C5 (`PROWL_REMOTE_FOLDERS=0` turns it off), [action log](084-ssh-remote-folders/001-action.md) |
| 085 | [ghostty-cli-entry](085-ghostty-cli-entry/000-plan.md) | 2026-10-29 | `Contents/MacOS/ghostty` symlink to the app executable runs Ghostty CLI actions with the embedded libghostty, so the Ghostty 1.4 `ssh` wrapper (`ssh-env`, `ssh-terminfo`) works in Prowl panes (#1002) |
| 086 | [sidebar-repository-groups](086-sidebar-repository-groups/000-plan.md) | 2026-10-29 | Named, collapsible repository groups in the sidebar (#996): a `[SidebarLayoutItem]` tree in `sidebar-layout.json` is the only repository order, groups mix with ungrouped repositories, optional quiet color background (S1), drag and drop of repositories and whole groups (S2), and a group icon that is a folder opening with the group or a user symbol or image |
| 088 | [mirror-ios-app](088-mirror-ios-app/000-plan.md) | 2026-11-04 | The iOS mirror client rebuilt around Hosts → panes → pane: paired Hosts with saved credentials, a pane roster with agent state, and a pane that is a chat over `conversation-v1` or the terminal screen, with one composer and fixture launch modes for screenshots and UI tests |
| 087 | [mirror-conversation-events](087-mirror-conversation-events/000-plan.md) | 2026-11-04 | Mobile mirrors stop reflowing the TUI: the Host normalizes Claude Code / Codex transcripts, hooks and OSC 7501 into a `conversation-v1` event stream (turns, messages, tools, prompts, session changes) with a Screen fallback; spike findings record each source's reach and the Codex daemon/`/new` limits |
| 089 | [mirror-ios-redesign](089-mirror-ios-redesign/000-plan.md) | 2026-11-05 | Implemented (#1045–#1051): iOS mirror redesign after the 088 walkthrough. Agents-first home with blocked panes first and Mac state colors plus the Bagua indicator; folded tool steps in Chat; a prompt panel answering screen menus via `promptRespond`; a Terminal key bar and Stop via `agentKeys`; a composer-shaped New Session sheet. `vt-v1` rendering is deferred |
| 090 | [agent-composer-adapters](090-agent-composer-adapters/000-plan.md) | 2026-11-07 | Agent input boxes behind one `AgentComposerAdapter` per agent: dim hints (Claude's post-turn prompt suggestion, Codex's rotating placeholder) never count as drafts; a real draft is reported to the mirror with its text and can be replaced on request (Claude ⌃S stash, Codex ⌃U kill lines) under the key guard; `on_draft` on `agents.input`/`agents dispatch`; iOS confirmation card |
| 091 | [remote-mirror-alpha-settings](091-remote-mirror-alpha-settings/000-plan.md) | 2026-11-13 | Implemented (#1084, #1085, #1087): Remote Mirror as an alpha: a Settings switch (off by default) in place of `PROWL_REMOTE_MIRROR`, a **Remote Mirror** Settings tab with the groups **Connect to This Mac** and **Connect to Another Mac**, a reduced toolbar panel, opt-in listener start with the app |
| 092 | [active-agents-sort-order](092-active-agents-sort-order/000-plan.md) | 2026-11-15 | Implemented (#1091): a **Sort by** picker for the Active Agents panel — Start time (default), Project (sections in sidebar order, single-level titles), Status (Blocked → Working → Done → Idle); keyboard navigation and the Agent Island roster follow the panel order; `prowl agents` keeps start-time order |
| 093 | [worktree-switch-view-cost](093-worktree-switch-view-cost/000-plan.md) | 2026-11-15 | Implemented (#1117): a worktree switch evaluates only the Shelf spines, sidebar sections, and worktree rows whose inputs change (`Equatable` views, `EquatableContent`, no bindings or `@Shared` in them); palette items only while open; cached divider width. Toolbar and Shelf drag-margin costs recorded as SwiftUI/AppKit limits |
| 094 | [collapse-worktree-lists](094-collapse-worktree-lists/000-plan.md) | 2026-11-20 | Implemented (#1138 and its takeover): a long worktree list collapses to its first three rows plus pinned and open-tab worktrees, with **Show N More** / **Show Less**; rows hide in place, hidden rows leave ⌘⌃↑/↓ and ⌃1–9, and the palette still lists them |
| 095 | [mirror-push-notifications](095-mirror-push-notifications/000-plan.md) | 2026-11-21 | Planned: free, end-to-end encrypted push to paired phones when an agent is blocked or done, through a Cloudflare Workers gateway; only while the user is away from the Mac; no gateway traffic unless turned on on the Mac and the phone; per-Host tokens with Mac-side permission; P2 counts-only Live Activity |
| 096 | [mirror-remote-access](096-mirror-remote-access/000-plan.md) | 2026-11-21 | Planned: Mirror Pro — reach the Mac from anywhere over tailcat (WireGuard, NAT traversal) with our own DERP relays that admit only entitled nodes; the Mac tunnel helper is downloaded on demand and runs only when turned on; tailcat spike results |
| 097 | [mirror-wire-compression](097-mirror-wire-compression/000-plan.md) | 2026-11-22 | Implemented: `deflate-v1` — the Host compresses what it sends with one raw DEFLATE stream per connection once the client asks; the repeating pane list drops from 2.2 KB to about 30 B per message |
| 098 | [mirror-demo-mode](098-mirror-demo-mode/000-plan.md) | 2026-11-23 | Implemented: **Try the Demo** on the iOS onboarding screen runs the real app against `MirrorDemoHost`, an in-memory Host serving sample panes in every state over `MirrorTransport`; answers, messages, Stop and New Session play scripted replies; no socket, Keychain, push or persisted state; for App Review and for people without a Mac |
| 099 | [mirror-remote-setup](099-mirror-remote-setup/000-plan.md) | 2026-12-05 | Planned: add a project and create or edit an Agent Profile from Prowl Mirror — entries inside New Session, suggested repositories next to known projects, a five-field Profile editor with duplicate on the Mac, public CLI commands behind the Mirror allow-list, secrets kept on the Mac; no clone; Android follows iOS |
| 100 | [merged-worktree-cleanup](100-merged-worktree-cleanup/000-plan.md) | 2026-12-10 | Implemented: **Clean Up Merged Worktrees…** on a repository header with more than 10 worktrees opens one sheet that lists the sidebar's worktrees with PR state, uncommitted counts and path, preselects merged clean unpinned ones, archives or deletes the selection through the existing lifecycle actions, and reports each result in place |
| 101 | [portable-config-directory](101-portable-config-directory/000-plan.md) | 2026-12-13 | Planned: `~/.prowl/config/` holds all portable user data — one folder per Agent Profile, Global custom commands, workflow preferences and user workflows — so a user can back up, commit or sync one folder; environment override values and `repo:`-scoped bindings move to the local `global.local.json`; the old files stay as the recovery source |
| 102 | [config-sync-command](102-config-sync-command/000-plan.md) | 2026-12-13 | Planned: `prowl sync` (local-only CLI) and Settings › Sync connect `~/.prowl/config/` to an explicit backend (Git first, a subcommand of `setup`), commit, pull with merge and push; a conflict stops the run with the file list and a prompt for an agent (no automatic resolution); a scan for tokens stops a commit or a push; [007](102-config-sync-command/007-dedicated-home-files.md) adds opt-in instructions and skills for Dedicated Homes |
| 103 | [agent-teams](103-agent-teams/000-plan.md) | 2026-12-20 | In progress (plan #1251, #1256; release 1 of 5 shipped in v2026.12.27, Missions not started): **Agent Teams** (a lasting place, as a channel is: seats with their Agent Profiles, one shared text, gates, and a store; ad hoc from Agent Profiles first, then saved as a `*.pwlteam` bundle) and **Missions** (one piece of work of a team in one worktree, as a thread is; one parent, a tree with the person at its root). Prowl delivers each task, message, notice, and report as one line at once, also to a working agent; notes are a shared text of a Mission with no delivery; one table of obligations says who must act; a submitted task must be accepted or returned, with the version that the party saw; gates run workflows; state is durable in SQLite; one row for each Mission in each surface; personal, team, and project memory in one tree of the config folder, and Prowl writes a record into the team store for each brief that ends. [slices.md](103-agent-teams/slices.md) is the delivery plan: a test scaffold (stub agents, recorded scenarios) and five releases, with "Teams that learn" as release 3 and the team definitions in depth last; [002](103-agent-teams/002-protocol-spike.md) is the protocol spike |
| 104 | [gitlab-merge-requests](104-gitlab-merge-requests/000-plan.md) | 2026-12-29 | Implemented: merge request status, CI and actions for GitLab hosts through `glab`, routed by host inside `GithubCLIClient`; the hosts `glab` has a token for decide what is GitLab |
