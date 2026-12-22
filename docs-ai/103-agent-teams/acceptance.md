# Acceptance tests with a stub agent

Run `make acceptance` in a macOS window session. The target builds Prowl Debug and runs
`delivery-states`, `message-states`, `inbox-states`, `two-workers`, `two-tasks`, `task-and-workflow`, `adjudicate` and `resume`, including a restart after every write.
It needs no model, account, Accessibility permission or installed CLI.
The app opens a window and can take focus.

In CI, `scripts/ci_test_scope.py` selects changes that need acceptance. The pack has eight full traces
and 51 restart variants. Each of the three Mac test slices runs one part of the pack
(`run.py --shard <index>/3`) on the Debug app that it built for its tests.
Look for **Run coordination acceptance** in **build (0–2)** and the
**acceptance-logs-…-shard<index>** artifacts. A scenario and all of its restart variants stay in one
shard. The number of runs is the weight, so a new scenario joins a shard without a change to the
workflow. CI allows eight minutes for each part.

The **acceptance** job checks that the parts cover the pack. Each part writes the runs that passed
to `build/acceptance/manifest.json`. `scripts/acceptance/shards.py` takes the newest attempt of
each part and compares them with the scenario files. **Re-run failed jobs** therefore repeats only
the failed part. "Shard N did not finish" means that the job **build (N)** has the failure.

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
When the app does not start or quit in time, `sample-<run>-start-<pid>.txt` or
`sample-<run>-quit-<pid>.txt` shows where its threads wait.
When the app quits but a pane process stays, `survivors-<run>.txt` lists each such process and
`sample-<run>-survivor-<pid>.txt` shows where it waits.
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
`resume` closes a worker pane with `prowl close --force`, resumes the worker with
`prowl agents resume`, and moves the role to the new pane. The stub keeps the session of
`--resume <id>` for its hooks. Before a close or an exit, the runner starts
`agents wait --dispatch` on each pending task of the role, and requires
`DISPATCH_INTERRUPTED` with the cause and the agent ID well before the timeout of the wait.

`inbox-states` checks a forged ID, a single reminder at turn end, a blocked batch,
a draft and replay of reads. It stops before insertion (the first queued write), after paste,
after Enter and after each other write. The second private launch locates the same
stub only after its session resumes. This tests persistence and reuse of the original ID.
Product builds cannot reconnect the inbox yet. See [017](017-inbox.md).

`message-states` uses a resumed stub without an inbox to cover inline delivery. Swift exercises the message handler and persistent
queue with simulated input readiness and delivery. The real-pane runner checks the bytes
of each paste and Enter, the protected input, and the source of each event.

`adjudicate` checks a submitted answer against HEAD and one untracked file, rejects
a decision by the worker, returns it with a reason, and checks the new pointer.
A stale acceptance fails. Two identical acceptances produce one event. Each quit
variant checks the receipt for its prefix, including the first answer before return.
The lead then gives another task to the worker. After its answer the driver closes
the worker pane. Returning to the closed pane and moving to the giver both fail without
an event. Moving to the backup keeps the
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
