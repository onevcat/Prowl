# `prowl mission` (experimental)

Turn on **Enable Missions** in Settings > Advanced and restart Prowl. Only Debug builds also accept
`PROWL_MISSIONS=1`. Any other explicit value disables Missions in Debug, even when the setting
is on. Unset the variable before restarting to use the setting. Release builds ignore it.
With the experiment off each command fails with `MISSIONS_DISABLED`. Turning Missions off does
not close them. The error explains how to turn the experiment back on and
how the person can choose **Close Missions** when the app blocks an archive or deletion. See [103.030](../../103-agent-teams/030-b13a-worktree-guard.md)
and [103.029](../../103-agent-teams/029-b1a-mission-core.md).

## `prowl mission status [<mission>]`

Without an ID it shows each Mission that is not closed, the oldest first. With an ID it shows that Mission in
any state. Any caller can read.

```json
{
  "missions": [
    {
      "id": "…", "name": "…", "state": "running", "created": "2026-12-28T00:00:00.000Z",
      "summary": { "state": "needs_you", "reason": "The lead asks for your approval. Read it in Needs You." },
      "needs_you": [
        { "kind": "approval", "id": "…", "member": "lead", "task": "…", "time": "2026-12-28T00:00:00.000Z" }
      ],
      "worktree": { "id": "/path", "path": "/path/", "root": "/repo/", "branch": "fix-login", "start_commit": "…" },
      "parent": { "kind": "agent", "agent_id": "…", "pane_id": "…", "name": "Coordinator" },
      "seats": [{ "name": "lead", "profile_id": "…" }],
      "members": [
        { "name": "lead", "seat": "lead", "lead": true, "state": "live", "agent_id": "…", "pane_id": "…" }
      ],
      "tasks": [
        { "id": "…", "brief": true, "member": "lead", "state": "completed", "assignment": 1, "submission": 1 }
      ],
      "workflow_panes": [
        { "run_id": "…", "role": "reviewer", "member": "dev-1", "state": "live", "pane_id": "…" }
      ]
    }
  ]
}
```

- `state` is `starting`, `running`, `interrupted`, `completed` or `closed`.
- `summary` is what each surface of the app shows. Its `state` is `needs_you`, `problem`, `running`, `waiting` or
  `completed`. `reason` is one line for a reader: do not parse it, because its words can change. `seen` is present only
  for `completed`, and is `false` until the person saw it. No text of a question is here, because any caller can read
  it. A closed Mission has no `summary`. The rules are in [103.036](../../103-agent-teams/036-mission-summary.md).
- `needs_you` has the open questions and results that only the person can settle, in the app, the oldest first. `kind`
  is `judgment`, `approval`, `return_limit` or `result`. `id` is the question, or the brief of a result. `member` is
  absent when the parent passed the question on, and `task` when the question names none.
- `pause` is present only while automatic delivery is on hold for an open Mission. It does not change `state`.
  `all` is true when the person paused all Missions. `individual` is `person` when the person paused this
  Mission separately, `automatic` when Prowl paused it after repeated wakes without progress, and absent
  otherwise. Both the global and individual pauses can apply. `waiting_reports` counts queued reports to the
  parent agent, not reports that the person can already read and decide. `waiting_inbox` is present when
  other items are queued in member inboxes or notices about the child wait for its parent. It includes
  silent notices but not tasks, read items, past prompts or the reports above. `reason` tells the person how to
  end the pause in Active Agents or the Command Palette. No agent command can end a pause. The text
  output shows this reason once. The summary starts with it and keeps the current description of the work.
- An automatic pause puts one `mission_paused` item in the parent agent's inbox. It wakes that agent
  once unless its own Mission is paused. This notice does not count toward any Mission's wake limit.
  It expires when the pause ends or the child closes. Reopening does not send another notice.
  If the automatic pause still applies, `mission reopen` says so on its first line and returns
  `pause.individual: automatic` in JSON.
- A permission request in a member or workflow pane adds one silent `member_blocked` inbox item
  for the lead. It does not start a turn or count as an automatic wake.
  The lead cannot answer it. When the prompt clears, the notice leaves the unread list. A read by ID
  returns `historical: true`. The lead does not receive a notice about its own pane. A failed turn
  shows a problem in the summary until a new turn starts or the pane closes.
- `worktree.branch` is the branch at the start. `worktree.start_commit` is HEAD before the lead started. For a new
  worktree this is the commit where its branch starts. It is absent when Prowl could not read it, and for a Mission
  from before Prowl recorded it.
