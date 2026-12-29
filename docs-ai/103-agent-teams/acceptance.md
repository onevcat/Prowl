# Acceptance tests with a stub agent

Run `make acceptance` in a macOS window session. The target builds Prowl Debug and runs
the full trace of each scenario, and the restarts that the scenario files list.
Add `ACCEPTANCE_ARGS=--all` to quit at every distinct recovery point. Do this when you change what the app does at a quit or at a restart.
It needs no model, account, Accessibility permission or installed CLI.
The app copy stays in the background: macOS never gives it the focus, so you can use the Mac during a run.
Its window is visible on the current desktop, directly behind the window in front. Copies that run at the
same time use the same position. If a copy comes to the front anyway, the run ends with a failure, because
your typing can be in one of its panes. `make acceptance-live` obeys the same rule.

The window of a background copy is never the key window, so a run in the background cannot test what Prowl
does while a person looks at a pane. For example, a result in the selected pane counts as seen, its agent
goes from **Done** to **Idle**, and its notification is muted, only while Prowl is in front. CI therefore runs the pack with
`--foreground`, the way a person uses Prowl, and accepts only **Idle** there. A run in the background accepts
both states, because a short turn can keep the seen state that it had before. Thus a pass in the background
does not prove these paths: the result of CI does. For a local run in front, use `ACCEPTANCE_ARGS=--foreground` on a Mac that nobody uses. A script
that clicks in the app uses `private_bundle(..., background=False)`; `Instance` then permits the activation.

In CI, `scripts/ci_test_scope.py` selects changes that need acceptance. The pack includes each
full trace and its listed restarts. The job **build (0)** packs the Debug app that it tested. When both
**build** jobs pass, four **scenarios** jobs download that app, and each runs one part on its own copy
(`run.py --shard <index>/4`). Look for **Run coordination acceptance** in **scenarios (0–3)** and the
**acceptance-logs-…-shard<index>** artifacts.

The pack does not run on a draft pull request. The **acceptance** check is then skipped, not passed.
Mark the pull request as ready for review to run everything on the current head. A re-run of an old
workflow run keeps the draft state of that run, so it does not start the pack.

A scenario and its restarts stay together. `scripts/acceptance/shards.py` assigns the longest
scenario first, then puts each remaining scenario on the lightest shard. `PR_SECONDS` estimates
the first run and each additional run separately. New scenarios use the default estimate until
there are CI logs. When extending a trace, check the `PASS` times on the Mac runners and update
its estimate if needed. Include the time before the first scenario when checking the eight-minute
limit. Aim for at most seven minutes per shard. The daily run still uses the number of runs.

The **acceptance** job requires all four parts and checks that they cover the pack. Each part writes
the runs that passed to `build/acceptance/manifest.json`. `scripts/acceptance/shards.py` takes the newest attempt of
each part and compares them with the scenario files. **Re-run failed jobs** therefore repeats only
the failed part. "Shard N did not finish" means that the job **scenarios (N)** has the failure.

## Restarts in the real app

`make test` replays each scenario file in process and opens the store again after every write. The app
recovers when it opens the store, not when it quits, so those tests run the same recovery code. A
new write gets this check with no other change. The real app takes 13 to 27 seconds for each
restart, and most of them repeat that check.

1. A restart does not run in the real app by default.
2. To add one, name the point and the reason in `restarts` of the scenario file. The reason must be a
   state that only the real app can show and that no listed restart covers.
3. Extend a scenario before you add one. A new scenario has at most two restarts.
4. Keep the eight-minute limit. Check the estimates and rebalance the four parts before changing
   coverage. Do not remove a restart just to fit the budget.

If recovery work moves to the quit, these rules are no longer safe: add restarts in the real app again.

The **acceptance-daily** workflow runs all distinct recovery points on `main`, each day at 04:07 in Japan. A
Mission scenario stops only at the end of a step, so the events of one step share one run. The log names the
events that this run stands for. The workflow looks for rare failures that need many quits. It continues after
a failed run, does not block a pull request, and can be started by hand. Two shards run at the same time, each
with its own build and a limit of 32 minutes. On CI a run takes 18 to 22 seconds on average. When a shard comes
near the limit, remove restarts first, and then add a shard to the `matrix` list of the workflow.

The **report** job puts the results of all shards together. Its summary shows the total, such as
"78 of 78 runs passed". When a run on `main` fails, the **issue** job opens the issue "Daily acceptance
run failed on main", or adds a comment to the open one. The text lists the failed runs of all shards and each
shard that did not finish. Close the issue only when you know the cause.

Each run creates a private directory in `build/acceptance/`. It contains the executable,
a Git repository, the home directory, app data, socket and logs. Use a short checkout path
so the socket path fits in 103 bytes. The runner signs a private copy of the Debug app
with an ad hoc signature and a unique bundle ID. The signature keeps the entitlements and
the code signing flags of the build. It starts the executable directly and
requests a normal quit by process ID. If the quit fails, the runner kills the process group
of the app and the processes that the app started. The two launches use one preferences domain.
Each launch has 60 seconds to open the socket and answer the first `list`. The socket
can appear before the app starts listening. Only this first request retries a refused
connection. Later connection failures fail the scenario immediately.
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
a draft and replay of reads. The PR pack stops after paste, after Enter and between the two
deliveries of a batch. The daily pack also stops before insertion (the first queued write).
An item that was read before the quit must not
appear in the input of the new pane. The second private launch locates the same
stub only after its session resumes. This tests persistence and reuse of the original ID.
Product builds cannot reconnect the inbox yet. See [017](017-inbox.md).

