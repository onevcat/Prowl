# Automatic worktree cleanup

## Expired archives

A person can keep working in an archived folder from another terminal. A safe archive on
Monday can contain the only copy of a file by Friday. The first batch after a change of the
retention period and every later scan use the same check. The first batch stays within the
list the person confirmed.

A new archive records the repository root, branch and folder creation time before its script
runs. For a detached HEAD the exact commit takes the place of a branch. Never look up a
request by the folder name or delete a branch of that name. An unknown checkout or creation
time cannot establish a match. Older records have only a path and an
archive date. They remain eligible under the current Git checks. The fields are optional in
the archived list in user defaults. The coordination database is unchanged.

The [removal check](../100-merged-worktree-cleanup/002-lossless-selection.md) covers tracked
changes, untracked files, commits on no remote branch and submodules. It excludes ignored
files. An unavailable check keeps the worktree.

Previously, expiry could run `git worktree remove --force` on a remote host. Prowl cannot
run its removal checks there, so remote archives now require manual deletion. Their rows
explain this and do not schedule hourly retries.

A squash merge leaves the original commits off the target branch. An automatic archive on
merge saves the head of the merged request for that branch. At expiry only the exact same
HEAD can use this exception. For a manual or older archive, the app can ask for the branch's
pull or merge request if fetching is enabled. A missing or different answer grants no
exception. Submodules never inherit the exception.

Both paths support GitHub and GitLab. For a GitLab merge request, the source branch and
`diffHeadSha` supply the branch and commit saved at archive time. A lookup at expiry uses
`glab` for a recognized GitLab host. An unknown host or unavailable tool cannot establish
a merge.

While Git runs, the person can restore the worktree or change the retention period. Check the
archive, period, checkout, occupied panes and Mission guard again before entering deletion.
Reserve the tree in that reducer turn. No check can exclude an external writer racing Git.

The archived row explains a refusal. For a local worktree the next repository scan can try again after one hour.
The same delay applies when removal itself fails, before the reload that follows a failed
removal. Otherwise the reload would immediately start another inspection of the same tree.
A restart or a change of retention period clears this delay. The delay and reason live only
in the current app process. Manual actions do not use this delay.

## A merge while a Mission uses the worktree

When an automatic archive or delete on merge reaches the Mission guard, save the identity of the
local checkout, the branch, the request URL and number, and its head commit. The optional
`blockedMerge` field in the Mission body survives a restart and needs no schema change. Never
save the action. A manual request, archive expiry, a failed store lookup or a disabled setting
cannot create this evidence.

The transaction for a successful close consumes the evidence. Registration and reopen require
exclusive use of the tree. If another Mission still holds it, keep the tree. After the panes
close, the app can check the released tree once. This applies to ordinary and forced closes,
the merge decision and the idle timer. A manual archive or delete owns its targets even if
its script immediately fails. Starting the app and replaying a close never start this check.

Closing a pane removes its surface and undo record synchronously. After closing all panes,
verify that none remain. If any survive, log the failure and keep the tree. Send the check
on the same terminal event stream as the agent removals, after all of them. This lets the
sidebar drop the closed agents before it checks for other occupants. Process exit can come
later. A skipped check never retries on the same evidence.

Check the close event before starting the lookup and again before acting. A later close on the
same worktree invalidates the earlier check, even if a different team occupied it in between.

Use the person's current cleanup setting. Require the same repository, directory creation time,
branch and HEAD. Ask GitHub or GitLab for the original request by number. Check its URL, target,
source, branch, head and merged state. A source on a different host or missing from the current
remotes does not qualify. A restored app can do this before a sidebar refresh. A conflicting
sidebar entry stops the check.

Check the [removal risks](../100-merged-worktree-cleanup/002-lossless-selection.md) with only
the exact merged head exempted. A pinned tree stays. Recheck the checkout, settings, open
Missions, active agents, protected panes and competing operations before reserving the normal
archive or delete in the same reducer turn. Keep the tree on any uncertainty. A failed check
leaves the cleanup sheet available. The normal action reports its own result. A branch can
be deleted only for a worktree created by Prowl and with branch deletion enabled.
