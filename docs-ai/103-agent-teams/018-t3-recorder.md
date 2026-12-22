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
the lead must end its turn and be told about the answers. It names no command. Thus the run also tests the
`prowl-cli` skill of the build, which the script copies into the test repository. When a run fails because
an agent did not follow the skill, change the skill or the product, not the prompt.

The order of the answers does not depend on time: the check of the first worker waits for a file, and the
script makes that file after the lead has read the other answer and ended its turn.

### The reducer

The reducer takes the steps from the commands and the events from the store. `run.validate` then derives the
events again from the steps, so the two sources check each other. It fails, and does not guess, when an agent
did something that a scenario cannot show, such as a wait while the task was open.

Each prompt and answer becomes a fixed text. `check_clean` then fails on a path, an ID, a time, or a text
that is in the recording. A worker must still have reported the real last line of its check.

One step is not from an agent: at the end the driver waits for both receipts. The lead can finish without
`agents wait`, and the check of the receipts must not depend on that.

### What the live runs found

| Run | Skill | Result |
| --- | --- | --- |
| 1 | Before | Stopped before an agent started: the pane did not find `prowl`. The script now puts a link in the `PATH` |
| 2 | Before | 36 s. The lead gave both tasks without `--notify`, so the script stopped |
| 3 | Before | 47 s. Pass |
| 4 | After #1294 | 48 s. Pass |
| 5 | After #1294 | 47 s. Pass. This is the recording in the repository |

- **`--notify`** was missing in one of two runs with the old skill, and present in both runs with the new
  example (#1294). The sample is small.
- **The lead never decides.** In all three complete runs it read the notice and used the answer. It did not
  run `task read`, `task accept` or `task return`, also with the example in the skill. Thus the recording has no
  decision, and `adjudicate` stays the hand-written scenario for that. Amendment 020 changes the notice.
- **Codex sends a second `turn-ended`** in the middle of its first turn, in each complete run. It has a
  different session ID, probably from the session that names the thread. Prowl holds it back, because the
  detected session is another one, so it does not count as an end of the turn. Only the reply to the hook
  is misleading: it says `binding: current`.

The three complete runs reduce to the same steps, events and receipts. They differ only in `recorded`: one lead
also ran `prowl agents`, and the extra `turn-ended` of Codex came before or after its first `task read`.

