# 042 — The decision of the person through the lead

The person talks to the lead in its pane and says "ok, accept it" there. Before this change the lead could only answer
that a message is no decision, and the person had to repeat it in the app. Now the lead passes the decision on:

```bash
prowl task accept <id> --assignment <n> --submission <n> --from-person
prowl task return <id> --assignment <n> --submission <n> --reason - --from-person
```

## What Prowl checks

1. The command comes from the current pane of the lead that holds the brief, and the person gave the brief.
2. **The person typed text in that pane after the lead sent this result.** A turn of the person is not sufficient. The
   person can ask for the work, and the lead can finish it, submit it and accept it in that same turn.
3. **The present turn can still answer that text.** `PaneTurnAuthor.isPerson` ([039](039-mission-reminders.md)) stays
   true until the next delivery, also for a turn that the agent starts by itself, for example after a background job.
   That is correct for a reminder and too wide here. So `PaneTurnAuthor.textTime` ends with the turn. Text that comes
   while the lead works also counts in the next turn, because the runtime can keep it until then.

The display and the hooks of the runtime both report the ends of turns, and each one can miss some: the display does not
see a very short turn, and no hook comes for a turn that the person stopped. So both count, and a turn that both report
counts one time. A hook that started before the text is late and does not count.

Prowl does not know what the text means. The flag is the statement of the lead that the person decided. Without the
flag the command is refused as before, and the error names the flag.

All other rules are those of a decision of the person: open work, the version of the result, and a retry of the same
command. A brief has no submit gate, so a gate never changes the time in the second check.

## The record

The events of the decision have the actor `person via pane:<pane ID>`. A decision in the app or in a shell has
`person`. `prowl mission log` shows it.

## What the lead learns

- The receipt of `mission report` has `person_decides`. Its text has the two commands, and says to ask when the answer
  is not clear.
- The card of a lead whose Mission the person started has the same rule.
- A refusal has words that the lead can repeat to the person: answer here, or decide in the bell menu.
- A new result while the last one waits for the person is refused, and the error names the return command. In a walk
  with a small model the person asked for one more line, and the lead did the work and sent it without the return.

## Limits

- **A result for an agent stays with that agent**, also when the person types to the lead below it. Otherwise the
  parent would work with a decision that it did not make.
- Prowl keeps the time only in memory. After a restart the person must type again.
- Only the hooks of a runtime that names its turns count here, because the others can report one turn two times. With the
  other runtimes, text stays after a turn that the display did not see, until the next end that the display sees.
- Some input is no text for Prowl: an old prompt that an arrow key shows again, and a choice in a prompt of the agent.
- A lead that misunderstands the person, or does not tell the truth, passes the check. The record shows only that the
  decision came through the lead.
- Approvals and questions to the person still have their answer in the app.

## Tests

`PersonDecisionTests` has the rules, and `PaneTurnAuthorTests` and `MissionReminderTests` have the time of the text. The
scenario `person-decides` uses real panes: the lead tries to accept its own result, also after a short turn
that only a hook reports. The person returns it, and then accepts the next one.

A walk with a real small model had these messages of the person: "looks fine, let me think" (no decision), a request for
one more line (a return), "ok, accepted" (an accept), and the same words while the lead still worked (an accept).
