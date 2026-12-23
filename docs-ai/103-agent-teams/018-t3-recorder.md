# 103.018 — T3: Recorder and live acceptance

T3 records a run of real agents and turns it into a scenario file. It has two PRs: the export and
the recording of commands, then the live run.

## Part 1. Export and recording (#1292)

`prowl events export` returns the event rows of the coordination store in pages. It is experimental,
it is not in the bundled skills, and it works in each build. An event names a record and holds no text.

### Commands are recorded in private Debug copies only

The plan says that the export has "the commands that each agent sent and the answers that it got".
The store did not have them. A permanent record would keep the prompts, messages and terminal text of
the person on the disk, and only a test needs it. Thus:

- An ordinary instance, Debug or Release, records no command. Its export has the event rows only.
- `CommandRecorder` is not in Release builds. In a Debug build it works when `PROWL_ACCEPTANCE_RECORD=1`
  is set **and** the process is the signed private copy of `private_bundle` with its own data
  directory. `PrivateAcceptanceCopy` makes this check for the recorder and for `InboxCheckpoint`.
- The recording is `commands.jsonl` in the directory of the run, outside the app data. It is raw data:
  do not commit it.

### Where a command is recorded

`CLICommandRouter.route` is the one place that knows the caller, the command and the answer. The
native hooks of an agent also pass through it, so the recording has the ends of turns. Each entry has:

| Field | Meaning |
| --- | --- |
| `caller` | The actor that an event of this command has: `pane:<uuid>`, `cli:<pid>` or `app` |
| `command`, `input`, `response` | The command name, its decoded input and the complete answer |
| `after`, `through` | The last event before the command and the last event at its end |

`after` and `through` put the command and the events in one order without a clock. Commands overlap:
events of other callers can also be in the range of a long wait. An entry is written at the end of
its command, so a wait comes after the commands that ran during it. A command that still runs is not in the
export. Pages follow `through`, which has the same order as the file: each command is in one page, also when it
ends between two pages, and the joined pages are equal to one large page.

A recording with a gap looks complete, so it cannot be exported. If one entry cannot be written, or one
export cannot read the file, each later export fails. A recording belongs to one process: the app makes a new file when it starts
and does not continue an old one, because a new process cannot know if the old file has a gap. Thus an app that
restarts while the old file is there cannot export a recording.

### Limit

The CLI refuses a wrong flag or a missing argument before it talks to the app. The recording does not
have these attempts. An agent that guesses the syntax of a command shows only its later, valid commands.

## Part 2. Live run and reduced scenario

