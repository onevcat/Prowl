# 050 — The reminder of a result ends after a day

A lead sends its result, no pull request merges, and the person does not decide. Before this change, the bell, the
number of the Dock and the tab **Missions** called the person until the decision, for weeks if necessary. Now the
reminder has 24 hours. After that the result stays open and calls nobody.

Time never decides about a result. It is not accepted, its task stays the same, and `prowl mission status` and the log
do not change.

## Which items

| Item for the person | After 24 hours |
| --- | --- |
| A successful result | Quiet |
| A failed result, a question, an approval, one more return, a gate, a lead that is gone, an automatic pause | Still calls |

An automatic pause, a gate, a question or a prompt in the same Mission brings the row back to the top.

## Which time counts

**Only the time in which Prowl can remind the person.** A result from Friday evening is new on Monday when Prowl was
closed at the weekend. The [planned close](046-mission-close-timers.md) counts its notice in the same way.

- `ResultReminderClock` measures the uptime, so the sleep of the Mac does not count. A change of the date has no effect.
- A pause of the Mission, or of all Missions, holds the reminder ([038](038-mission-pause.md)). Its time does not count.
- The time is in `resultReminder`, an optional part of the Mission body, with the version of the result. The version of
  the database does not change. Prowl saves the time every ten minutes, at a pause, and on a normal quit. A crash loses
  ten minutes at most, and then the reminder is longer, not shorter.
- When Prowl cannot read its items, it forgets the time since the last save and reads again after a minute. A pause can
  be among the items that it did not read.
- A new submission is a new version. It starts at zero and has its own notification.
- The save that ends the reminder is a transaction. The bell and the Missions page have their own lists, and only a
  committed transaction makes both read again.

A merge that Prowl could not use to close the Mission ([048](048-mission-close-after-merge.md)) does not bring the
result back. Prowl keeps that observation only in memory, so the bell would change after a restart.

## What the person sees

- **The bell** has its color only for items that still call. The popover has the old results at its end, in
  **Older Results** with their number. The section is closed each time the popover opens. The rows and the answers in it
  are the usual ones.
- **A row does not change its section while the person uses it**, for example while it has a draft or sends an answer.
  The row on the Missions page and the mark of the worktree change at the same time as that section.
- **The Dock** does not count an old result, and the change gives no notification.
- **The Missions page** puts the row after the paused Missions and before the completed ones. The tab does not count
  it. The row still says "Needs you", in gray and with an empty bubble in place of the full red one. The mark of the
  worktree on the Repos page is the same.

`MissionRow.isQuiet` is only for the place and the mark. The summary of the Mission stays `needs_you`.

## Archive or delete a worktree with such a result

A Mission holds its worktree until its close ([030](030-b13a-worktree-guard.md)). Before this change, the dialog counted
a finished result as "tasks: 1", and the person had to ask for the archive or the delete again after the close.

- The dialog shows the text of a successful result that the person did not accept, also when other work is open.
- **End and Archive** or **End and Delete** takes the place of **Close Missions** when nothing else is open: each
  Mission in the list has such a result or is completed, and nothing protects a pane. This includes the other terminals
  in the worktrees, because the archive or the delete closes them too. The result can be new. It does not need to be
  old.
- The close is the usual one ([035](035-close-and-reopen.md)). The task ends as cancelled, not as accepted.
- The archive or the delete starts in the same step as the close. No new Mission and no automatic cleanup can take the
  worktree between them. The check for Missions runs again. If the archive or the delete then fails, the Mission stays
  closed and the worktree stays.
- All worktrees of one request continue together, or none. An archive and a delete in one dialog do not continue.
- The dialog shows its list again when new work started, or when a pane has input or work again. Nothing closes then.
- The person agreed to clean up one worktree. If it has another branch or another folder at the confirmation, or if its
  Missions closed in a terminal and another pane is in use now, Prowl closes nothing and asks for a new request.
  Prowl reads the folder from the disk, but the branch from its list. It does not ask Git in this step. With an old
  list, a delete removes the branch that the person agreed to.

The sheet that cleans up merged worktrees keeps its two steps, because it has a row with an outcome for each worktree.

## Tests

`WorktreeArchiveIntegrationTests` has the cleanup in one step with real Git, and each kind of open work that still
needs two steps. `ResultReminderTests` has the clock: the last second, a restart after 30 hours, both pauses, a new
submission, and a Missions list that nobody refreshes. `NeedsYouFeatureTests` has the sections, and `MissionPageTests`
the order and the number of the tab. In real panes, the scenario `person-decides` moves the clock by one day before
the decision, and checks the Dock, the log and the notifications.
