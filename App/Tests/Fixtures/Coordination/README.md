# Coordination scenarios

Each JSON file is a protocol trace. Its name is the scenario name. Both
`CoordinationMachineTests` and `scripts/acceptance/run.py` read these files.
Keep text short, deterministic and free of personal data. Use role names instead
of IDs. Do not put dates, paths, delays or credentials in a scenario.

- `delivery-states` covers the terminal states and caller checks introduced in T1.
- `two-workers` is hand-written. The lead dispatches twice, the second worker
  finishes first, and the lead waits in issue order. T3 will replace this file
  with a reduced recording. Automatic wake-up belongs to A5a.

## Format, version 1

| Field | Meaning |
| --- | --- |
| `roles` | Pane names in launch order. The last one has focus. The reserved role `driver` runs outside all panes. |
| `scripts` | A map from role to input line to ordered actions. A delivery triggers its worker's `[Prowl] <prompt>` line. |
| `steps` | Ordered pairs of role and input line. Each line releases one turn. The runner waits for the preceding effect before sending the next line. |
| `events` | Ordered pairs of event kind and worker. Each worker has one dispatch in version 1. |
| `receipts` | Final successful summary for each worker, compared by dispatch ID and issuing pane. |

A trigger can write at most one event. A worker receiving a dispatch must first
report `working`. Its later `submit` input lets the runner quit before completion,
even when the worker is very fast. The harness substitutes a fake delivery for
the paste. The stub runs the bundled CLI as a child process for each command.

| Action | Effect |
| --- | --- |
| `["dispatch", "one", "inspect tests"]` | Send the prompt to one idle pane and remember its new ID. |
| `["list"]` | Read the caller identity from the process tree in the stub run. |
| `["complete", "Tests checked"]` | Submit a successful receipt from the worker. |
| `["wait", "one"]` | Read that worker's receipt by ID. |
| `["reject", "other", "draft"]` | The driver verifies refusal for a draft or `permission` prompt. |
| `["state", "working"]` | Report working, idle, permission, background, done or error. |
| `["draft", "keep this"]`, `["exit"]` | Fill the composer or leave the pane shell running without a stub. |

## Running scenarios

Every acceptance test that launches the real app must use `private_bundle` from
`scripts/acceptance/run.py`. Keep both launches of each variant inside the same
context. It gives the signed app copy a unique UserDefaults domain and removes
it on exit. `ProwlInstance` and `PROWL_DEBUG_DATA_DIRECTORY` alone leave the
original app's preferences domain in use.

Run `make test` for the in-process harness and `make acceptance` for real panes.
Every full trace also runs once per nonempty event prefix. Restart reads the
same database with no live workers. A completed receipt survives unchanged and
a pending dispatch produces one interruption. Recovery ends that variant.
See the [acceptance manual](../../../../docs-ai/103-agent-teams/acceptance.md).
