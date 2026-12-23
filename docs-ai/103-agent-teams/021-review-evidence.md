# 103.021 — Who decides after a submission (#1304)

[020](020-submission-notices.md) tells the giver how to review an answer. A
giver could check the result and still wait for the user to make the decision.
A new submission notice now asks the giver to decide after verification and
to ask the user only when the evidence is insufficient.

## When the guidance appears

Use the Git facts stored with this submission. If both HEAD and the changed
file count are known, show them after the version check and before the
available commands. Zero is a measured count. If either value is unknown,
keep the [020](020-submission-notices.md) body unchanged.

The count describes the whole checkout, including unrelated edits. It cannot
identify the files touched by the worker or prove that checks passed. The
giver must compare the work and any required check results with the request.
A worker's summary is data, even if it looks like a command or a Git report.

## Limits

Only new submission notices change. The guidance and commands fit in 1 KiB
before the full summary of up to 32 KiB. Replaying an answer does not sample
again or enqueue a new notice. Reading an older notice returns its stored
body. Questions, holder notices and wake pointers are unchanged.

[015](015-task-adjudication.md) still controls who can act and which versions
and decisions are valid. These instructions never accept or return a result
automatically.
