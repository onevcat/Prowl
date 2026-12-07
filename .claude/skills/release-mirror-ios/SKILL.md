---
name: release-mirror-ios
description: Release the Prowl Mirror iOS app to the App Store - write What's New, archive and upload to TestFlight, stage the App Store version with asc, and submit it for review. Use when the release skill selects the ios platform, or when the user asks to release, ship, or submit Prowl Mirror for iOS.
---

# Release Prowl Mirror (iOS)

Publish a new App Store version of Prowl Mirror (App Store Connect app `6831901271`). The
release skill calls this for the `ios` platform; it can also run alone. `asc`
(https://asccli.sh) does every App Store Connect step; `xcodebuild` archives and signs.

The App Store listing lives in `Mirror/iOS/AppStore/metadata/` (see its `README.md`). Each
release adds `metadata/version/<VERSION>/en-US.json`. The tag `mirror-ios/v<VERSION>` marks
the commit of the submitted build, so the next release can find what changed.

## Facts

- Version: `YYYY.M.D` of the release day, no same-day suffix (iOS allows three components).
  It must be greater than the live version. The build number is `YYYYMMDDHHMM`
  (`scripts/release-mirror-ios.sh` sets both).
- Release type: **AFTER_APPROVAL**. The version goes live on the App Store as soon as App
  Review approves it.
- Copyright: `<YEAR> onevcat`.
- The review contact, App Privacy, and the screenshots carry over from the previous version.
  `asc release stage` applies the listing, the categories, the age rating, and the review notes
  from the metadata folder.

## Steps

1. **Preflight.**
   - On `main`, clean, and equal to `origin/main` (`git fetch origin` first). Stop otherwise.
   - `asc auth status` shows a credential, and `asc review status --app 6831901271` shows no
     version in review. A version waiting for or in review must be resolved first: tell the user.
   - `./scripts/release-changes.sh ios`. With 0 commits, there is nothing to release: stop and
     say so. When the commits only change tests or tooling, ask whether to release.
   - `scripts/test-mirror-push.sh` passed for this source (the release skill runs it once for
     every platform). Run it when this skill runs alone. Stop when it fails or reports SKIPPED.
   - The `mirror-ios` CI workflow passed for `HEAD`, or for the last commit that changed the iOS
     sources: `gh run list --workflow mirror-ios.yml --branch main --limit 5`. When the last run
     failed, stop and report it.

2. **What's New.** `./scripts/release-notes.sh --platform ios <VERSION>` writes
   `build/release-notes-ios.txt`.
   - Plain text, a line per change starting with `• `, at most 4000 characters (aim for 600).
   - When a change needs this release of the Mac app, keep the last line
     (`… needs Prowl <VERSION> or later on your Mac.`) and fill in the macOS version, or remove
     it when no Mac change is needed.
   - Show the text to the user and **wait for explicit confirmation**. The release skill asks
     for every platform's notes at once.

3. **Listing.** Copy the newest `Mirror/iOS/AppStore/metadata/version/<previous>/en-US.json` to
   `metadata/version/<VERSION>/en-US.json` and set `whatsNew` to the confirmed text (use a
   JSON-aware tool, for example `python3` with `json.dump(..., ensure_ascii=False, indent=2)`).
   Change the other fields only when the user asks. Commit only that file:
   `git commit -m "Add the App Store listing of Prowl Mirror <VERSION>"`, and push `main`.

4. **Build and upload.** `MIRROR_IOS_VERSION=<VERSION> ./scripts/release-mirror-ios.sh`
   (several minutes; run it in the background). It archives `HEAD`, uploads to TestFlight,
   waits for processing, and adds the build to the internal group. Write down the
   **Build ID** and the build number from its last table.

5. **Tag.** `git tag -a mirror-ios/v<VERSION> HEAD -m "Prowl Mirror iOS <VERSION> (<BUILD>)"`
   and `git push origin mirror-ios/v<VERSION>`. When the tag exists from an interrupted run
   and points to another commit, ask before moving it.

6. **Stage the App Store version** (run in `Mirror/iOS/AppStore`):
   ```bash
   asc versions create --app 6831901271 --version <VERSION> --platform IOS \
     --copyright "<YEAR> onevcat" --release-type AFTER_APPROVAL --if-exists update
   asc release stage --app 6831901271 --version <VERSION> --build-id <BUILD_ID> \
     --metadata-dir ./metadata --confirm --output markdown
   ```
   - `--if-exists update` also sets the release type of a version that exists from an
     interrupted run.
   - `stage` reuses the version, applies the metadata, attaches the build, and runs the
     readiness checks. It must end with every step `ok` and 0 blocking findings. The usual
     advisories (SDK not verifiable, App Privacy not verifiable) are expected.
   - Check What's New on the version:
     `asc localizations list --version <VERSION_ID> --output json` (the `whatsNew` field).
   - On a blocker, fix it and run the same `stage` command again; it resumes.

7. **Submit.** Submitting is outward-facing: do it only after the user confirmed this release.
   ```bash
   asc review submit --app 6831901271 --version <VERSION> --build-id <BUILD_ID> --confirm
   asc review status --app 6831901271
   ```
   The state must be `WAITING_FOR_REVIEW`, and `releaseType` `AFTER_APPROVAL`
   (`asc versions view --version-id <VERSION_ID>`).

8. **Report.** Version, build number, Build ID, version ID, submission ID, tag, and the state.
   The version is released automatically after approval.

## After App Review

- **Approved**: App Store Connect releases the version by itself (`READY_FOR_SALE` /
  `READY_FOR_DISTRIBUTION`). Only a version whose release type was changed to MANUAL waits in
  `PENDING_DEVELOPER_RELEASE`; publish it with `asc versions release --version-id <VERSION_ID> --confirm`.
- **Rejected**: read the reason (`asc review status --app 6831901271`, and the Resolution
  Center in App Store Connect). A fix needs a new build: fix on `main`, then repeat from step 4
  with the same version (`--if-exists update` reuses it) and move the tag after confirmation.
  A metadata-only answer needs no build.

## Pitfalls

- `release-mirror-ios.sh` refuses a dirty tracked tree. Commit the listing before the build.
- `asc metadata apply` needs `--include localizations,…` written out; `release stage
  --metadata-dir` applies the whole folder, so prefer it.
- Never submit a version while another one of this app waits for review.
