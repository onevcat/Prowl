# 016.016 — Fewer Mac Runs

## Context

GitHub runs at most five Mac jobs at the same time for this repository, and more than half of the wait for a ready
pull request was the queue. The last 200 runs of `test` before this change (22 hours, 2026-12-28 and 29) used about
5,060 Mac minutes:

- Pull request runs without the acceptance pack used 66%. Most of them were drafts. A later push cancelled 90 of the
  155 runs. GitHub does not record the draft state of a run, so there is no exact number for drafts.
- A successful run used 40 to 44 minutes when it had the pack, and the pack was about 22 of them.

In two days the pack failed five or six times on pull requests. Each time the cause was in a scenario or in the stub
agent. It found real errors when authors ran it on their own Macs.

## Change

- **A draft runs only `scope` and `checks`.** `checks` needs one Mac for about a minute. The builds and the tests start
  when the pull request is ready for review. The summary of `scope` says what did not run.
- **Pull requests and pushes to `main` do not run the acceptance pack.** The jobs `scenarios` and `acceptance` and the
  shared app are gone. The author runs the related scenarios locally and writes the result in the pull request.
  `acceptance-daily` runs everything on `main` each day, and by hand before a release
  ([acceptance](../103-agent-teams/acceptance.md)).
- **`main` still builds and tests**, because only `main` saves the large caches.
- `mirror-ios` and the pull request trigger of `acceptance-daily` skip drafts too, and start at "ready for review".

The price: an error that only the full pack shows is found up to a day after the merge.

## Rules

- `main` has no branch protection. A green draft means only that the checks passed. Merge only when the newest ready run
  of the current head is green.
- Build and run the related tests on your own Mac before you mark a pull request as ready. After that, each push builds
  and tests everything, so collect the changes in one push.

## Rejected

| Idea | Reason |
| --- | --- |
| Keep the pack in ready pull requests, and skip it on `main` when it passed for the same tree | It saves only the second run. The pack still doubles the Mac time of each pull request. |
| Move `checks` to Linux | It uses the Swift toolchain of the Mac image. A different version can give a different result than `make check`. |
