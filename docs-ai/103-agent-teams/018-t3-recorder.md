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
