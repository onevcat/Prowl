# Acceptance tests with a stub agent

Run `make acceptance` in a macOS window session. The target builds Prowl Debug and runs
`delivery-states`, `message-states`, `two-workers`, `two-tasks`, `task-and-workflow` and `adjudicate`, including a restart after every write.
It needs no model, account, Accessibility permission or installed CLI.
The app opens a window and can take focus.

In CI, `scripts/ci_test_scope.py` selects changes that need acceptance. The first Mac
test slice runs the same script on the Debug app that it built for its tests. Look for
**Run coordination acceptance** in **build (0)** and the **acceptance-logs-…** artifact.
The step runs six full traces and 31 restart variants. CI allows 13 minutes,
about 1.5 times the 494 seconds measured in [#1272](https://github.com/onevcat/Prowl/actions/runs/50887584628/job/157075421692).

Each run creates a private directory in `build/acceptance/`. It contains the executable,
a Git repository, the home directory, app data, socket and logs. Use a short checkout path
so the socket path fits in 103 bytes. The runner signs a private copy of the Debug app
with an ad hoc signature and a unique bundle ID. The signature keeps the entitlements and
the code signing flags of the build. It starts the executable directly and
requests a normal quit by process ID. If the quit fails, the runner kills the process group
of the app and the processes that the app started. The two launches use one preferences domain.
The runner removes the copy, temporary preferences and the Metal cache for this bundle ID
on success, failure, `SIGTERM` or `SIGHUP`. It tries each removal before it reports one error
for all of them. LaunchServices can keep a temporary registration of the app copy.
It checks the exit of the app, its descendants, the
stubs and their background jobs. A restart uses the same data directory. The runner removes
the terminal program override before each launch, so each launch must write it again. It checks
pane IDs again after it opens the repository.

## Read a failure

The first line of the runner gives the log directory. Read `cli.jsonl` for the controller
commands and responses and `app.log` for the app output. Each pane has its own directory.
`input` contains the exact bytes from the terminal, including paste delimiters and Enter.
`commands.jsonl` contains the output from the CLI children. The runner reads only the JSON
responses in it. `hooks.log` contains the output of the hook bridge. A new turn must have
a new `signals.last.at` value. OSC status alone can change before the hook arrives. A queued task must keep the same signal and input bytes. The stub records each task read in
`tasks.jsonl`.
Keep test data free of secrets. CI retains the logs for seven days.

## Replay a scenario

The [scenario README](../../App/Tests/Fixtures/Coordination/README.md) specifies inputs,
actions, event order and expected receipts. The Swift harness loads the same files
during `make test`. The runner expands role names and receipt IDs for each trigger.
The stub reads a bracketed paste as one input and waits for Enter. It runs CLI commands
without a shell. Deadlines catch hangs and never trigger a scripted action.
Each stub starts from a Profile, so the runner also checks that every pane has an agent
record and that a restart makes every record `gone`. The event order of a scenario leaves
out the `agent.*` events ([011](011-a6a-agent-resume.md#pr-1-durable-agent-records)).

`message-states` has its own private app. Swift exercises the message handler and persistent
queue with simulated input readiness and delivery. The real-pane runner checks the bytes
of each paste and Enter, the protected input, and the source of each event.

`adjudicate` checks a submitted answer against HEAD and one untracked file, rejects
a decision by the worker, returns it with a reason, and checks the new pointer.
A stale acceptance fails. Two identical acceptances produce one event. Each quit
variant checks the receipt for its prefix, including the first answer before return.
The lead then gives another task to the worker. After its answer the driver closes
the worker pane. Returning fails without an event. Moving to the backup keeps the
ID, increments the assignment and delivers a new pointer. The lead waits for the
backup's answer. The Swift harness also submits a late answer under the old pane ID.
The scenario has nine writes and nine restart variants.

To run one file against an existing Debug product, set `APP` to its full path and run

```bash
python3 scripts/acceptance/run.py "$APP" --scenario two-workers
```

## Optional local window evidence

Add `--export-window two-workers` to that command to save one PNG per launch of
the full trace in its private `windows/` directory. The runner sets
`PROWL_ACCEPTANCE_WINDOW=1` for that trace only. The default, quit variants and
CI leave it off. CI uploads only `logs/`. Never put images there.

This Debug-only observer checks the acceptance bundle and data directory and
exports only the main window of its own process. It can show AppKit layout
and wording. It cannot prove desktop visibility, occlusion, Metal rendering or
whether a button works. Use a native screenshot and a real interaction for those.
Never infer protocol order or scheduling from an image timestamp.
