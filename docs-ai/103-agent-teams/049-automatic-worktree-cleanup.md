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
