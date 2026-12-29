# `prowl close` Contract

## Status

Current version: `prowl.cli.close.v1`.

`close` is the action-first destructive lifecycle command. Its target spelling
selects the resource to close; it never projects a worktree to a focused tab/pane.

## Input

```bash
prowl close <pane-or-tab> [--force] [--json]
prowl close --pane <pane> [--force] [--json]
prowl close --tab <tab> [--force] [--json]
```

The positional form accepts only a UUID, `pN`, or `tN`. A prefixed handle routes to
that resource type; an unprefixed UUID resolves pane first, then tab. `--pane` and
`--tab` retain typed bare-number handles. A target is mandatory.

Reject `--target`, `--worktree`, bare-number positionals, cross-selector mixing,
and positional-plus-selector mixing with `INVALID_ARGUMENT` before transport.

Prowl protects a pane when an agent there works, waits for an answer, or has a result
that nobody viewed; when a command there has reported progress for 10 seconds or more;
and when it got input in the last 10 seconds. Without `--force`, the caller decides
what a close of such a pane does:

- **The person**, or a caller that Prowl cannot identify: the app shows the same
  confirmation as for its own close, and the command waits for the answer.
- **An agent**: the command never waits, because there can be nobody at the Mac. It
  fails at once with `CLOSE_PROTECTED` and closes nothing. A result that nobody viewed
  does not stop it: the pane closes, and the success has an `unseen_result` warning.
  `worktree archive` has the same rule. A command in a shell pane that an agent made
  also counts as a command of that agent.

`--force` skips the check and must only be used after identifying the target. A tab is
protected when one of its panes is. The old commands `pane close` and `tab close` have
the same rules, with no warning.

## Success

```json
{
  "ok": true,
  "command": "close",
  "schema_version": "prowl.cli.close.v1",
  "data": {
    "resource": "pane",
    "target": { "worktree": { "id": "…" }, "tab": { "id": "…" }, "pane": { "id": "…" } }
  }
}
```

`resource` is `pane` or `tab`; `target` describes the resource immediately before
it was closed. `warnings` is present only for a close from an agent that ended a result
that nobody viewed: `[{ "code": "unseen_result", "message": "…" }]`. The message names
the pane IDs.

## Errors

`INVALID_ARGUMENT`, `TARGET_NOT_FOUND`, `TARGET_NOT_UNIQUE`, `CLOSE_PROTECTED`, and
`CLOSE_FAILED` use the common response envelope in
[`schema-bundle.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).

- `CLOSE_PROTECTED`: only for an agent without `--force`. `details.panes[]` has `id`,
  `tab_id` and `reasons` (`agent_active`, `long_running_command`, `recent_input`), as for
  `WORKTREE_PROTECTED`. Nothing changed.
- `CLOSE_FAILED`: the message says whether the close was cancelled (or the target changed
  before the answer), or Prowl already shows the prompt of a different close.
