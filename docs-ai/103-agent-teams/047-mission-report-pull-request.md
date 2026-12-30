# Link a pending Mission result to an open pull request

A lead can report a result before the pull request exists. An older branch can also have a
merged pull request with the same name. A future automatic close needs evidence that an open
request covered this delivery. This slice only records that evidence. The result still waits
for its decision, and the Mission still holds the worktree.

## At delivery

Only the lead's successful result on a brief from the person qualifies. A coordinator or a
parent agent keeps responsibility for its own decision. A forced report with outstanding work
cannot qualify later just because the other tasks finished.

Read the branch, full commit ID and change count from one Git status. Require a clean local
checkout with the same worktree ID, repository root, path and directory creation date. Compare
the human input version of [044](044-mission-activity.md) across the read. Save it with the
checkout and the Mission, task, assignment and submission in the submission itself. Briefs
have no submit gate today. A gate attempt that differs from the recorded absence of a gate
prevents the link. Missing evidence never prevents a manual decision.

## After delivery

Run a lookup after the write and retry on later pull request refreshes for the same worktree.
Respect the repository's pull request setting and GitHub account. A refresh may find a request
opened after delivery. It cannot recreate missing delivery evidence for an old result.

Query the configured remote projects for open requests on the exact branch. The worktree row
picks one request for display, which cannot establish uniqueness. Require a complete answer
from every project, one candidate in total, a known source repository on the same host and the
original source commit. An incomplete page, a partial error or an unknown remote leaves the
report unlinked. For GitHub compare headRefOid. For GitLab compare diffHeadSha. Never compare
a merge commit with the delivered commit.

Recheck the remotes, checkout, branch and clean HEAD. Inside the write transaction require the
same pending result and human input version. Store the platform, host, target and source projects,
number, URL, branch and source commit alongside the exact delivery identity in the Mission body.
A later refresh cannot replace a link to the same delivery. A returned result needs new evidence
on resubmission. Readers must match the current submission before using a link.

Both JSON additions are optional. This step leaves the database version and CLI payloads alone.
Merge decisions, automatic close, and reconsidering cleanup after the last Mission closes are
separate changes.
