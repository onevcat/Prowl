# 100.002 — Lossless Selection

## Context

The sheet selected a worktree only when its pull request was merged and it had no
uncommitted line changes. On a repository with submodules and review worktrees, this missed
most worktrees that are safe to remove. A check of the `agent-cluster` repository on
2026-12-17 found 43 worktrees: 39 could be removed with no loss, but the sheet selected 7.

| Worktrees | Count | Why the sheet did not select them |
| --- | --- | --- |
| Merged PR, only a submodule gitlink differs | 8 | `git diff HEAD --shortstat` counts a moved gitlink as `+1 -1` |
| Detached HEAD, commit already on `origin/main` | 21 | No branch, so no pull request, so never "merged" |
| Branch without a PR, commit already on `origin/main` | 2 | Same |
| Closed PR, commits pushed to a remote branch | 1 | Not merged |

Two cases show why the check must look inside the submodules instead of ignoring them:

- Each worktree's submodule is its own clone (`.git/worktrees/<name>/modules/<path>`) with
  its own remote-tracking refs. One clone showed 12 commits as unpushed until a fetch.
- Two worktrees had submodule gitdirs that point to paths that no longer exist. `git status`
  in the superproject reports them as clean.

## Change

"Merged" is replaced by "nothing exists only in this worktree". A git check runs when the
sheet opens. A worktree is safe to remove when it has no **removal risk**:

| Risk | Test |
| --- | --- |
| Unpushed commits | `git rev-list --count HEAD --not --remotes [<merged PR head>]` is not 0. The head of a merged PR counts as upstream, because a squash merge leaves the branch commits off every remote ref. |
| Uncommitted files | `git --no-optional-locks status --porcelain --untracked-files=normal --ignore-submodules=all` lists a tracked or untracked change. The untracked mode is explicit because `status.showUntrackedFiles=no` would hide untracked files. A moved gitlink is not a change of its own: the submodule checks below cover it. |
| Submodule: unpushed commits or uncommitted files | The same two tests inside each initialized submodule (paths from `.gitmodules`), recursively. |
| Submodule: unverifiable | The submodule has a `.git` entry but git cannot read it, or it has no `.git` entry and something other than an empty folder is at its path (files, a file, or a link). An empty `path` in `.gitmodules` is skipped. |
| Check failed | A git command of the check failed. |

Rules:

- **Cancellation.** Closing the sheet cancels the check: no new worktree check starts, and the
  fetch and the second pass do not run.
- **Lazy fetch.** When the superproject has unpushed commits, the sheet fetches all remotes
  of the repository once (the refs are shared by all worktrees) and checks those worktrees
  again. When a submodule has unpushed commits, the check fetches that submodule clone and
  counts again. A failed fetch keeps the risk.
- **Selection.** A row is selected when its check finds no risk and the worktree is not
  pinned. While its check runs, a row shows a progress indicator and cannot be selected;
  **Select All**, **Archive N**, and **Delete N…** wait until all checks are done.
- **Reasons.** A row that is not selected because of a risk lists the risks.
- **Remote hosts.** A worktree on a remote host keeps the old rule (merged PR and no line
  changes), because the check runs local git only.
- `GithubPullRequest` gets `headRefOid` from the GraphQL query for the merged-PR exception.
- The sidebar `+N -N` badge does not change: it follows `git diff HEAD`.

### Non-goals

- Ignored files (build output, local `.env` files) are not checked.
  `git worktree remove --force` deletes them, as before.
- No change to archive, delete, or branch deletion.

## Current state

- Check: `GitClient.removalRisks(at:mergedPullRequestHead:)` and `fetchAllRemotes(for:)` in
  `App/Sources/Clients/Git/GitClient.swift`; `GitRemovalRisk` in `GitClientTypes.swift`.
  `RepositoryHost.removalRisks(in:mergedPullRequestHead:)` returns nil for a remote worktree.
- Sheet state: `MergedWorktreeCleanup.RemovalCheck` (`running`, `finished(risks)`,
  `unavailable`), `Item.isSafeToRemove`, `Item.holdsLocalWork`, and the
  `removalRisksChecked` action. `.requested` starts the check (4 at a time,
  `mergedWorktreeRemovalCheckWidth`); `.dismissed` cancels it.
- Tests: `App/Tests/GitRemovalRisksIntegrationTests.swift` (real repositories with a
  submodule) and `App/Tests/MergedWorktreeCleanupTests.swift`.
- User docs: `docs/components/repositories-and-worktrees.md` → "Cleaning up merged worktrees".

## Refs

- PR #1242 (branch `feat/lossless-worktree-cleanup`)
