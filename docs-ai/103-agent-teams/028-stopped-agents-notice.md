# A6a follow-up — A notice about agents that stopped at quit

A quit of Prowl ends the agents in its panes. The restored tabs show only a shell, and the Active Agents panel
showed "New agents will appear here". In the release 1 rehearsal, nothing told the person that the agents
were gone or that `prowl agents resume` brings them back.

## Decision

After a launch, a row at the top of the Active Agents panel shows "N agents stopped at quit". A click shows
two commands to copy: `prowl agents --gone` and `prowl agents resume <agent-id>`. onevcat chose the place and
the count on 2026-12-24.

- **The place is the panel.** A person who reopens Prowl looks for the agents there. The status in the
  toolbar was the other option. It shows one item at a time, so the notice and the pull request, workflow or
  remote status would hide each other.
- **An idle agent counts.** It lost its pane and its conversation too. The cost: a person who always quits
  with idle agents sees the row after each launch.
- **Only a notice.** Automatic resume is a topic of release 2.

## Rules

1. The count has the agents that were live when the previous app process ended (a quit or a crash) and that
   `agents resume` accepts by runtime and session. Older gone records and panes that the person closed do not
   count. So the number can be lower than the number of records in `agents --gone`.
2. A resumed agent leaves the count when its new pane hosts it. The row goes away at zero.
3. **×** hides the row until the next launch. Nothing is stored.
4. A second instance has no record store and shows no row.
5. If the panel is hidden, it stays hidden. The toolbar shows a toast one time for the launch.

## Shape

`CoordinationStore` keeps the IDs that it retires at its start (`stoppedAgents`), as it does for interrupted
workflow runs. `AgentRecordBook` filters them, takes an agent out when it resumes, and reports the count.
`TerminalClient.Event.stoppedAgentCountChanged` carries it to `ActiveAgentsFeature`. The rule for the count is
in the record book only, and the place is in `StoppedAgentsNotice` and one line of the panel.

## Limits

- The count does not check the Profile or the worktree of a record. A resume can still be refused for them.
- If the whole sidebar is collapsed, the panel is not visible and there is no toast.

## Update 2026-12-27: resume from the notice

In the release acceptance, onevcat found the two commands to copy a poor way to resume. The popover now shows
the three agents that started last, a button for the complete list, **Resume** for each agent, and
**Resume All**. A person still starts each resume.

- The app calls the same `AgentResumeCommandHandler` as the CLI (`AgentRecordBook.resumeAgent`), so a resume
  from both sides opens one pane. The resumes of Resume All run at the same time, and a prompt in one tab does
  not hold back the others.
- `stoppedAgentsChanged` replaces `stoppedAgentCountChanged` and carries the agents.
- `AgentResumeFailure` maps the refusal or failure to short text for a person. The CLI messages name commands.
- The list has the agents of the last quit only, as the count. `prowl agents --gone` lists all gone records.

## Update 2026-12-30: an agent whose Mission closed

An agent leaves the list when each of its Missions is closed, or when the person removes it as a coordinator: nobody
waits for it. Before, the row said "2 agents stopped at quit" although all their Missions were closed. The agents of a
closed Mission also do not count at the next launch. `prowl agents --gone` still lists them.
