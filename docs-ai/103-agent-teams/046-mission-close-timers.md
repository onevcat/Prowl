# The idle interval of an accepted Mission

The [planned close](045-missions-sidebar-and-coordinator.md#the-planned-close) has two requirements. The team
must be idle for 72 hours, and the row must offer a notice for 24 hours while Prowl runs. A single date cannot do
both jobs. For example, a person can quit Prowl on Monday before the notice and start it again on Friday. The
notice must then give them until at least Saturday.

## Which clock runs

`MissionList` already reads the facts for the shared summary. Use the same facts, including the work of a role
on behalf of a member. A completed state without an accepted brief does not qualify. A parent agent can accept
a brief, so the seen mark is not a condition. A working lead keeps its accepted result but loses the timer. The
Missions page uses `isLeadWorking` for the busy row. Neither the summary of `mission status` nor the attention
of the existing sidebar changes.

- The first observation of an idle, accepted team saves a start date, an ID and its [activity version](044-mission-activity.md)
  in `closeTimer`, an optional part of the Mission body. No schema change or new event is necessary. This is a
  local observation, not a snapshot for an action: it must not break a batch of edits. A different version starts
  a new interval. Pending writes or a failed read cannot make a timer due.
- At 48 hours, `MissionRow.closeNotice` can supply `closeAt` and, later, a reason that stops the close. The app offers
  it while **Show Missions in the sidebar** is on (`MissionList.setOffersCloseNotices(_:)`). While the setting is off, no
  row can display the notice. Then the app saves the idle start and the time already offered, but offers no notice and
  cannot reach the due state, so no Mission closes because it was idle for three days. The
  [close after a merge](048-mission-close-after-merge.md) is a different path. It does not read this setting. No view
  callback is necessary.
- The row does not need a live countdown. One wake serves the list. The app measures the time it can offer the
  notice with uptime and saves the elapsed duration every ten minutes and on a normal quit. A new process starts
  with the saved duration, not the deadline of the last process. A change to the system date cannot supply time
  on the uptime clock.
- **Keep Open 3 Days** calls `keepOpen(_:notice:)` with the row ID and the notice. Check the current timer ID,
  facts and activity version in the store, not the in-memory uptime sample. A failed read can clear that sample
  while the row stays on screen. Only `.postponed` confirms a new interval with a new ID. For `.stale`, use the
  latest row. For `.retry`, tell the person that the postponement was not saved and ask them to try again.
  The original deadline can still apply.

## When the time is up

`due` starts at most one check per Mission. It is **not** permission to close. A build without the notice
line cannot start a check. The private Debug fixture can enable the line data with its own clock.

1. Take the ID of the plan, a fresh activity version and the worktree identity. Check the worktree in the
   background. Confirm the repository, path, branch and HEAD on both sides of the Git risk check. The branch
   at the start of the Mission is not its identity.
2. Use the same standard as the [cleanup check](../100-merged-worktree-cleanup/000-plan.md): **any** remote-tracking
   branch that contains HEAD is enough. For example, after a merge the topic branch can be gone and `origin/main`
   can still contain its tip. No configured upstream is necessary. An idle timer has no verified merge to exempt
   a squash. It never fetches, even for submodules. Stale local refs can delay a close. Set `GIT_NO_LAZY_FETCH=1`
   for these checks instead of the Git 2.45 command-line option. Also set `GIT_ALLOW_PROTOCOL` to the empty
   string: on older Git a partial clone must not contact a remote to get a missing object.
3. On the main actor use [the shared close](048-mission-close-after-merge.md) without an exemption, a wait or a
   forced close. The last synchronous check reads the plan again. The same ID, activity version, both time limits,
   retry date and idle facts must still hold. **Keep Open 3 Days** changes the ID but need not change the activity
   version. Discard a late result in either direction: no close and no reason on the new plan.
4. Commit the close before ending panes. Record `inactive` with no PR reference in the [history](043-recently-closed-missions.md).
   Release the worktree but do not archive it, delete it or close children. Reopen follows the existing rules.

## Why a Mission stays open

Work or input invalidates the interval. A pause, interruption or unaccepted result prevents a close. A pause of
the Mission or of all Missions also removes its timer, with the reason of the last check: the person did
something, so the three days start again when the pause ends. This is different from the setting of the sidebar,
which keeps the time already counted. A failed read or a pending write is never proof of safety. The shared check
also protects members that are starting, workflows, child Missions, tasks, questions, gates and protected panes,
including recent input.

For a plan that is still due, keep the reason and the next check together in the timer. The next check is
24 hours later, even across a restart. The row can show `blockedReason` and still offer postponement. Do not
add an event or a reminder. Distinguish **no remote branch to compare** from **unpushed commits**. A repository
with no remote refs can therefore stay open indefinitely. Uncommitted or untracked files, local work in a
submodule, a missing or replaced folder, an archive or removal in progress and inconclusive checks also keep
the Mission open. None of these checks requires the PR service.

A timer close itself deletes no files. When a Mission blocked automatic cleanup on merge,
[B13b](049-automatic-worktree-cleanup.md) checks the merge again after the last close and
uses the current cleanup setting only if the worktree is still safe.

## Checks

`MissionTimerTests` drives the two clocks independently. `MissionIdleCloseTests` changes the plan, activity,
work and checkout during inspection. `GitRemovalRisksIntegrationTests` uses local bare repositories and a
submodule. A Git wrapper simulates an older client with a complete repository and a partial clone.
The private `timers` scenario postpones once, observes a missing remote with no change in attention,
pushes to another branch, advances to the next check and verifies one close, its reason and a reopen.
