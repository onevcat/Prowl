# Acceptance tests with a stub agent

Run `make acceptance` in a macOS window session. The target builds Prowl Debug and runs
`delivery-states`, then `message-states` on the same data directory. It needs no model, account, Accessibility permission or installed CLI.
The app opens a window and can take focus.

In CI, `scripts/ci_test_scope.py` selects changes that need acceptance. The first Mac
test slice runs the same script on the Debug app that it built for its tests. Look for
**Run acceptance (delivery-states, message-states)** in **build (0)** and the **acceptance-logs-…** artifact.
The step has a five-minute timeout. `message-states` adds about half a minute.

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
a new `signals.last.at` value. OSC status alone can change before the hook arrives. A refused
dispatch must keep the same signal.
Keep test data free of secrets. CI retains the logs for seven days.

## Write a stub script

The runner copies a script for each pane before it sends a line. See
`scripts/acceptance/delivery-states.json`. Each key matches the first line of one input.
The stub reads a bracketed paste as a unit, echoes it in the composer and waits for Enter.
A dispatch starts with `[Prowl] ` and includes the completion protocol after the first line.
A `prowl message` line is one line, `[Prowl] <sender>: <text>`; the key is the whole line
(`scripts/acceptance/message-states.json`).
A key selects an ordered list of actions. An unknown key or action stops the stub with an error.

| Action | Effect |
| --- | --- |
| `["state", "working"]` or `["state", "idle"]` | Report a root state through OSC 7501. |
| `["state", "permission"]` | Show a prompt, report blocked and send a needs-input hook. |
| `["draft", "keep this"]` | Fill the composer and report idle. The next input appends to the draft. |
| `["state", "background"]` | Start a real child, report it as working and end the root turn. The next state stops the job. |
| `["state", "done"]` or `["state", "error"]` | Report the end state and send a turn-ended hook. |
| `["prowl", "list"]` | Run the bundled CLI with the given arguments and `--json`. No shell interprets them. |
| `["exit"]` | Return to the pane shell. |

Add expectations in `scripts/acceptance/run.py`. Wait for an observable change. A deadline
detects a hang. It must never advance a script. T1 scripts describe one stub at a time.
T2 defines the shared scenario format.