In `questions` the worker reads and answers an open question. The lead is idle
until the reply pointer arrives. The worker also reads an old pointer after
withdrawal. A task question waits behind a permission prompt. Cancelling the
task removes the question before the worker can take it. Each restart checks
the question rows, inbox headers and event sequence. The default pack runs
the complete trace. A peer forwards a question to the lead, gets a no-answer
notice after one reminder and answers the worker. A late reply is a message.
The paste and Enter boundaries are covered by `inbox-states`.

For daily runs the `coveredBy` map names the representative restart for
each repeated state. Both names must exist and the representative must
itself run. The Swift trace still restarts after all 28 writes. The 13 real
restarts include child creation, reminder delivery, a queued no-answer
notice and a late reply.

In `nudges` four agents end turns while they hold tasks, wait for a decision, for an
answer, for a different worker or for a background job. Each step compares the whole
event log, so a nudge that must not come fails the step. The items of one turn must
arrive in one line. The trace also ends one turn with an error of the runtime. See
[022](022-nudges.md).

`message-states` starts a stub in a plain shell without a Profile, managed hooks or an inbox.
Swift exercises the message handler and persistent queue with simulated input readiness and delivery.
The real-pane runner checks the bytes of each paste and Enter, the protected input, and the
source of each event.

`two-workers` is a reduced recording of a live run. The lead uses `--notify` and ends its
turn. Each answer wakes it with a different pointer. When it reads a notice, the runner checks
the sender, the exact review commands and the worker summary separately. The lead then inspects
and accepts the answer. The notice of that decision is silent: no worker reads it, and the runner
checks that its pointer was never typed. After both decisions the
driver checks the original receipts in dispatch order. See [020](020-submission-notices.md). A
private launch stops after the first answer commits but before the lead receives a paste. The
other worker still has a pending task.

`adjudicate` checks a submitted answer against HEAD and one untracked file, rejects
a decision by the worker, returns it with a reason, and checks the new pointer.
Git sampling has a deadline. Either field may be absent, but every reported value
must match the fixture. Replaying an acceptance must return the same facts.
The log and GitHub job summary count each checked task submission once per run
of the scenario. An answer missing either field counts as unknown. Restarts before
the first inspection contribute nothing. At least one answer across the selected
variants must have both fields, or the job fails. The daily report lists missing
coverage as a failed check. A failure in another scenario leaves the counts from
completed runs in the log and job summary.
A stale acceptance fails. Two identical acceptances produce one decision
and one silent inbox item. The idle worker reads it without receiving a pointer. Each restart
checks the receipt for its prefix.
The lead then gives another task to the worker. After its answer the driver closes
the worker pane. Returning to the closed pane and moving to the giver both fail without
an event. Moving to the backup keeps the
ID, increments the assignment and delivers a new pointer. The lead waits for the
backup's answer. The Swift harness also submits a late answer under the old pane ID.
The scenario has nine writes and two listed restarts: after the return and after the move.

To run one file against an existing Debug product, set `APP` to its full path and run

```bash
python3 scripts/acceptance/run.py "$APP" --scenario two-workers
```

With `--all`, the command also quits at the remaining distinct recovery points of that file.

## Live run

`make acceptance-live` runs `two-workers` with real agents and records it. Start it by hand on a
Mac where Claude Code and Codex are signed in. It refuses to run in CI, and no test starts it.

- **Cost.** It uses the sign-in of the person. The models are fixed in `live.py`: Claude Code with
  `claude-haiku-5-5` for the lead and one worker, Codex with `gpt-6-luna` for the other worker.
  There is no option to change them, and the run checks the command line of each agent process.
  A run takes about 50 seconds and stops after 15 minutes at most.
- **Isolation.** The app is a private copy with its own data, socket and preferences. Before an
  agent starts, a pane must find the CLI and the socket of that copy. After the run, the script
  fails if a process survives or if the data of the installed Prowl changed.
- **What it leaves.** The agents run in the real home folder, because they need its sign-in. Their
  session files stay, and so does one trust record for `~/.cache/prowl-acceptance-live/repo`.
  `report.json` lists the files.
- **Output.** `build/acceptance-live/<time>/` has the raw recording, the screens and the logs.
  It contains prompts and paths. Do not commit it.

Then reduce the recording, and compare it with the scenario in the repository:

```bash
python3 scripts/acceptance/record.py reduce build/acceptance-live/<time>/recording.json /tmp/two-workers.json
python3 scripts/acceptance/record.py compare App/Tests/Fixtures/Coordination/two-workers.json /tmp/two-workers.json
```

An empty report means that the agents did the same. Explain each difference before you replace the file.

## Optional local window evidence

Add `--export-window two-workers` to that command to save one PNG per launch of
the full trace in its private `windows/` directory. The runner sets
`PROWL_ACCEPTANCE_WINDOW=1` for that trace only. The default, restarts and
CI leave it off. CI uploads only `logs/`. Never put images there.

This Debug-only observer checks the acceptance bundle and data directory and
exports only the main window of its own process. It can show AppKit layout
and wording. It cannot prove desktop visibility, occlusion, Metal rendering or
whether a button works. Use a native screenshot and a real interaction for those.
Never infer protocol order or scheduling from an image timestamp.
