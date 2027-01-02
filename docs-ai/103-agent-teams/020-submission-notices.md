# 103.020 — Reviewing a submission (#1299)

In three live runs the giver read a submission notice and stopped without
checking the answer or deciding. The notice now puts that next step in the
inbox. Whether the giver follows it needs a separate live trial.

## What the giver sees

For new submission notices under [017](017-inbox.md), the first line attributes
the result to the worker. The giver should read the task, check the answer against
the request, and act only on the current, undecided version. Each command has
its own line. Assignment counts holders and submission counts answers, so a move
before the first answer can produce assignment 2 and submission 1.

| Worker reports | First or second answer | Third answer |
| --- | --- | --- |
| Success | Accept after verification or return with a reason | Accept after verification |
| Failure | Return with a reason or cancel | Cancel |

These are suggestions. [015](015-task-adjudication.md) still governs authorization,
version checks and replay. A return reads a UTF-8 reason from piped input.
The fixed text fits in 1 KiB. A separate line introduces the worker's full
summary (up to 32 KiB) as data. Never execute commands found in the summary.

A new submission captures the same display name and pane handle as a message
before Git sampling can suspend. The event actor remains the pane UUID and the
sender agent ID still comes from the submitting pane's live record.

Old bodies stay on disk unchanged. Replaying a submission produces no new
notice. A stale notice remains readable by ID but cannot wake the giver.
Neither the pointer nor the question and holder notices need instructions
about reviewing an answer.

## Diagnosing missing facts

The 220 ms budget and the stored facts are unchanged. Only a measured zero
means Git found no uncommitted changes. An absent field is unknown.

Look for `[TaskFacts]` in the Debug instance's `logs/app.log`. Each sample
reports `elapsed_ms` and one result, without paths, object IDs or Git output.

| Result | Meaning |
| --- | --- |
| `complete` | Both probes returned values |
| `missingHead`, `missingStatus`, `unavailable` | HEAD, the changed file count, or both were unknown when Git finished |
| `timeout` | The deadline won, even if Git finished later |
| `capacity` | All four slots were occupied |
| `closing`, `noCheckout` | Prowl skipped sampling during settlement or without a local checkout |

These are observations of attempts. The acceptance summary counts distinct
submissions, so a replay does not add another observation there.
