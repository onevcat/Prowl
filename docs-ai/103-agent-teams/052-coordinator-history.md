# 052 — The history of a coordinator

A coordinator can ask a question before it starts any Mission. A failed launch can leave no Mission at all.
A change of parent can also move an open question. Looking up the current parent therefore cannot tell who
started a Mission or who asked a question.

Keep the event sequence as the order. Save the relation to the coordinator at the time of the event, in
the transaction that records it. Retain the submitted request for each attempt. Leave ordinary terminal text
alone. Only an answer given in the app or explicitly passed on by the agent is a recorded answer.

## Ownership and authorship

A row in `coordinator_events` pairs a coordinator ID with an event sequence. The agent ID on that row
identifies the coordinator's agent at that time. Its detail keeps facts that can change or disappear, such as
the request file, Mission name and failure. The ordered key also allows both sides of an adoption to point
to the same event. A parent can be a member of a team, so only a side that is a coordinator gets a row.

- A form submission and each retry own their request files. Failed attempts remain in the history. A retry
  can bind a different agent to the same coordinator. A question has its own ID and a separate reply ID.
  Use those to find the files, without consuming either item. The event fixes the owner even if a handover
  later changes the sender or recipient in the questions table.
- A manual coordinator starts with its first registration or adoption. Its creation event carries `noRequest`.
  If the first launch fails, the unused live row goes away as before. The association stays, so an agent can have
  more than one coordinator ID. A subsequent registration can also reuse the failed Mission ID.
  A return to running after a restart or a new brief keeps the original launch. Its reason is
  `resume` or `new_task`, respectively.
- The actor belongs to the event itself. A pane can change hands, so preserve the identity with the command
  and its delayed writes. Keep the original actor string. A person answering via a pane remains the actor.
  The raw event export continues to omit bodies and these additional facts.

## Upgrade and rollback

Version 12 adds the relation and the actor snapshot in one transaction before startup recovery. For older
events, link only the last surviving request to its submission. Mark an overwritten request with
`missingRequest` and an unavailable startup failure with `missingFailure`. Version 11 recorded no creation
event for a manual coordinator, so mark its earliest linked event with `noRequest`. For a Mission that
changed hands, verify the two notices that the old adoption transaction queued in order, including their
Mission IDs. Do not infer the original parent from the current parent when the evidence is missing. Do not
infer old pane ownership from a current binding. A forwarded question can move back to its original
sender with a reply that reached a different parent. Keep the sender from the question header and leave
the reply unassigned if a later handover makes its recipient uncertain. The migration handles only references,
so a missing file does not block it.

A version 11 reader rejects a version 12 database. Before trying a newer build, quit Prowl and copy the
complete data directory, including the body files. To return to the previous build, quit the newer build and
open the previous copy with the previous build. Changes made after the copy stay in the newer directory.

## Reading a timeline

A Mission can fail before a task exists. Even when the launch succeeds, a later brief belongs to different
work. Keep an independent copy of the first brief with the registration of a Mission by a coordinator.
Stage its file before committing the event and remove it on rollback. A registration without a recoverable
copy carries `missingBrief` on read. Neither a later task nor another launch with the same ID supplies it.

When the parent assigns a later brief to the lead, save a separate copy of its prompt in the
transaction that binds the task. Link it to `dispatch.bound` for the coordinator at that point.
This event exists both after cancellation and after acceptance. Only the latter needs a transition
back to running. A delivery failure can remove the task and its file without erasing the history.
Exclude the initial launch, work assigned to other members and the placeholder for a conversation
in a pane. Mark a restart for work given directly in the pane with `noBriefText` so the timeline
does not report a missing brief. An older `new_task` transition with no linked binding can indicate missing text, but
cannot establish what the person or coordinator wrote.

Use the event owner for access and the actor snapshot for display. A person can read all histories. A
coordinator in its own pane can read only its own history. Neither a pane that an agent created nor an
unidentified caller speaks for the person. Listing coordinators applies the same restriction. Read the
files directly, without acknowledging inbox items. An unavailable file affects only its event.

Version 12 already stores the submission files of each brief in order. At read time, count the results
on that brief before applying the cursor or filtering by coordinator. Use that submission's body for
the result and its return file for the reason. The registration and each change of parent start a new
period of ownership. Assign the result, decision and closure separately to the owner at each event.
A cancellation belongs to the owner at the time of cancellation. Show the task ID and the actor
without attaching a prior submission, even when the lead has already reported a result.
A handover ends the previous period even if the relation to the next coordinator is missing. Keep
unattributed events out of both histories and report the gap only to the person listing coordinators.
