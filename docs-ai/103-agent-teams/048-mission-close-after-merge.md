# Close a Mission when its pull request merges

A person can merge the change outside Prowl without returning to decide on the lead’s result.
Only the current successful brief waiting directly for that person can end this way. A supervisor
still decides on its own brief. An accepted result follows the separate idle timer.

## Compatibility

Opening a coordination database upgrades it to version 11, including upgrades from version 8
in the last release and version 10 in development builds. Existing rows need no conversion.
The version protects readers that cannot decode the new task decision, `merged`. It records
neither a human acceptance nor a cancellation. Ship the app and the CLI together. An older CLI
can still forward JSON, but its text renderer can fall back to just the command’s success line.
The database upgrade is one way. In an isolated test, the previous development app created
a version 10 database. The new app opened a copy and upgraded it to version 11. The previous app
still launched with a copy of the upgraded database, but `prowl mission status` returned
`MISSION_FAILED` with “Coordination storage is unavailable in this instance.” The database stayed
at version 11. Back up the data before upgrading if you need to return to the previous app.

## Evidence

Keep the original [delivery](047-mission-report-pull-request.md). To establish uniqueness, a lookup
must cover all remote projects. Even a working GitHub origin alongside a local path or an unknown
Gitea host leaves the result for manual review. A complete search with no candidates starts a
five-minute cooldown for that submission on both platforms. A new submission or a forced refresh
runs immediately. The cooldown expires on restart. It never delays a check of a linked request.

Only a request seen open for the delivered revision qualifies. A request opened and merged during
the cooldown can therefore leave the result waiting. Seeing a merged request in the worktree list
can explain this to the person but cannot establish the missing link.

Look up the original project and number. Match the host, source project and branch again. Compare
GitHub’s headRefOid or GitLab’s diffHeadSha with the delivered revision and clean local HEAD.
Even one extra commit made through the web interface changes the revision and prevents closure.
Squash merges are safe because the resulting merge commit does not enter the comparison.

## The reason below a pending result

Use one localized string for the expanded Mission row (`MissionSummary.mergeCloseReason`),
the text of `prowl mission status` and its optional JSON field `summary.merge_close_reason`.
It belongs to a submission. Clear it on a manual decision, a return or a replacement.
A normal wait for an open request or the next search has no extra line. A confirmed merge
adds “The Mission stayed open after the merge.” before the reason. A GitLab project uses
“merge request” in the same sentences.

| Condition | Example text |
| --- | --- |
| Unknown remote | Prowl can’t identify one of the remotes to confirm a unique pull request. Review the result manually. |
| No earlier observation of the open request | Prowl couldn’t verify an open pull request for this result before the merge. Review it manually. |
| Extra commit or branch change | The revision has changed since the result was reported. Review it manually. |
| Worktree changed | The worktree changed or has uncommitted changes. Check it before closing. |
| Service unavailable | Prowl couldn’t check the merge. It will try again on refresh. |
| More than one match or a partial reply | Prowl couldn’t confirm a single match for this result. Review it manually. |
| Closed without merging | The pull request closed without merging. Review the result manually. |
| New input | Someone entered input after the report. Review the result manually. |
| No evidence at delivery | Prowl couldn’t verify the reported revision. Review the result manually. |
| Activity or a launch | The Mission is still active. |
| Pause | The Mission is paused. |
| Unfinished work | The Mission still has unfinished work. |
| Protected pane | A pane still needs your attention before it can close. |
