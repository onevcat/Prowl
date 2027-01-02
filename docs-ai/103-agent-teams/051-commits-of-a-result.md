# 051 — The commits of a result

A coordinator got only HEAD with a result. It compared `main..HEAD` and saw four commits that were not of the Mission.
It also read `changed files: 0` as "this result changed no files", but the number counts uncommitted files. Now a
Mission records where it starts, and a result lists its commits.

## The start

The start is **HEAD of the worktree before the lead of the Mission starts**. For a new worktree this is the commit where
its branch starts. For an existing worktree it is HEAD at that moment. Prowl reads it with a limit of one second. When
Git does not answer, the Mission starts without it.

It is `startCommit`, an optional part of the Mission body. **The version of the database does not change.** An earlier
Prowl ignores it. When an earlier Prowl writes the body again, the start is lost and the Mission counts as an older one.

An older Mission has no start, and Prowl does not guess one. The notice says so.

## What a result lists

Only the result of a brief has these lists. Members share one worktree, so a list for the task of one member would also
have the commits of the others.

| Range | From | Present |
| --- | --- | --- |
| `since_start` | The start of the Mission | When the Mission has a start |
| `since_last_result` | HEAD of the last result of the Mission, also of an earlier brief | From the second result |

Without the second range, the result of a second brief would list again what the parent already accepted.

```text
Git at submission: HEAD 5f1c…. Uncommitted files in the whole checkout: 0.
Decide yourself. Ask the user only if you still cannot verify the changes or required checks.
Committed since the Mission started (1a2b3c4d5e..5f1c2d3e4f): 1 commit, 2 files, +40 -5.
  5f1c2d3e4f Add the parser
  App/Parser.swift +40 -5
  App/icon.png (binary)
To see the full change since the Mission started: git -C /path diff 1a2b… 5f1c…
To see each commit since the Mission started: git -C /path log -p 1a2b…..5f1c…
```

A notice has up to 20 commits and 30 files of each range, and then the number that is left. The JSON has up to 100.
The totals always count everything. A subject is a text of the worker: Prowl removes its control characters.

## When a range is not exact

- **The lead merged a different branch.** The range has the commits of that branch too. Prowl counts the merge commits
  and says what they mean. `git log -p` shows no patch for a merge commit, so it hides how the lead resolved a conflict.
  The notice therefore gives `git diff` of the two ends of each range first. The totals and the files
  come from the same comparison.
- **The start is not in the history of HEAD**, for example after a rebase. The commits between them would include work
  of others, so Prowl lists none and says why (`not_ancestor`). The notice has a `git log` command to find them.
- **Nothing was committed.** The notice says this in one sentence and has no command for that range.
- **Git fails or needs more than one second** (`unread`). The notice still has both commits and the commands.

The lists are a second step after HEAD and the count, which keep their limit of 220 ms. A slow list never costs them.
When the pane of the lead closes, Prowl does not wait for the lists.

## Names

`facts.head` and `facts.changed_files` keep their names and their meaning. Only texts changed:

| Where | Before | Now |
| --- | --- | --- |
| Submission notice | `HEAD <sha>, changed files in the whole checkout: 0.` | `HEAD <sha>. Uncommitted files in the whole checkout: 0.` |
| `prowl task read` | `HEAD: <sha>, changed files: 0` | `HEAD: <sha>, uncommitted files: 0` |
| Review Loop gate | `<sha> (2 changed)` | `<sha> (2 uncommitted)` |

Rule 6 of the coordinator tells it to use these lists and not to compare with main.