- `parent.kind` is `person` or `agent`. Only an agent has `agent_id`, `pane_id` and `name`. See
  [the identity of an agent](#the-identity-of-an-agent).
- `members[].name` is the name in the team, for example `lead`. It is not the `name` that `prowl agents` shows.
- A member is `starting`, `live`, `unconfirmed`, `gone` or `dismissed`. An `unconfirmed` member has an open pane, but
  Prowl has not confirmed its session there, so it gets no task yet. `agent_id` is absent before the first launch, and
  `pane_id` is present only for a `live` or `unconfirmed` member.
- `tasks` has each brief and each task of the Mission, the oldest first. `brief` is true for the work that the
  parent gave to the lead. `member` is absent when the holder is not a member. `submission` and `decision`
  (`accepted`, `cancelled` or `merged`) are absent until they exist. `resuming` is `true` for an `interrupted` task whose member
  starts again now and continues it: do not give this work again. It is absent when the member did not come back.
- Optional `summary.merge_close_reason` explains why a successful result still needs a manual decision
  or why Prowl could not verify a merge. The text form prints it below the summary. A normal wait has no
  extra line. Accepting, returning or replacing the result removes its explanation.
- `progress` has the `time` and the `text` of the last progress report. It is absent before the first one.
- `workflow_panes` has the open panes of the workflow runs that a member started, and `member` is that member. Such a
  pane counts for the limit of 20 live panes until it closes or its agent ends, even after an ordinary run ends.
  A gate closes its own role panes on completion, failure or cancellation.
  It is `starting`, with no `pane_id`, or `live`.

### The identity of an agent

An agent ID says who an agent is and does not change. A pane ID is the target of a command and changes when the agent
resumes in a new pane. Where an output refers to an agent, it has the same three fields:

| Field | Meaning |
| --- | --- |
| `agent_id` | The agent, as in `prowl agents` |
| `pane_id` | The pane where the agent is now. Absent while it has none, or while Prowl has not confirmed it there |
| `name` | The name in `prowl agents`: the Agent Profile. Absent when that Profile no longer exists |

They are in `parent` of `mission status`, `mission start` and `mission resume`, in `coordinator` of `mission resume`,
and in an object next to the older field: `giver_agent` and `holder_agent` of a task, `actor_agent` of a log event and
of `acceptance`, and `sender_agent` of an inbox item. The object is absent for the person and for Prowl.
An agent without a record, and a command from a shell, have only `pane_id`.

The text output of `mission status`, `task read` and `mission log` adds what the line does not have after the parent, the
giver and the actor, always in the order name, agent, pane and with complete IDs. For example
`parent: agent <agent ID> (Coordinator, pane <pane ID>)` and `pane:<pane ID> (Coordinator, agent <agent ID>)`. A member
has `lead: live, agent <agent ID>, pane <pane ID>`.

## `prowl mission timeline [--coordinator <id> | --agent <id>] [--after <sequence>] [--limit <count>]`

The command name is `mission.timeline` and the schema is `prowl.cli.mission.timeline.v1`.
The person can read every history. An agent in its own pane sees only its own histories. After a retry,
the former agent cannot read the request that replaced it.
An unidentified caller, a pane made by an agent or an agent asking for another coordinator gets
`MISSION_NOT_PERMITTED`. Reading a history never marks a message as read.

Without a selector, `data.coordinators` lists histories in order of their first event. Each entry has
`coordinator_id`, the first `sequence` and `time`, the kind of the `last_event` and the last recorded
`agent`, when known. This includes failed starts and removed coordinators. With `--agent`, one matching
history opens directly. Several matches give the same list, filtered to that agent. A manual launch can
fail and the next launch can give the same agent a new coordinator ID.

Each entry includes `request_preview`, the first nonempty line of the latest request, shortened
to 60 characters followed by an ellipsis when longer. A manual coordinator shows “No request was
submitted.” An absent reference shows “The original request is unavailable.” An unreadable file
shows “The text of this event is unavailable.” No earlier request substitutes for a missing one.

With `--coordinator`, or one match by agent ID, the data has this form:

```json
{
  "coordinator_id": "C32B62F2-B308-4CD2-8A1D-E110F89EE9FB",
  "events": [
    {
      "sequence": 7,
      "time": "2027-01-02T10:07:48.906Z",
      "kind": "question.asked",
      "actor": "pane:4A50C0AE-57B1-4846-8443-0888A0B3766B",
      "actor_agent": {
        "agent_id": "1861CF9C-4066-4BCB-AF72-2874AC2CE593",
        "pane_id": "4A50C0AE-57B1-4846-8443-0888A0B3766B",
        "name": "Acceptance"
      },
      "question_id": "1A7D636F-C13B-4F34-B6DE-B981855F8A7B",
      "text": "Which color for the badge?"
    }
  ],
  "next": 7
}
```

Events appear in increasing sequence order. A pane actor has `actor_agent` with the identity recorded at the
event. A person, including a person whose words came through a pane, has no such field. The optional
`agent` on a lifecycle event describes the subject. In both the index and the history, if the event lacks
a name, `agent.name` uses the last name recorded for that agent ID before the event. The pane still
comes from the event itself. Unknown identity fields stay absent.

- A submitted request or retry has its own `text`. A manual coordinator has `no_request`.
- A Mission event has `mission_id` and, when known, `mission_name`. The registration has the first brief
  in `text`. A handover has `direction` (`in` or `out`) and `other_agent`, the identity on the opposite
  side at that event. A failure can have a `reason`.
- A later brief assigned to the lead has its own `dispatch.bound` event with `mission_id`, `task_id`
  and `text`. Binding records the assignment even if delivery later fails. It does not confirm delivery.
  A transition back to running (`mission.started` with `reason: new_task`) does not repeat the text.
  Work given directly in the pane can also restart a Mission. That restart has no written brief and
  omits `missing_brief`. An older transition without a linked binding has `missing_brief`. Unrecorded assignments
  without such a transition cannot be recovered. Text output skips leading blank lines in a body.
  JSON preserves them.
- Each result on the brief has `kind: dispatch.completed`, `task_id`, the one-based `submission` number,
  `outcome` and the summary in `text`. A return (`dispatch.returned`) includes the reason in `text`.
  Acceptance (`dispatch.accepted`) and invalidation (`dispatch.voided`) identify the submission too.
  A cancellation (`dispatch.cancelled`) identifies the task and the actor who cancelled it. It applies
  to the whole brief and has no submission number. Completion, closure and reopening have their own entries.
- Questions and answers have `question_id`. The answer also has `reply_id`. Read each event's `text` on
  the history that owned it at the time, even after a change of parent.
- An unavailable file gives `text_unavailable` instead of `text`. A record that did not retain the request,
  failure reason or brief has `missing_request`, `missing_failure` or `missing_brief`, respectively.

A handover can separate a result from its decision. The history shows each on the side that owned
the Mission when it happened. If the record cannot establish ownership, the first unfiltered page
of the person's index reports the number of such events as `missing_ownership`. These events and their
bodies stay out of the histories. The count is absent when zero.

Both responses include `next` only when another entry follows. Pass it as `--after` with the same selector.
The default is 100 entries and the allowed range is 1 to 5000. A page can end sooner to keep bodies whole.

## `prowl mission log <mission> [--after <sequence>] [--limit <count>]`

Shows the events of the Mission and of its members in order. An event never contains the text of a task or a
message.

```json
{
  "id": "…",
  "events": [
    { "sequence": 12, "time": "2026-12-28T00:00:00.000Z", "actor": "app", "kind": "member.started", "member": "lead" },
    {
      "sequence": 15, "time": "2026-12-28T00:01:00.000Z", "actor": "pane:…", "kind": "task.read", "member": "lead",
      "task": "…", "actor_agent": { "agent_id": "…", "pane_id": "…", "name": "Developer" }
    }
  ],
  "next": 15
}
```

`member` is absent for an event of the Mission, and for the `member.start_failed` of a new member, which the
failure removes. An event of a task has `task` and the holder in `member`. `task.delivered` and `task.read` occur
once for each assignment. The sequence numbers are those of `prowl events export`, so they have gaps. `--limit`
is from 1 to 5000 (default 1000). When `next` is present, pass it as `--after`.

`actor_agent` is the agent in `actor`, and `member` is the one that the event is about. Here `pane_id` is the pane at
the event, and not the present one. It is absent for `app`, for a process outside a pane, and for
`person via pane:<pane ID>`, because the person decided. An event has the pane and no agent ID, and a
record has only the last pane of its agent. So `actor_agent` has only `pane_id` for an event from before the agent
resumed in a new pane.

## `prowl mission start --adhoc --seat <seat>=<profile>… [options]`

Starts the lead. The other members start with their first task. If all Missions or the parent Mission are
paused, the command fails with `MISSION_STATE_CONFLICT` before it creates a worktree.

| Option | Meaning |
| --- | --- |
| `--seat <seat>=<profile>` | A seat and the name or ID of its Agent Profile. One to six. `lead` is required. A name uses `a-z`, `0-9` and `-`, and does not end with `-` and a number |
| `--gate <seat>=prowl.review-loop` | Require Review Loop for successful answers from this worker seat. Use once per seat. Requires `--adhoc` and a matching `--seat` other than `lead` |
| `--worktree <worktree>` | The worktree, by ID, path or name. The default is the worktree of the calling pane |
| `--new-worktree <repository>` | Create the worktree first, with `--branch`, `--base` and `--fetch` as in `worktree create` |
| `--brief <file or ->` | The first task of the lead. An agent must give it |
| `--protocol <file or ->` | Instructions of this team, at most 32 KiB. Each member gets the same text |
| `--name <name>` | One line. The default is the name of the worktree |

An unknown workflow has no verdict mapping and is rejected. The gate stays on the seat after a resume
or reopen. In `mission status`, `seats[].gate` names the workflow and `tasks[].gate` shows the current
attempt, state and any request for help. Pending gate notifications to the lead count toward
`pause.waiting_inbox`. See [submit gate attempts](agents-wait.md#submit-gate-attempts).

The parent is the agent of the calling pane, or the person when that pane has no agent. An agent needs a live
record and a native session. When a start fails, nothing of it stays, except a new worktree: its message gives the
path for `--worktree`.

`data` has `mission` (as in `status`), `brief` (the task ID, absent without a brief) and `warnings`
(`[{ "code", "message" }]`). `FOLDER_NOT_TRUSTED` names a Profile whose runtime can stop at its folder trust question
in this worktree, with its seats. The team starts, and the person answers in the pane or trusts the folder before.

## `prowl mission assign <seat or member> [--mission <id>] [--resume | --new] [--prompt <file or ->]`

- The lead gives a task to a seat or a member. The first task of a seat starts its member (`dev-1`). A seat means
  its one live member. With more than one, name the member.
- The parent, or the person, gives the next brief: `prowl mission assign lead --mission <id> --prompt -`. It is
  refused while the last brief has no decision. A closed Mission needs a `prowl mission reopen` first.
- During a pause, a task for a live member stays queued. Do not send it again. A new member or `--new`
  requires the person to end the pause first. `--resume` can restore a session but does not end a pause or
  deliver the digest. A turn already in progress can finish.
- `warnings` includes `MISSION_PAUSED` when a pause holds the task or the recovery digest. A member that
  leaves before delivery keeps the task. Resume the member without a new prompt. Do not cancel its brief.
- If the parent Mission is paused, a brief that its agent gives or returns to a child waits in the queue.
  The agent cannot replace the lead with `--new`. The person can still give the child a brief directly.
  A pause on the child still applies. The parent receives the result in either case.
- `--resume` continues the native session of a member that is gone. `--new` gives a member a new session, and
  closes the pane of a live one first; it is refused while the member works. In both cases the member keeps its
  agent ID, so its open tasks, its questions and its inbox stay. Each open task has the next assignment number.
- `--new` with a seat starts one more member (`dev-2`) and needs `--prompt`. The warning `MEMBER_GONE` names each
  member of the seat that is still gone.
- A seat never means a dismissed member. The name of that member brings it back with `--resume` or `--new`.
- `--prompt` is optional with `--resume` and `--new`. Without it the member must have open work: a task, a question to
  answer, a result to decide, or a submission that the lead can still return. Only the person can
  start the lead with nothing to do.
- The parent and the person use the same options for `lead`. An `interrupted` Mission is `running` again when its
  lead has a pane.
- When the person gives the Mission to a new parent while the lead starts, a brief is refused with
  `MISSION_STATE_CONFLICT`. With `--new` the lead does not start. With `--resume` it can run already, without the brief.
- `--resume` fails with the codes of [`agents resume`](agents.md) and waits for 30 seconds. The pane can wait at a
  prompt after that: the same command waits again, and `--new` replaces the pane. No new task is given then.

```json
{
  "mission": "…", "member": "dev-1", "started": true, "target": { "worktree": {}, "tab": {}, "pane": {} },
  "task": "…", "assignment": 1, "status": "delivered", "continued": [], "warnings": []
}
```

`started` is true for a new member. `session` is `resumed` or `new` when the command gave a session to an existing
member, and absent otherwise. `task`, `assignment` and `status` are absent without `--prompt`. `continued` has the open
tasks that moved to the session. `TASKS_NOT_MOVED` is a warning: the session runs, and the giver must move or cancel
the tasks that it names.

`status` and `queue_reason` are those of `agents dispatch`. The task then uses `prowl task`: the member sends its
result with `done` or `fail`, and the giver decides with `accept` or `return`.

To give a task to a different member, the lead uses `prowl task move <id> --assignment <n> --to <seat or member>`. A seat
means its one live member that does not hold the task and whose session is confirmed. A move starts no member. A name that is also a pane handle, such
as `p1`, means the pane.

## `prowl mission dismiss <member> [--force]`

The lead ends the work of a member. Its pane closes with no undo, and its place is free. It is refused with
`MISSION_OPEN_WORK` while the member has open work, and `error.details.open_work` lists it:

```json
{ "open_work": [{ "kind": "task", "id": "…", "assignment": 1 }, { "kind": "question", "member": "dev-1", "id": "…" }, { "kind": "working", "member": "dev-1" }] }
```

- A `task` is one that the member holds, or the brief of a Mission that it started and must decide.
- `working` is a turn that did not end, also when the member waits for a permission, or a resume that is not complete.
  `background` is a background job of the member.
- A submission that waits for the lead does not stop the command. A return of it then changes nothing
  (`TASK_HOLDER_GONE`): bring the member back, move the task, or cancel it. When the member has a session again, a
  return goes to its new pane.
- `--force` cancels the tasks that the member holds, ends the questions to it with `no_answer`, and closes the pane also
  in the middle of a turn. It does not decide for the member: the warning `TASK_WITHOUT_GIVER` names each open brief that
  it gave.
- The questions that the member asked are withdrawn.
- The lead cannot be dismissed.

```json
{ "mission": "…", "member": "dev-1", "cancelled": [], "unanswered": [], "replayed": false, "warnings": [] }
```

`cancelled` has task IDs and `unanswered` has question IDs. `replayed` is true when the member was dismissed before.

## `prowl mission report --kind result --summary <file or -> [--failed] [--force] [--task <id> --assignment <n>]`

The lead sends the result of its brief to the parent. Without `--task` it answers the open brief. When the person
typed the work and there is no brief, the command opens one with no text and submits it. The same result again
returns the first receipt with `replayed: true`.

`data` has `mission`, `kind`, `task`, `assignment`, `submission`, `outcome` and `replayed`. The parent decides
with `prowl task accept` or `prowl task return`. `task done`, `task fail` and `task move` refuse a brief with
`TASK_IS_BRIEF`.

<a id="the-decision-of-the-person"></a>
**The decision of the person.** `person_decides` is true when the person gave the brief and the result has no decision.
It is absent otherwise. The person can decide in the app or with a message in the pane of the lead. After such a
message the lead runs `prowl task accept` or `prowl task return` with `--from-person`. It returns the result before it
sends a new one: until then a different result gives `DISPATCH_ALREADY_COMPLETED`, and the error has the command.
Prowl refuses the flag with `MISSION_NOT_PERMITTED` when:

- the caller is not the lead that holds the brief, in its own pane;
- an agent gave the brief;
- the present turn has no text that the person typed, or that text is older than the result.

A person who runs the command in a shell decides as usual, and the flag changes nothing there. Without the flag the lead
gets `DISPATCH_SOURCE_MISMATCH`. The events of the decision have the actor `person via pane:<pane ID>`.

**Open work.** Prowl refuses the report with `MISSION_OPEN_WORK` while the Mission has open work.
`error.details.open_work` lists it:

| `kind` | Meaning | Other fields |
| --- | --- | --- |
| `task` | A task that a member gave has no decision | `id`, `assignment`, `submission` when it has a result |
| `question` | A member did not answer a question of a different member | `id`, `member` that must answer |
| `unread` | A member did not read an item that needs an action | `id`, `member` |
| `working` | A member other than the lead is in a turn | `member` |
| `background` | A member, also the lead, has a background job | `member` |

- A `question` ends when its receiver answers it, or when its sender withdraws it with `prowl message --withdraw`. It
  stays open work when one or both of them are gone.
- When the list has only `working`, the command waits. It continues when the turns end, and is refused after 10
  seconds.
- `--force` sends the report. `data.open_work` and the facts of the submission then have the list.
- `prowl task accept` of the result makes the same check at that moment and has no `--force`.
- A new task after the report makes the report void when it reaches the member. The brief is open again with a new
  assignment number, so an accept of the old report fails with `TASK_STALE_ASSIGNMENT`. A parent agent gets one
  inbox item of the kind `result_void`, which does not wake it. An open question about one more return of the brief
  is withdrawn.

**The commits of the result.** The submission notice of a parent agent, and the facts of the brief in
[`prowl task read`](agents-wait.md), name the committed work of the Mission. The rules are in
[103.051](../../103-agent-teams/051-commits-of-a-result.md).

## `prowl mission report --kind question|progress --text <file or -> [--task <id>] [--approval]`

The lead reports to the parent of the Mission. The caller is the lead, so the command names no Mission. The text
has the limits of `prowl message`. **A coordinator** can use only `question`: see below.

- `progress` is information and wakes nobody.
- `question` goes to the parent: an agent or the person. `--approval` sends it to the person from each depth.
  `--task` names a task that the lead holds or gave. Without it, Prowl uses the only open task that the lead
  holds, if there is exactly one. The reply wakes the lead.

```json
{ "mission": "…", "kind": "question", "question": { "id": "…", "state": "open" } }
```

`question` is absent for `progress`. In the inbox of a parent agent the item has `mission`. Its `kind` is
`progress`, or `question` with a `question_kind` of `judgment`, `approval` or `return_limit` (the third
[return](agents-wait.md) of a task).

`person_answers_in` is there only when the question goes to the person. It is `app` for an approval, and `pane` when the
person can also answer with a message in the pane of the agent that asked.

**The question of a coordinator** goes to the person. A coordinator is an agent from New Mission, or an agent that
started a Mission and is in none itself. The question is in no Mission: it holds none, it is no open work, and `mission`
is absent from the data. `--task` can name only a task that is in no Mission. The person answers in Needs You or in the
pane of the coordinator. The row of the coordinator in the sidebar has the question too. A coordinator that the person
started by hand has a row only while a Mission of it is open.

When the agent is gone, the question stays open and the answer waits in its inbox for a resume. When its pane closed and
no Mission of it is open, Needs You does not show the question until the agent is resumed. The question then has the
event `question.asker_pane_closed`. When the person removes the row, Prowl withdraws the question. If its agent
is resumed later, a new question is refused with `MISSION_CONTEXT_REQUIRED`, because it would have no place in the app.

## `prowl mission reply <question> --text <file or -> [--from-person]`

The parent agent answers a question of the lead. The data is the question receipt of
[`prowl message --reply`](message.md). To pass the question up, use `prowl message --forward <question>`. The
person answers in the app and not with this command.

**The answer of the person.** After the person answered in the pane of the agent that asked, a lead or a coordinator,
that agent sends their exact words with `--from-person`. The question is then `answered`, its event has the actor `person via pane:<pane ID>`, and the
agent gets no line about the answer. The same answer again gives the same receipt. Prowl refuses the flag with
`MISSION_NOT_PERMITTED` when:

- the caller is not the agent that asked, in its own pane;
- the question went to an agent, is an approval, or is about the return limit;
- the question is closed, for example because the person answered it in the app;
- the present turn has no text that the person typed, or that text is older than the question.

## `prowl mission close <id>`

Closes a Mission and its panes. The worktree and its branch stay, and a different Mission can use them. The caller is the agent that started the Mission, or the
person. The lead cannot close its own Mission. A Mission that the person started can be closed only by the person.

`data` has `mission`, `panes` (the IDs of the panes that closed) and `replayed`. `replayed` is `true` when the Mission
was closed before. A child Mission closes on its own, before its parent.

The command changes nothing and fails with `MISSION_OPEN_WORK` while the Mission has open work.
`error.details.open_work` lists all of it, with these kinds:

| `kind` | Meaning | Other fields |
| --- | --- | --- |
| `task` | A task of the Mission has no decision, also the brief | `id`, `assignment`, `submission` when it has a result |
| `question` | A question of a member, or about a task of the Mission, has no answer | `id`, `member` when a member must answer |
| `child` | A child Mission is not closed | `id` |
| `workflow` | A workflow run of a member, or with a pane of the Mission, did not end | `id` |
| `pane` | The close confirmation protects a pane | `id`, `reasons` as in [`worktree archive`](worktree.md), `member` when it is known |

`recent_input` ends 10 seconds after the last input to the pane, and not while an input method composes text there. When
only panes are open, and only for `agent_active` or `recent_input`, the command waits. It continues when that ends, and
is refused after 10 seconds.

A shell pane that a member made belongs to the Mission here. Items that a member did not read and results that the
person did not look at do not prevent the close.

There is no `--force`. The person can close a Mission that has open work in the app. Prowl then cancels its open tasks
and its workflow runs, withdraws its questions, and closes its child Missions too.

When the person closes the Mission of an agent, with this command or in the app, the agent gets one inbox item of the
kind `mission_closed`, which wakes it.

## A new parent

When the parent agent of a Mission is gone, the person can make a different agent the parent in the app. There is no
command for this. The new parent gets one inbox item of the kind `mission_adopted`, which wakes it and names the brief,
the result and the questions that wait. When the new parent is in a Mission itself, the brief is open work of that
Mission too, and the item says so. The former parent gets one item of the kind `mission_reassigned`, which it reads when
it is back. The log of the Mission has the event `mission.adopted`. A command of the former
parent then fails, and the message names the current parent.

## `prowl mission reopen <id>`

Opens a closed Mission again. The caller is the agent that started the Mission, or the person. The lead continues its
native session first, then the members that ran at the close. A member that was gone or dismissed before the close stays so.
The Mission is `running` with no open task: the parent gives a new brief with `prowl mission assign lead`. Its child
Missions stay closed.

The rules are those of a start. The worktree must exist, must be the same one, and no other Mission can use it. All
members that start need a free place, or none starts. When the parent is in a Mission, that Mission must be open, and
the tree must stay inside the depth limit: that Mission can have a new parent since the close. An agent of a member that runs or resumes outside of the Mission since the close must end first. A Mission whose lead never
started cannot open again. Each of these refusals leaves the Mission closed. When the person closes the Mission while
its members start, the command fails with `MISSION_STATE_CONFLICT`, and the Mission is closed.

```json
{
  "mission": "…",
  "members": [
    { "name": "lead", "target": { "worktree": {}, "tab": {}, "pane": {} } },
    { "name": "dev-1", "problem": "…" }
  ],
  "warnings": []
}
```

- Reopening restores sessions, not permission to work. It keeps the individual pause and uses the current global
  switch. While either applies, `pause` has the same fields as in `mission status`. Its `reason` tells the person
  how to continue. A new brief stays queued until both pauses end.
- `members` has the members that the command tried to start, the lead first.
- `target` is absent when the member did not start. It is then gone, and `problem` says why and gives the command for a
  new try. The other members continue.
- With `target` and `problem`, the pane is open and Prowl waits for the session there, for example at a prompt.
- When the lead does not start, no other member starts, and the command fails with the code of
  [`agents resume`](agents.md). The Mission is then `interrupted`: start its lead with `prowl mission assign lead`, or
  close it.
- When the lead starts, but its pane closes or its agent ends before the command is complete, the command fails with
  `MISSION_MEMBER_UNAVAILABLE`, and the Mission is `interrupted`. Members that started already continue, and the message
  names them.
- When the lead gets a newer session before the command is complete, the command fails with `MISSION_STATE_CONFLICT`.
  The Mission and its members stay as they are.

## `prowl mission resume <id>`

Brings back the sessions of a Mission and of the Missions below it after a quit of Prowl. The caller is the person, or
an agent that started this Mission or one above it. An agent that the person started again by hand is not that agent.

When the parent agent of the Mission is gone too, the resume starts above it, up to the first parent that is live or is
the person. A coordinator that is in no Mission continues first, as with `agents resume`. Then each Mission starts
before those below it, and in each Mission the lead starts first.

- The lead comes back, and the members that ran at the quit. A member that was gone before stays gone. In a completed
  Mission, only a member whose own child Mission is not completed comes back.
- All members need a free place, or nothing starts (`MISSION_LIMIT`).
- The command does not end a pause. Each entry in `missions` has the same optional `pause` as in
  `mission status`, with the settings in effect after the starts. A paused team gets no automatic work.
  A replacement session that needs a first line gets only a request to wait. Notices to agents about
  a missing member or a new session wait while either Mission is paused.
- A member whose session cannot continue gets a new one when it has open work. The agents that gave it that work get
  one inbox item of the kind `member_new_session`, which wakes them. Without open work it stays gone.
- You can repeat the command. It does not touch a live member, and it waits in a pane that an earlier resume opened.
- Only one command at a time resumes a Mission. While it runs, a second `resume` that needs a Mission of the same tree
  changes nothing and fails with `MISSION_MEMBER_UNAVAILABLE`, with no `error.details`.

```json
{
  "mission": "…",
  "coordinator": { "agent_id": "…", "name": "Coordinator", "result": "resumed", "pane_id": "…" },
  "missions": [
    {
      "id": "…", "name": "…", "state": "running", "parent": { "kind": "agent", "agent_id": "…", "pane_id": "…", "name": "Coordinator" },
      "members": [
        { "name": "lead", "result": "resumed", "target": {}, "continued": ["…"] },
        { "name": "dev-1", "result": "failed", "continued": [], "problem": "…" }
      ]
    }
  ],
  "warnings": []
}
```

- `coordinator` is absent when the resume does not start at an agent outside of the Missions. When it fails, the
  Missions below it start all the same, and their results wait.
- `missions` has each Mission before those below it. `problem` says why nothing started in one of them: its worktree is
  missing or is a different one, its lead did not start, a different command was starting that lead already, or the Mission
  above it did not start. When the Mission was closed during the command, `problem` says so and `members` is empty, also
  when the Mission is open again.
- `result` is `resumed`, `new_session`, `live` (it ran before), `waiting` (the pane is open and Prowl waits for the
  session there), `gone` (the command did not try) or `failed`. `problem` says why, and gives the next command.
- `continued` has the open tasks that the member took to its session.
- `parent.gone` is `true` when the parent agent has no session. Results and questions wait for it. The person can decide
  on a result with `prowl task accept` or `prowl task return`. `mission status` has the same field.

The command succeeds also when a member did not start, or a different Mission of the tree, so read `result`. It fails
when the named Mission has no lead with a pane at the end, or when a different command started that lead
(`MISSION_MEMBER_UNAVAILABLE`). It also fails when the Mission was closed during the command
(`MISSION_STATE_CONFLICT`). `error.details` then has the object above. A lead that opened its pane and lost it leaves
the Mission `interrupted`. A completed Mission needs a lead only when a Mission below it is not completed.

## `prowl mission card`

Prints the rules and commands of the calling member again. `data` has `mission`, `member` and `text`.

## Errors

| Code | Cause |
| --- | --- |
| `MISSIONS_DISABLED` | The switch is off |
| `MISSION_NOT_FOUND` | No Mission has this ID |
| `INVALID_ARGUMENT` | An option, a text or a combination of options is wrong, an agent starts a team without a brief, the worktree is the folder of the coordinators, or the question is closed |
| `INBOX_NOT_FOUND` | The caller of `reply` did not get this question |
| `MISSION_CONTEXT_REQUIRED` | The calling pane cannot do this: it is outside Prowl, an agent made it, it is not a member, it is not the lead (`report`), it is not an agent (`reply`), or `--mission` is missing |
| `MISSION_NOT_PERMITTED` | The seat of the caller does not permit it, or the caller is not the parent |
| `MISSION_BOUNDARY` | A member of a Mission made the pane that runs `start`, `assign`, `dismiss` or `resume`, its member ended, an agent that is not the lead uses `report`, an agent that is not the parent uses `reply`, or Prowl did not confirm the resumed session there yet |
| `MISSION_PARENT_NOT_DURABLE` | The calling agent has no record or no native session, so it cannot be a parent |
| `MISSION_WORKTREE_IN_USE` | A Mission that is not closed holds the worktree, also when it is completed. Use `--new-worktree`, or close that Mission: its parent with `prowl mission close`, or the person with **Close Missions…** in the context menu of the worktree |
| `MISSION_LIMIT` | The depth, the live members of the Mission (six) or those of the app are at the limit. A member that is gone does not count, and needs a free place to come back |
| `MISSION_SEAT_NOT_FOUND` | The Mission has no such seat or member |
| `MISSION_OPEN_WORK` | The member has open work, so it cannot be dismissed without `--force` |
| `MISSION_MEMBER_UNAVAILABLE` | The member is starting, gone or dismissed, works while `--new` would close its pane, has a pane without its agent, or runs outside of the Mission (`reopen`) |
| `TARGET_NOT_UNIQUE` | The seat has more than one member that fits |
| `AGENT_RESUME_UNSUPPORTED`, `AGENT_RESUME_REFUSED`, `AGENT_RESUME_FAILED` | `--resume` failed, or the lead did not start at a `reopen`, as in `agents resume` |
| `MISSION_BRIEF_OPEN` | The last brief has no decision |
| `MISSION_OPEN_WORK` | The result cannot be sent or accepted, or the Mission cannot close: it has open work |
| `MISSION_STATE_CONFLICT` | The state of the Mission, of its parent Mission or of the member does not permit it, a session would have nothing to do, the worktree was replaced, or a different request used the same ID |
| `MISSION_FAILED` | The store cannot be read, or this is a second instance of Prowl. After `start`, the message says when the Mission started all the same: do not start it again |
