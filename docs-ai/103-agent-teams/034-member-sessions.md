# B1c — Member sessions

The pane of a member can close, and its session can be full. The member stays: the lead gives it a session again, and
the parent or the person does this for the lead. The plan has the rules in
[Channels and delivery](000-plan.md#channels-and-delivery), and the [contract](../013-prowl-cli/contracts/mission.md)
has the commands.

| | Part 1 | Part 2 |
| --- | --- | --- |
| Scope | `mission assign --resume` and `--new`, the return of the lead, the notice to the parent, the limit of six | `mission dismiss`, `task move --to <seat or member>` |
| Accepted when | The scenario `member-sessions` passes in the harness and with stub agents, and one live run closes and resumes a member | The scenario also has the steps for a dismissal and a move |

## Shape

- A member is its agent ID. `mission_members.agent_id` never changes, so tasks, questions and the inbox need no move
  between members. Only a pane and a session are new.
- `--resume` is the resume of [A6a](011-a6a-agent-resume.md) with two parts from the Mission
  (`AgentResumeCommandHandler.MemberLaunch`): the check of the worktree and the launch. The waits, the retries and the
  summary for the agent are the same code. `agents resume` still refuses a member, and names the command to use.
- `--new` has no session to wait for. The record becomes live again when the pane opens
  (`AgentRecordBook.restarted`, event `agent.restarted`), with no session ID and with the runtime that the Profile has now.
- `MissionLauncher.launch` stays the only place that opens the pane of a member. `Request.session` says which kind it is.
- The open tasks go to the new session as one line, with the unread items, as after a resume. The task of the command is
  in the first text.

## Decisions

- **A lost task of a member is always `interrupted`.** Outside Missions a task is `gone` when its agent cannot
  resume. A member can always get a new session, so its task waits for it. Agents outside Missions keep their rule.
- **No automatic replacement.** When a runtime has no resume form, or Prowl does not know the session, `--resume` fails and
  names `--new`. A new session has lost its context, and the lead must know this.
- **No idle session.** Without a task in the command, the member must have open work: a task, a result to decide or a
  question. The exception is the person, who can start the lead and type.
- **`--new` does not stop work.** It is refused while the member works: its turn did not end, also when it waits for a
  permission, or it has a background job. `mission dismiss` has the same check, and it is the one of a `result` report
  (`CoordinationStore.memberActivity`). For a member that does not work, `--new` closes the pane without undo, because
  two sessions must not have one identity.
- **The command says what it did.** `started dev-2` and `dev-1 has a new session` are different results of a similar
  command. When a seat gets one more member while another one is gone, a warning tells how to bring that one back.
- **A member that is gone has no place.** The limit of six counts starting and live members, as the limit of 20 does. So
  a return checks both limits again.
- **A member reads its messages before its tasks.** The line after a resume had the tasks first. In three live runs with
  an unread message, the Codex member did the task and did not read the message. With the messages first, it read the
  message first in two runs. An agent that tried to read it in the closed pane, and was refused there, did not try again
  (one run). A refusal that told it to read the item again after the resume changed nothing (one run), so the text stays.
  The item stays unread. When the member is live again, an unread message that wakes it blocks a normal report of the
  lead, which lists the open work. A member that is not live and a silent message are not in that check. Agents outside
  Missions keep the released order until onevcat decides.
- **The worktree is the one of the Mission.** Members change the branch, so a resume compares the folder and its creation
  date, not the branch. An unknown date does not stop an explicit command.
- **A resumed pane is not the member until its session reports.** It has the place and the limits of the member at once.
  Until then no task goes there, because the task would belong to no agent: `mission assign`, `task move` and
  `agents dispatch` refuse the pane (`WorktreeTerminalManager.currentTaskBinding`). Commands from that pane have no authority
  of the member either (`MissionCommandGuard`): the lead assigns, reviews and reports only after the confirmation.
  `mission status` shows such a member as `unconfirmed`.
- **A new session gets its first task before the Mission runs again.** An `interrupted` Mission takes the task and stays
  `interrupted` until the lead has its pane. A launch that fails leaves it so.
- **A dismissal is a state of the member and not its end.** It is in the body of the Mission, so the store keeps its
  version. The member keeps its agent ID and can come back by its name. A seat never means a dismissed member, because the
  lead decided to end its work.
- **A dismissal is refused for open work, and `--force` always works.** Prowl ends the questions, cancels the tasks and
  marks the member in this order. When one step fails, the same command continues. `--force` does not touch a Mission that
  the member started: the person can decide its result, so a warning is sufficient.
- **A submission is a reason for a session.** The lead can return it only to a member that has one, so `--resume` and
  `--new` need no task then. The submission keeps its old pane, and only a return takes the task to the new one. A
  resume that moved it would make the task pending, and the member could change an answer that waits for a decision.
- **`task move` starts no member.** A new member needs a place, a Profile and a folder that is trusted, and each of them can
  fail after the task left its holder. The lead starts the member first.
- **The parent agent hears about its lead one time**, also when the brief is submitted. It hears nothing for a completed
  Mission. The person sees the state in `mission status`. The item "the lead is gone" in Needs You follows after the
  list has its first form (B2).

## Limits

- The Active Agents panel offers Resume for each agent that stopped at the last quit. A member does not resume there
  before B12, which resumes the tree. The panel says which member it is and gives the command: the parent or the person
  resumes the lead, and only the lead resumes its team.
- When the giver uses `--new` for a live member and the launch then fails, the member is gone and keeps its tasks.
