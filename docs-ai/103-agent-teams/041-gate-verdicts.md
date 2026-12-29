# 041 — Review Loop verdicts for ad hoc teams

A workflow can change the work after the developer reports success. Review Loop also writes its
summary after the last review. Save the review and the end of the gate separately so a later
commit cannot inherit the verdict on an earlier one.

## Seat configuration

Use `mission start --adhoc … --gate dev=prowl.review-loop`. Each non-lead seat can have one gate.
Reject a missing ad hoc roster, an unknown seat, the lead, a second entry or a workflow without
a verdict mapping. Keep the mapping in the Mission body across resume and reopen. Show it in
`mission status`. A team with no gate keeps the existing submission path.

## Reading a completed run

| Review Loop state.outcome | What goes to the lead |
| --- | --- |
| `clean` | A clean verdict |
| `not clean` | A not clean verdict |
| `needs user decision` | A question for the lead with the submission still open |
| Missing, empty, or any other value | Not clean, coverage not verified, with the observed value |

Require a nonempty `summary` delivery. Otherwise report not clean and unverified coverage, naming
the missing delivery and the observed outcome. Exhausting the rounds with the initial value
`not clean` leaves the review version unknown. Only an executed assignment to `outcome` counts,
including inside a loop. A failed, interrupted, cancelled or refused attempt keeps the reason it
gave no verdict. The first notice shows the verdict, the review summary, then the member report.
A question addressed to the lead does not go directly to Needs You. The lead can return the
task with an answer, report a question to the next level, retry, or accept with a reason.

On completion, failure or cancellation, close the role panes this gate launched, including
those from earlier launches of the same role. A pane now owned by another run stays open.
Keep the member pane, any picked panes and all role panes while the run needs attention.
Closing the gate's panes releases slots and restores space for the member’s next assignment.

When saving the terminal layout, omit splits still owned by an active gate if the tab
also contains a regular pane. Otherwise a restart would restore an empty shell next to
the member. Keep dedicated tabs and their selection. Saving never closes a live pane.

## While the workflow waits

If a gate role reports a failed turn before delivering, show the role and the failure immediately.
Do not send an automatic nudge. A normal end without a delivery keeps the usual grace period.

A workflow waiting for the person keeps the gate running. Write one message to the giver
together with the new workflow state. If this write fails, the gate runner retries while
the live workflow still reports the same status. A resumed or finished run drops the old notice.
Record its ID on the running attempt and retire it when the workflow continues or the gate ends.
Include the cause and, when available, the Retry action in the run panel. Retrying while
the same prompt still blocks the pane keeps the original notice. Clear the prompt first,
then choose Retry. This notice does not wake the giver or count toward an automatic pause.
While paused, count the queued notice or final result once in the lead's inbox, not as a
report to the parent.
A queued gate waiting for a missing member gives the resume command. Task rows include
the workflow, attempt and state. The full evidence stays in the task read.

For a permission prompt on a role pane of an active gate, only the gate notifies the lead.
Use the role pane’s run ID to find the running attempt. A member’s own pane and a role outside
a gate use the member notification in 038. Clear the unread notice when the prompt ends.
If the turn fails before the next working observation, replace the prompt with the failure.
Retrying a failed launch step starts a new reviewer with a fresh delivery token. A message
step retries in the same pane.
The person gets each notice as an item in Needs You with one notification
([032](032-reports-and-needs-you.md#notifications-of-the-person)).
The workflow watchdog may observe a blocked pane later than the terminal detector. The
integration of the two paths must handle either order, including a quick answer.

## Coverage and adjudication

Capture facts before dispatching the next step after an executed outcome assignment, then when
the run ends, and again at adjudication. Each sample uses one Git status call for both the
commit and the file count. A missing or ambiguous branch OID cannot establish coverage.
Only a clean tree can verify a commit. A file can change twice while the count stays the same. If any
snapshot is missing or dirty, the commits differ, or the verdict cannot be read, show unverified
coverage. Only a verified `clean` verdict allows acceptance without a reason. Even on an
unchanged clean tree, accepting `not clean` or `needs user decision` requires a nonblank
reason. Record the actor ID, member name when available, reason and versions so a later
reader can inspect the decision. The CLI and Needs You sample the current version at the same
point. At the return limit, the person can enter an acceptance reason in the same field as the
return instructions. A refusal leaves the question open and explains why a reason is required.

Use the existing schema 10. Stage the review sample in a file referenced by the running attempt.
Replace the reference atomically when saving the verdict, summary and end facts. Keep decision
details in the versioned task record. Recheck the submission and attempt after asynchronous reads.
A retry gets its own evidence. Reading an old gate question after a decision returns the
historical report without instructions to adjudicate again.

## Verification

Exercise a resumed team, both clean and dirty trees, changes to one dirty file without changing
the count, two different clean commits before and after summary, a lead question, retry and
acceptance with a recorded reason. Verify the full return and acceptance cycle in a private app
with a developer and reviewer.
