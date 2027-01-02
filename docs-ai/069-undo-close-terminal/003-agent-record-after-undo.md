# 069.003 — The agent of a pane after an undo

## Problem

A close ends the record of the agent in the pane (`gone`, `pane-closed`), but an undo brings back the same process.
Before this change the record stayed `gone`. The row of a coordinator said "Its agent ended" and offered Resume while
the agent still ran. Resume then had to refuse. The agent had no ID, so `prowl inbox`, `mission card` and
`mission reply` failed in its pane, and the results for it stayed in the queue.

## Rule

The undo asks one question: does a process that Prowl saw in this pane before the close still run? A process is a pid
with its start time.

| Process | Record |
| --- | --- |
| It runs | `live` again: the same agent ID, the same pane. `agent.resumed` with the actor `app.undo-close` |
| It ended or is suspended | It stays `gone`. The reason changes from `pane-closed` to `agent-exit`, as if the pane never closed. No event and no notice, because nobody lost the agent a second time |
| Prowl saw none (a remote agent, or a close before the detection) | No change |

A record also stays as it is when:

- the pane belongs to a member or a workflow role of a Mission, because the Mission already has the notice about the loss;
- a resume made the record live in another pane;
- the close ended the start of a coordinator that had no session. Its row offers "Edit and Retry…".

A coordinator whose agent ended before the close gets `agent-exit` back too, so its row and its questions return.

## Work of the agent

- **Inbox.** The agent gets what it did not read, as one line. Prowl types nothing when there is nothing to read. It
  does not list the open work as a resume does: the agent kept its conversation.
- **Tasks.** A loss settles 300 ms after the close. An undo before that keeps the task and its assignment. After that
  the task is `interrupted`, and the undo moves it back as a resume does: with the next assignment and one line.
  A second close can come before Prowl typed that line. An undo of it within 300 ms brings the line back with the same
  assignment. A later one makes the next assignment again.
- **Questions to the person.** They come back with the row, without a second reminder.
- **Resume.** A resume that waits for the old process ends with `live` and opens no pane. The row of the coordinator
  does not keep its error when the agent is back.

## What an undo does not bring back

- A result of `prowl agents wait` that already returned. Wait again.
- A task of an agent that cannot resume, for example because Prowl does not know its session, after the 300 ms. Also a
  new task whose first line Prowl did not type before the close.
- The return of a submitted task outside a Mission. The submission keeps the evidence of the pane from before the close,
  so `prowl task return` says that the holder is gone. Use `prowl task move` or `prowl task cancel`. A resume has the
  same limit.
- A workflow step that failed with the close.
- The notifications of the pane from before the close.
- The start of a coordinator that had no session when its pane closed. Use "Edit and Retry…".

## Code

`WorktreeTerminalManager.undoClose()` calls `AgentRecordBook.surfaceRestored(_:)`, which keeps the last processes of a
closed pane until the undo or until the surface is free. `agentReturned(_:to:)` moves the tasks.

## Verification

- `AgentUndoCloseTests`, and `CoordinationLockTests.anUndoWaitsBehindTheWriteOfItsClose`.
- The acceptance scenario `new-mission` closes the coordinator, lets a lead submit, undoes the close, and checks that
  the result comes one time. Its trigger is `App/Sources/Support/UndoClosePlayback.swift`. It is inside of `#if DEBUG`
  and works only in the private copy of the acceptance.
