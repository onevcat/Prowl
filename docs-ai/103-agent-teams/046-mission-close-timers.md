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
- At 48 hours, `MissionRow.closeNotice` can supply `closeAt` and, later, a reason that stops the close. B16 enables
  this with `MissionList.start(offersCloseNotices: true)` when the row can display the notice. Until then the app
  saves the idle start but offers no notice and cannot reach the due state. No view callback is necessary.
- The row does not need a live countdown. One wake serves the list. The app measures the time it can offer the
  notice with uptime and saves the elapsed duration every ten minutes and on a normal quit. A new process starts
  with the saved duration, not the deadline of the last process. A change to the system date cannot supply time
  on the uptime clock.
- **Keep Open 3 Days** calls `keepOpen(_:notice:)` with the row ID and the notice. Check the current timer ID,
  facts and activity version in the store, not the in-memory uptime sample. A failed read can clear that sample
  while the row stays on screen. Only `.postponed` confirms a new interval with a new ID. For `.stale`, use the
  latest row. For `.retry`, tell the person that the postponement was not saved and ask them to try again.
  The original deadline can still apply.

`due` is a set of IDs for another check, **not** authorization to close. This slice has no close, archive or
cleanup action. A later close must get a fresh activity snapshot and apply the shared safety checks again after
any asynchronous work. Never use just the date or `due` to close a Mission.

A timer close itself deletes no files. When a Mission blocked automatic cleanup on merge,
[B13b](049-automatic-worktree-cleanup.md) checks the merge again after the last close and
uses the current cleanup setting only if the worktree is still safe.

## Checks

`MissionTimerTests` controls the two clocks independently, including restart, loss of unsaved time, typing,
a stale button and a busy lead. `timers` in the private Debug copy runs an actual accept, advances only the
clock of the list, postpones once, and checks the new deadline, Mission log, summary, Needs You and reminders.
The fixture has no public command to set a clock or to select a Mission.
