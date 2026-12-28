# B2 — Reports and Needs You

The lead of a Mission speaks to the party above it with `prowl mission report`, and that party answers with
`prowl mission reply`. The wire format is in the [contract](../013-prowl-cli/contracts/mission.md).

## Shape

- A report is not a new kind of record. A question is a row of `questions` and an inbox item, as with
  `prowl message --ask`. Thus the nudges, the "no answer" and the withdrawal of B0 apply with no change.
- The header of the item has the Mission and the kind of the question. The database has no new column.
- **The person is a receiver** with the fixed ID `person`. It has no pane and no turn, so Prowl types nothing
  and counts no turn end for it.
- **Needs You is a query**, not a list that Prowl keeps: the open questions whose receiver is the person. An
  item goes away when the question ends, for each reason, and it is there again after a quit.

## Where a question goes

| Kind | From | To |
| --- | --- | --- |
| `judgment` | the lead | the parent of the Mission: an agent, or the person at the root |
| `judgment`, passed on with `message --forward` | a member | its lead |
| | a lead | the parent of its Mission |
| | a coordinator | the person |
| `approval` | the lead, at each depth | the person |

- The tree of Missions gives the next party, not the `serves` links of the tasks. A question then goes up also
  when it names no task. Agents outside Missions, and a coordinator with a question that is not from a lead,
  keep the rule of the tasks.
- An agent that already is in the chain does not get the question again.
- A question to a parent with no live pane is stored. The parent gets it when it starts again.
- With no `--task`, a question names the only open task that the lead holds, because an open question excuses
  the lead from an answer to that task. With two tasks Prowl does not guess.
- When a Mission closes, the open questions of its members are withdrawn.

## Progress

Progress wakes nobody. A parent agent finds it in its inbox; the pointer goes with the next line that wakes the
parent. The person sees the last one in `mission status`. The log has the event and not the text.

## Who can cancel a task

`agents dispatch-abandon` on a task that a member of a Mission holds or gave works only for the agent that gave
the task, from its own pane, and for the person. Outside Missions it stays as it was.

## Limits

- The person answers questions and approvals only in the app. There is no CLI command, because an agent can
  type a command into a shell.
- An agent outside Missions can use a shell pane of the person to accept a result. The
  [boundaries](031-mission-boundaries.md#limits) do not restrict such an agent.
