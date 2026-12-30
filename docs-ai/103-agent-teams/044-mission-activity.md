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
- A version change prevents an automatic action. It does not authorize any action on behalf
  of the person, decide a result, or change the state of a Mission.
