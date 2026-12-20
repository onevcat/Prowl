# 013.003 — `prowl worktree`: worktree lifecycle over the CLI

## Context

An orchestrating agent can open tabs and panes with `prowl create`, but only in a worktree
that exists. Until now a new worktree needed a person at the Mac: the menu command, the
creation panel, and a selection change. This entry adds the command group `prowl worktree`.
The first command is `create`. `archive` follows in a separate change; `remove` and
`delete` are not planned here.

```bash
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch] [--json]
```

## Decisions

| Topic | Decision |
| --- | --- |
| Execution | In the background, as `projects add` (docs-ai 099): no alert, no creation panel, no change of the selection, the focus or the front window. The sidebar shows the pending row and its progress as for a creation on the Mac |
| One creation path | The command starts `createWorktreeInRepository` with `origin: .background(requestID)`. Copy rules, placement, the setup script and the cleanup after a failure are the code that the Mac uses. `createRandomWorktreeInRepository` is not used, because it can open the creation panel |
| Outcome | The reducer keeps a `WorktreeCreationOutcome` in `backgroundWorktreeCreationOutcomes[requestID]` only while the request is in `awaitedBackgroundWorktreeCreationIDs`. The handler sends `backgroundCreationOutcomeConsumed` on each way out, before it answers, so an abandoned request leaves nothing in the state |
| Error codes | The creation effect reports a `WorktreeCreationFailure` case. The handler maps the case to a code. It reads no localized text |
| `<repository>` | A repository id, path or name, or the id, path or name of one of its worktrees. An id or path match wins over a name match. The matches are merged by repository; more than one repository is `TARGET_NOT_UNIQUE`. A remote folder needs `alias:/path`; a bare path matches local folders only. The CLI resolves `.`, `..`, `./x` and `../x`, as `create tab` does |
| Local preference | Not applied. `create tab` lets a local worktree win over a remote one with the same name, because a remote folder could not open a tab then. A remote repository can create a worktree, so the same name in two repositories is ambiguous. The error lists an id for each repository (message and `details.candidates`), so the caller can try again |
| `--branch` | Absent: the `.random` name source. Present: the `.explicit` source with its validation |
| `--base` | Absent: `.repositorySetting`. After the fetch and before the creation, a background creation asks git for the commit of the final base ref (`rev-parse --verify --quiet --end-of-options <ref>^{commit}`). No commit: `BASE_REF_NOT_FOUND`, and no folder or branch exists. A creation on the Mac does not make this check |
| Ref that starts with `-` | `--end-of-options` keeps it a ref in the check. `wt` and `git worktree add` have no such guard, so the creation gets the commit id in its place |
| `--fetch` | Forces the fetch. Absent: the global setting `fetchOriginBeforeWorktreeCreation`. The fetch is of the remote that the base ref names (`origin` for `origin/main`); a local base ref has no remote and nothing is fetched. A failed fetch does not stop the creation: the success payload has a `fetch_failed` warning |
| Setup script | The first tab runs it, and `create tab` does not. The command returns after the first tab exists, so a `create tab` that follows cannot take its place. The wait has a limit of 10 seconds; after that the success payload has an `initial_tab_not_ready` warning |
| Returned id | The id that is valid after the reload that follows the creation. The reducer marks the outcome as loaded when a live load lists the worktree, by id and then by its folder (`isSameDestination`, which resolves links), and keeps the worktree of the load. A repository that failed to load settles nothing. The handler waits for that mark for 30 seconds; after that the error says that the worktree exists (`details.created`, with `path` and `name`) |
| Time limits | 30 seconds for the saved project list after launch. None for the creation itself: a copy of many files can take minutes. When the client disconnects, the handler stops and the creation continues |
| Remote Mirror | Not exposed. `MirrorCommandRequest.Command` is a separate type and does not change |

## Change

- Shared: `Command.worktreeCreate` (`worktree.create`, `prowl.cli.worktree.create.v1`),
  `WorktreeCreateInput`, `WorktreeCreateCommandPayload` (the `worktree` object of `list`,
  `base_ref`, `warnings`), and the error codes `BRANCH_NAME_INVALID`,
  `BRANCH_ALREADY_EXISTS`, `BASE_REF_NOT_FOUND`, `NOT_GIT_REPOSITORY` and
  `WORKTREE_CREATE_FAILED`.
- CLI: `WorktreeCommand` with the leaf `WorktreeCreateCommand`, the text renderer, the
  response definition in `cli-output-schema.json`.
