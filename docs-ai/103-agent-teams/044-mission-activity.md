# Mission activity before an automatic close

A result can be ready for a decision while its lead finishes a turn. A person can also start a
new conversation with that lead without assigning a task. Neither action has to change the
state of the Mission. `missions.changed`, the seen mark, and the ten-second pane protection
cannot answer whether the person has worked in the pane since the report.

Keep two opaque versions in the body of each team Mission. One changes with work and the
other only with human input. Compare versions for equality, never for order. A check that
spans an asynchronous operation must read the activity version before and after it. To check
for an intervention since a report, compare the human input version with the one saved with
that report. Missing evidence or a pending write is not permission to close.

- Count changes in a member's work, task assignments, and workflow activity. Repeated reports
  of the same state are not new work. A read or a change of selection is not work either.
- Input in a Mission pane includes edits from a mirror. Automated delivery does not count as
  human input. Only the versions and time are stored, not the text. Reading a version ends a
  typing batch so the next edit invalidates that snapshot immediately.
- A change to either version can stop an automatic action. Neither version is evidence that
  the person accepted or returned a result.

## What counts as human input

As in [039](039-mission-reminders.md), Prowl counts input from a phone or an ordinary shell as
interactive. Before `prowl key` or `prowl send` can reach a member pane, the command guard
rejects direct input from a known agent (including a parent or another member) or an unknown
caller. A script in a shell that Prowl treats as the person's shell can therefore delay a close.

Canvas mirrors the keyboard and single keys of a phone from the primary pane. A CLI command
addresses a single pane, so `prowl key` and `prowl send` stay in that pane even when Canvas
broadcasting is active. A message or a shell command from a phone also has one target, so its
text, its Enter and the keys that clear a draft before it stay there. The same rule applies to
Enter after a paste confirmation. The target keeps its
usual input accounting. Other panes keep their drafts and receive no submission.
`TerminalBroadcastTests` covers these cases. Neither activity version proves a decision
[through the lead](042-decision-through-lead.md).

For the direct command boundary, see `MissionCommandGuardTests`:
`eachPathIntoAMemberIsClosedForOtherAgents`, `aMemberReachesItsMissionOnlyWithMessages`, and
`theRouterStopsARefusedCommandBeforeItsHandler`. `MissionSpeakerPolicyTests` covers the parent
in `aParentAndALeadUseReportsAndReplies`.
