# 043 — Recently closed Missions

Release 2 acceptance follow-up to [035](035-close-and-reopen.md) and [036](036-mission-summary.md).

This change provides data and commands for the Missions sidebar. It adds no UI or CLI entry.
The layout and the controls are in [045](045-missions-sidebar-and-coordinator.md#recently-closed).

## History

- Read on demand. A commit that refreshes the active sidebar does not fetch history. The CLI list still shows
  open Missions. Accepting a result alone leaves the Mission open and its worktree in use.
- List closed teams across projects or by stored repository root. Use the last close per team, then apply the page boundary.
  A second close moves that team to the top without repeating it on an older page. The event sequence orders ties.
  The default pages contain 20 teams or 50 events. The log stops at the selected close.
- Save the close reason and the members to resume in the close transaction. The optional JSON field
  `closeReasons` maps each close sequence to an open-ended `kind` and optional `reference` and `url`.
  This needs no schema migration. Older records use the event actor when it identifies the app or a command.
  An unknown reason is simply “Closed”. No reason implies that a person accepted a result.

## Reopen

Check the displayed close sequence again before reserving places. Use the same command as the CLI with the
person in the app as the caller. The checks and the recovery of sessions remain those of 035. No worktree is
created, no child Mission starts and no cancelled work is restored. A partial reopen returns
the name and problem of each member that could not return. A lead that could not resume is a different result
from a refusal, because the Mission is open and interrupted then. The app gets only the cause, in its own words
where the text of the CLI names a command. The CLI adds the commands that start the lead or the member. After each
result the caller reads the history again.

## Verification

`ClosedMissionTests` covers history across launches, paging by team and event, same-name teams, project
isolation, repeated closes, stale and simultaneous reopens, partial recovery and older or unknown reasons.
Exercise `close-reopen` and `merged-while-working` in private copies.