- App: `WorktreeCreationOrigin`, `WorktreeCreationOutcome` and `WorktreeCreationFailure`
  in the repositories reducer; `GitClient.commitID(of:for:)` behind `RepositoryHost`;
  `WorktreeCommandHandler` behind `CLICommandRouter`.
- Contracts: `contracts/worktree.md` (new), and the lists in `schema.md`, `targeting.md`,
  `input.md` and `architecture.md`. Manual: `docs/components/cli.md`,
  `docs/components/repositories-and-worktrees.md`, `skills/prowl-cli/SKILL.md`.

## Result

Implemented 2026-12-20 on `feature/cli-worktree-commands`.

| Layer | Files |
| --- | --- |
| Wire contract | `Shared/Sources/ProwlCLIShared/WorktreeCommandPayload.swift`, `InputModels.swift` (`WorktreeCreateInput`), `CommandEnvelope.swift`, `ErrorCodes.swift` |
| CLI | `CLI/Sources/prowl/Commands/WorktreeCommand.swift`, `CLI/Sources/prowl/Output/OutputRenderer.swift`, `CLI/Sources/ProwlCLIContracts/Resources/cli-output-schema.json` |
| Reducer | `App/Sources/Domain/WorktreeCreationOutcome.swift`, `App/Sources/Features/Repositories/Reducer/RepositoriesFeature+WorktreeCreation.swift` (`WorktreeCreationAttempt`, `rejectWorktreeCreation`, `settleBackgroundWorktreeCreations`) |
| Git | `GitClient.commitID(of:for:)` in `App/Sources/Clients/Git/GitClient.swift`, behind `App/Sources/Clients/Repositories/RepositoryHost.swift` |
| Handler | `App/Sources/CLIService/WorktreeCommandHandler.swift`, wired in `App/Sources/App/ProwlApp.swift` (`makeWorktreeHandler`) |
| Tests | `App/Tests/BackgroundWorktreeCreationTests.swift` (reducer), `App/Tests/CLIWorktreeCommandHandlerTests.swift` (handler, injected clock), `App/Tests/WorktreeCreateIntegrationTests.swift` (real Git and the real reducer), `CLI/Tests/ProwlCLITests/WorktreeCommandParsingTests.swift`, `WorktreeSchemaTests.swift`, and the socket fixtures in `ProwlCLIIntegrationTests.swift` |

Facts from the implementation:

- The seven failure sends of the creation effect now go through
  `WorktreeCreationAttempt.failed`, which carries the origin and the structured failure. A
  creation from the Mac behaves as before; `aCreationFromTheMacIsAsItWas` and the existing
  `RepositoriesFeatureTests` hold that.
- A background creation sends `delegate(.selectedWorktreeChanged)` only when the selection
  did change (the person selected the pending row). That delegate resets the run-script
  prompt and the custom commands of the selected worktree in `AppFeature`.
- The creation and the load spell a local folder in the same way
  (`URL(fileURLWithPath:).standardizedFileURL`), and the remote creation script prints the
  physical path. The integration test runs in a folder behind the `/var` link and resolves
  the returned id through `resolveCLITabCreationTarget` after another reload.
- A separate commit adds the optional `host` object to the shared `worktree` definition of
  the schema bundle. The app sends it since docs-ai 084 C2, and the definition was closed.

Verification on 2026-12-20: `make check`, `make build-cli`, `make test-cli-smoke`,
`make test-cli-unit`, `make test-cli-integration`, `make build-app` and the full `make test`
passed. A separate Debug instance (`PROWL_DEBUG_DATA_DIRECTORY` and its own
`PROWL_CLI_SOCKET`) with a temporary repository and a setup script that writes a marker
file ran `worktree create --json`, then `create tab` with the returned id at once: both
succeeded, the marker file existed, the pane of the main worktree kept the focus, and the
`fetch_failed` warning showed for a remote that does not exist. A disconnect in the
middle of a creation was not tried on the live app; the reducer and handler tests cover it.

Known limits:

- `git worktree add -b` makes the branch before it fails when the destination folder
  exists. The cleanup of the app keeps a branch, so a second try with the same name gets
  `BRANCH_ALREADY_EXISTS`. A creation from the Mac has the same behavior.
- A path reference matches as text, after the CLI resolved `.` and `..`. An absolute path
  through a link that the app does not store (`/private/tmp/…` for `/tmp/…`) does not
  match. `create tab` has the same limit; use the id, the name, or `.`.
- The text of a failed git command (`fetch_failed`, `WORKTREE_CREATE_FAILED`) is fixed
  English with the output of git. Any other error text (the placement, a remote host) is
  the localized description of the error. No code depends on a text.