`scripts/acceptance/live.py` runs the agents, and `scripts/acceptance/record.py` reduces and compares.
How to use them is in the [acceptance manual](acceptance.md#live-run).

### The lead gets goals, not commands

The prompt says which agent gets which task, that both tasks go out before either is finished, and that
the lead must end its turn and be told about the answers. Since run 10 it also says that the lead decides
whether the answers are good enough. It names no command. Thus the run also tests the `prowl-cli` skill of
the build, which the script copies into the test repository. When a run fails because an agent did not follow
the skill, change the skill or the product, not the prompt.

The order of the answers does not depend on time: the check of the first worker waits for a file, and the
script makes that file after the lead has read the other answer and ended its turn.

### The reducer

The reducer takes the steps from the commands and the events from the store. `run.validate` then derives the
events again from the steps, so the two sources check each other. It fails, and does not guess, when an agent
did something that a scenario cannot show, such as a wait while the task was open.

Each prompt and answer becomes a fixed text. `check_clean` then fails on a path, an ID, a time, or a text
that is in the recording. A worker must still have reported the real last line of its check.

An answer, its notice, the pointer and the read must be about the same task and the same item. A wait counts
from the moment when it started, so a wait that began before the answer is refused.

One step is not from an agent: at the end the driver waits for both receipts. The lead can finish without
`agents wait`, and the check of the receipts must not depend on that.

### What the live runs found

| Run | Skill | Result |
| --- | --- | --- |
| 1 | Before | Stopped before an agent started: the pane did not find `prowl`. The script now puts a link in the `PATH` |
| 2 | Before | 36 s. The lead gave both tasks without `--notify`, so the script stopped |
| 3 | Before | 47 s. Pass |
| 4 | After #1294 | 48 s. Pass |
| 5 | After #1294 | 47 s. Pass. This was the first recording in the repository |
| 6 | After #1299 | 57 s. Pass |
| 7 | After #1299 | 633 s. Pass, after a person closed the update prompt of Codex. The lead wrote no `FINAL` line |
| 8 | After #1304 | 74 s. Pass |
| 9 | After #1304 | 51 s. Pass |
| 10 | After #1304, new prompt | 64 s. Pass, but the lead returned two correct answers. The lead wrote no `FINAL` line |
| 11 | After #1304, new prompt | 56 s. Pass |
| 12 | After #1304, new prompt | 55 s. Pass. This is the recording in the repository |

- **`--notify`** was missing in one of two runs with the old skill, and present in both runs with the new
  example (#1294). The sample is small.
- **The lead did not decide in runs 3 to 5.** It read the notice and used the answer. It did not run
  `task read`, `task accept` or `task return`, also with the example in the skill. Thus the first recording had no
  decision.
- **With the notice of amendment 020 the lead checks each answer, but it does not always decide.** In runs 6
  and 7 it ran `task read` for all four answers and accepted one. In run 6 it said that it had not decided
  and left that to the person. In run 7 it did not accept the second answer, because the task showed one
  changed file. That file was the release file of the script, which both runs had, so the second answers are
  weak evidence about the notice. The file is now in `.git`, where it does not count as a change.
- **Amendment 021 did not make the lead decide.** In runs 8 and 9 it checked three of the four answers with
  `task read`, and it accepted and returned none. The notices said "Decide yourself", and no task had a changed
  file. The lead gave the reason: the user had not asked for a decision. In run 8 it "left it undecided, since
  you asked for the result and not to accept the task". In run 9 it said that the request was only for the last
  line and not for a decision on behalf of the user, and it asked the user what to do. It seems that this model
  does not take the text of a tool as permission from the user.
- **With explicit permission, the lead made a decision on all six answers in three runs.** From run 10 on, the
  prompt has one more sentence: "You decide whether their answers are good enough." The lead checked each answer
  and used the commands from the notice. The sample is small: one lead model, one simple task, and no run
  without the notice or the skill.
- **A decision can be wrong.** In run 10 the lead returned both answers. They were "Docs checked" and "Tests
  checked", which are the real last lines, but the lead said that they were not. In runs 11 and 12 it accepted
  all four answers. The script ended run 10 before the workers answered again. It now waits until the lead has
  also read the answer to each return.
- **A pass means that the recording is complete.** The script checks that the lead read all answers and ended
  its turn. It does not check the decisions or the `FINAL` line.
- **A new version of Codex stops the start** with an update prompt. The script did not know that prompt in
  run 7. It now skips it and does not install the update.
- **Codex sends a second `turn-ended`** in the middle of its first turn, in each complete run. It has a
  different session ID, probably from the session that names the thread. Prowl holds it back, because the
  detected session is another one, so it does not count as an end of the turn. Only the reply to the hook
  is misleading: it says `binding: current`.

Runs 3 to 5 reduce to the same steps, events and receipts. They differ only in `recorded`: one lead
also ran `prowl agents`, and the extra `turn-ended` of Codex came before or after its first `task read`.
Runs 11 and 12 reduce to the same file.

### The second recording has the decisions

Run 12 replaces run 5. The lead now checks each answer with `task read` and accepts it, so the file has two more
events. All other events, their order, the receipts and the restart are the same.

- **A task can have more than one notice**: one for each answer, and one for the decision. The runner and the Swift
  harness check each notice in the order of the store.
- **The workers do not read the notice of the decision.** It is silent, so it wakes nobody. A scenario can now leave
  a silent notice unread, and the runner checks that its pointer was never typed.
- **The replay does not need an acceptance at the first try.** A return and the second answer also reduce to a
  scenario. The reason becomes a fixed text.
- `adjudicate` stays the hand-written scenario for refused decisions, repeated decisions and moves.

### The first recording replaced the hand-written file

This section compares run 5 with the file that was written by hand.

**The same in both files:** the roles, the two tasks with their notices, the eight events in the same order,
both receipts, two wakes of the lead, and the restart after `completed docs`.

**Different, on purpose:**

- The hand-written lead waited for both receipts, and its workers ran `prowl list` first. The live agents did
  neither. The driver now waits for the receipts. `two-tasks`, `task-and-workflow` and `adjudicate` still have
  a lead that waits, and `delivery-states` still has a worker that runs `prowl list`.
- The live lead ends its turn also after the last notice.
- The names of the script entries come from the actions.

**The same faults are found.** 13 faults were put into a temporary build, one at a time. Each file was played
with each fault, in the Swift harness and with stubs in real panes. Without a fault both files pass.

| Fault | Harness, both files | Panes, both files |
| --- | --- | --- |
| No notice, `--notify` dropped, wrong recipient, no wake, notice before the answer | Caught | Caught |
| Changed body text, no `inbox.delivered`, no `inbox.read`, open tasks not interrupted by a restart | Caught | Caught |
| No summary in the notice, wrong actor of an event, wrong pointer text | Not caught | Caught |
| Notice stored in a second transaction after the answer | Not caught | Not caught |

No fault was found by only one of the files. The last fault shows only when the app stops between two commits,
and a scenario restarts the app after a complete step. The unit test
`noticesCommitWithAnswersAndOnlyCurrentVersionsWake` holds that rule: when the notice cannot be stored, the task
must still be pending.
