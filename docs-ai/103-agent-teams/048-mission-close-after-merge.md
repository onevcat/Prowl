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
