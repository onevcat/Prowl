# Prowl CLI JSON Schema Bundle

The normative machine-readable Draft 2020-12 bundle is
[`cli-output-schema.json`](../../../CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json).
This document intentionally contains no copied JSON: a Markdown code block cannot
be executed and was the source of the previous schema drift.

## Coverage

The bundle has one versioned success-or-error response schema for every wire command:

| Command | Schema definition |
| --- | --- |
| `open` | `#/$defs/openResponse` |
| `list` | `#/$defs/listResponse` |
| `agents` | `#/$defs/agentsResponse` (`--gone` data is `#/$defs/agentsGoneData`) |
| `agents.read` | `#/$defs/agentsReadResponse` |
| `agents.signal` | `#/$defs/agentsSignalResponse` |
| `agents.dispatch` | `#/$defs/agentsDispatchResponse` (errors may carry `#/$defs/agentsDispatchErrorDetails`) |
| `agents.dispatch-complete` | `#/$defs/agentsDispatchCompleteResponse` |
| `agents.dispatch-abandon` | `#/$defs/agentsDispatchAbandonResponse` |
| `agents.wait` | `#/$defs/agentsWaitResponse` (errors may carry `#/$defs/agentsWaitErrorDetails`) |
| `agents.resume` | `#/$defs/agentsResumeResponse` (errors may carry `#/$defs/agentsResumeErrorDetails`) |
| `mission.status` (experimental) | `#/$defs/missionStatusResponse` |
| `mission.log` (experimental) | `#/$defs/missionLogResponse` |
| `mission.start` (experimental) | `#/$defs/missionStartResponse` |
| `mission.assign` (experimental) | `#/$defs/missionAssignResponse` |
| `mission.dismiss` (experimental) | `#/$defs/missionDismissResponse` |
| `mission.report` (experimental) | `#/$defs/missionReportResponse` |
| `mission.reply` (experimental) | `#/$defs/missionReplyResponse` |
| `mission.card` (experimental) | `#/$defs/missionCardResponse` |
| `mission.close` (experimental) | `#/$defs/missionCloseResponse` |
| `mission.reopen` (experimental) | `#/$defs/missionReopenResponse` |
| `mission.resume` (experimental) | `#/$defs/missionResumeResponse` |
| `message` (experimental) | `#/$defs/messageResponse` |
| `profiles` | `#/$defs/profilesResponse` |
| `profiles.runtimes` | `#/$defs/profilesRuntimesResponse` |
| `profiles.add` | `#/$defs/profilesAddResponse` |
| `profiles.update` | `#/$defs/profilesUpdateResponse` |
| `projects.suggest` | `#/$defs/projectsSuggestResponse` |
| `projects.resolve` | `#/$defs/projectsResolveResponse` |
| `projects.add` | `#/$defs/projectsAddResponse` |
| `folders.list` | `#/$defs/foldersListResponse` |
| `worktree.create` | `#/$defs/worktreeCreateResponse` |
| `worktree.archive` | `#/$defs/worktreeArchiveResponse` |
| `worktree.list` | `#/$defs/worktreeListResponse` |
| `canvas` | `#/$defs/canvasResponse` |
| `skills` (local-only) | `#/$defs/skillsResponse` |
| `workflow` (`list`, `run`, `status`, `done`, `cancel`, `read` over the socket; `validate`/`schema` local-only) | `#/$defs/workflowResponse` |
| `focus` | `#/$defs/focusResponse` |
| `send` | `#/$defs/sendResponse` |
| `key` | `#/$defs/keyResponse` |
| `read` | `#/$defs/readResponse` |
| `create` | `#/$defs/createResponse` |
| `close` | `#/$defs/closeResponse` |
| deprecated `tab` | `#/$defs/tabResponse` |
| deprecated `pane` | `#/$defs/paneResponse` |
| `handoff` | `#/$defs/handoffResponse` |

The bundle root is a `oneOf` across these responses and is valid for any complete
socket response. `skills` never crosses the socket, and neither do `workflow validate` / `workflow schema`;
their responses are produced locally by the CLI on the same envelope and are validated from
real command runs. The workflow *definition* schema (`workflow-definition-schema.json`, printed
by `prowl workflow schema`) sits beside the bundle and is pinned to its Swift copy by a test.

## Executable verification

`CLI/Tests/ProwlCLITests/ProwlCLIIntegrationTests.swift` loads the bundle through the
`ProwlCLIContracts` SwiftPM target and validates every mock socket response that
contains a command payload or error with the Draft 2020-12 `JSONSchema` validator.
Those are raw socket bytes, not decoded model assertions. The same suite runs `prowl skills`
against a temporary `PROWL_SKILLS_DIR`, home, and Git repository with an unavailable socket
and validates its stdout envelopes the same way. `make test-cli-integration` is therefore the
contract verification command.

A public wire command is incomplete until its versioned response definition,
socket fixture, parser/handler test, user manual, and command contract change in the
same review.
