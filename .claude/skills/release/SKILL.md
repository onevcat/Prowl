---
name: release
description: Release Prowl - the macOS app (build, sign, notarize, publish) and Prowl Mirror for iOS (App Store). Each platform has its own release notes, and only platforms with changes are released.
---

# Release

Release Prowl. The platforms are `macos` (the Mac app, the CLI, Sparkle, GitHub Release) and
`ios` (Prowl Mirror on the App Store). `scripts/release-platforms.sh` defines each platform's
sources and release tags (`v<VERSION>`, `mirror-ios/v<VERSION>`). Prowl Mirror for Android is
not released: it is distributed as source only. When the user asks to release Android, tell
them so.

Arguments: `$ARGUMENTS`. They can name platforms (`macos`, `ios`; also "Mac", "iOS",
"Mirror iOS") and a version (`2026.3.18`).

## 1. Choose the platforms

1. Verify the current branch is `main` (`git branch --show-current`), and the working tree is
   clean (`git status --porcelain`). Not on main: stop and tell the user to switch. Dirty: list
   the changes and ask whether to proceed.
2. `git fetch origin --tags` and `./scripts/release-changes.sh`. It lists, for each platform,
   its previous release tag and the commits since then that changed its sources.
3. Select:
   - **Platforms named** in the arguments or the request: only those.
   - **None named**: every platform.
   - Then drop every selected platform with **0 commits**, and say so ("ios: no changes since
     mirror-ios/v2026.12.7, skipped"). Release a platform without changes only when the user
     asks for it by name and confirms.
4. Tell the user which platforms this release covers before the checks start.

## 2. Release checks (before any version bump or tag)

Run the checks that a selected platform needs, once each. Run `xcodebuild`-based steps one
after the other: two at once in one checkout can hang.

| Check | For |
| --- | --- |
| Agent contracts, verify + publish | macos |
| `scripts/test-mirror-push.sh` | macos, ios |
| Full acceptance pack | macos |
| `sync-docs` skill | macos |
| `sync-l10n` skill (the Mac app's string catalog) | macos |

- **Agent contracts.** Read `docs-ai/001-fork-bootstrap-and-release-pipeline/release-runbook.md`'s
  **Workflow UI release scope** and **Agent contract release check**, and surface their status
  to the user. Follow the linked contract runbook: run the full `--mode verify` suite with the
  owner's configured model routes, then `--mode publish --report PATH`. Commit the generated
  receipt, version baseline, and matrix. Publication requires the original artifacts/result
  bundles and unchanged source, binaries, and routes within 24 hours; rerun after relevant
  changes. Report T1 headless results separately from D3 handoff acceptance in R2b and D2
  review acceptance in R3; inventory alone is not a contract pass, and T1 success does not
  establish workflow release readiness.
- **Mirror push** (the runbook's **Mirror push release check**): stop if it fails or reports
  the gateway as SKIPPED, and tell the user.
- **Acceptance.** Pull requests do not run the pack. Start it with
  `gh workflow run acceptance-daily.yml --ref main` after `main` has the code of the release, and check that the run
  has that commit. Stop if it fails. A daily run of the same commit counts too.
- **Docs.** Run the `sync-docs` skill. It sets `last_synced_commit` to the current HEAD (the
  code about to ship). Commit only `docs/**` as its own commit, e.g.
  `git commit -m "Sync docs for <VERSION>"`. Resolve or defer its "needs human decision" items.
- **Localization.** Run the `sync-l10n` skill and commit its result as its own commit, e.g.
  `git commit -m "Sync localization for <VERSION>"`. Resolve or defer its "needs human
  decision" items. For an urgent hotfix the debt budget step can be skipped; the translate and
  prune steps cannot.
- **Ordering is load-bearing: checks and their commits first, then bump + tag. Never tag
  first.** `release.sh` aborts on a dirty tree, and these commits must be ancestors of the tag.

## 3. Versions

- macOS: the version from the arguments, or today's date (`YYYY.M.D`, `.N` for a second
  release on one day). Confirm it with the user when it was not given.
- iOS: today's date (`YYYY.M.D`), no suffix. It is independent of the macOS version.

## 4. Release notes: one set per platform

Each platform has its own notes and its own audience. Never put a change of one platform into
another platform's notes: a Prowl Mirror feature is not a macOS change, also when the Mac side
of it changed in the same release.

- macos: `./scripts/release-notes.sh <VERSION>` → `build/release-notes.md` (Markdown,
  `### New` / `### Improved` / `### Fixed`).
- ios: `./scripts/release-notes.sh --platform ios <VERSION>` → `build/release-notes-ios.txt`
  (App Store "What's New", plain text). Fill in or remove its Mac-requirement line.

Read each file, check every item against the commits of that platform, and show all of them
to the user together, each under its platform's name. With them, report the maintainer
diagnostics (keep them out of the public notes): the agent contract result and evidence path,
blocked or untested runtimes, the Mirror push result, and the platforms that were skipped.
**Do not continue until the user confirms the notes.** Edit the files for requested changes.

## 5. Publish

Publish macOS first: the iOS notes can name the macOS version, and a Mirror feature that needs
the Mac should not reach the App Store before the Mac app.

- **macos**: `./scripts/release.sh <VERSION>` (run it in the background; notarization takes
  minutes, and the screen must stay unlocked for the notary keychain profile). It reads
  `build/release-notes.md` and handles the version bump, build, signing, notarization, DMG,
  appcast, GitHub Release, CHANGELOG, and the Prowl-Site update. With an existing tag (an
  interrupted run) it skips the bump. Afterwards report the GitHub release URL and remind the
  user to verify the DMG install and Sparkle's **Check for Updates**. A missing `sentry-cli`
  only skips the dSYM upload: report it.
- **ios**: follow the `release-mirror-ios` skill from its step 3 (its preflight and What's New
  are covered above). It commits the listing, uploads the build, tags it, stages the App
  Store version, and submits it for review.

## 6. Report

One block per platform: released (version, link or submission state) or skipped (no changes). End with what the user still has to do (verify the DMG and
Sparkle). The iOS version goes live by itself when App Review approves it.
