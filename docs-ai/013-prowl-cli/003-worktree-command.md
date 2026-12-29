# 013.003 — `prowl worktree`: worktree lifecycle over the CLI

## Context

An orchestrating agent can open tabs and panes with `prowl create`, but only in a worktree
that exists. Until now a new worktree needed a person at the Mac: the menu command, the
creation panel, and a selection change. This entry adds the command group `prowl worktree`.
The first command is `create`. `archive` follows in a separate change, and `list` in a third
one; `remove` and `delete` are not planned here.

```bash
prowl worktree create <repository> [--branch <name>] [--base <ref>] [--fetch] [--json]
```

## Decisions

| Topic | Decision |
| --- | --- |
| Execution | In the background, as `projects add` (docs-ai 099): no alert, no creation panel, no change of the selection, the focus or the front window. The sidebar shows the pending row and its progress as for a creation on the Mac |
| Selection after a failure | A background creation never changed the selection, so its failure compares the selection across the failure handling: a selection that the person made meanwhile is no change, and a selected pending row that the failure removes is one. A creation from the Mac keeps its comparison with the selection from before the creation |
| One creation path | The command starts `createWorktreeInRepository` with `origin: .background(requestID)`. Copy rules, placement, the setup script and the cleanup after a failure are the code that the Mac uses. `createRandomWorktreeInRepository` is not used, because it can open the creation panel |
| Outcome | The reducer keeps a `WorktreeCreationOutcome` in `backgroundWorktreeCreationOutcomes[requestID]` only while the request is in `awaitedBackgroundWorktreeCreationIDs`. The handler sends `backgroundCreationOutcomeConsumed` on each way out, before it answers, so an abandoned request leaves nothing in the state. A failure with a cleanup keeps its outcome only in `creationCleanupFinished`, so the command does not answer while the worktree, its folder or its branch is still on the disk |
| Error codes | The creation effect reports a `WorktreeCreationFailure` case. The handler maps the case to a code. It reads no localized text |
| `<repository>` | A repository id, path or name, or the id, path or name of one of its worktrees. An id or path match wins over a name match. The matches are merged by repository; more than one repository is `TARGET_NOT_UNIQUE`. A remote folder needs `alias:/path`; a bare path matches local folders only. The CLI resolves `.`, `..`, `./x` and `../x`, as `create tab` does |
| Local preference | Not applied. `create tab` lets a local worktree win over a remote one with the same name, because a remote folder could not open a tab then. A remote repository can create a worktree, so the same name in two repositories is ambiguous. The error lists an id for each repository (message and `details.candidates`), so the caller can try again |
| `--branch` | Absent: the `.random` name source. Present: the `.explicit` source with its validation |
| One creation per branch | `worktreeCreationReservations` holds the branch name of each attempt, by pending row, from its start until its cleanup ends (`creationCleanupFinished`). The names that other attempts hold count as branches that exist, so a second request fails with `BRANCH_ALREADY_EXISTS` before git runs, also after the first caller disconnected. Without it, two attempts for one branch both reach `git worktree add`, and the cleanup of the one that fails removes the worktree of the other. A generated name is held from the moment it is chosen; two creations that generate the same name in the same instant are not covered |
| Retry after a stopped CLI | Documentation only: pass `--branch`, and after a stopped run look for the branch in `prowl list` before a new request. A request that joins a creation in flight for the same branch was not added. It covers only the time before the first creation ends (after that the branch exists and the request fails anyway), it needs a second waiter per outcome, and a request with another `--base` or `--fetch` would get a worktree that it did not ask for |
| Branch after a failure | The cleanup deletes only a branch that the attempt proved that it made. That no branch had the name when the attempt read the branches is no proof: another tool can make one after the read (and on a remote host an SSH round trip lies between the read and git). So the attempt makes the branch first, as its own step: `RepositoryHost.createBranch` runs `git branch <name> <start>`, which refuses a name that exists, with an atomic ref update. Only a success sets `WorktreeCreationBranch.created(name:commit:)`. Then `wt sw --path <destination>` checks out the branch that exists (`wt` stops with "branch exists without worktree" without `--path`, so the path goes also for the default placement). A `GitClientError` from `git branch` is no proof that git made no branch: git can fail after it wrote the ref (it cannot write the upstream config while `.git/config.lock` is held, and exits 1). The validation found no branch with the name, so a branch with the name in the branch list after the failure is of another tool or of this call: it is `BRANCH_ALREADY_EXISTS` with the lines of the git error in `outputTail` and the name as `.unconfirmed` (`details.kept_branch`). A failed read of the branch list is a creation failure with the same `.unconfirmed` branch. Only a list without the name gives a creation failure without a kept branch. Nothing is cleaned up. Any other error (a dropped connection) is `.unconfirmed` too. The cleanup of a `.created` branch (`deleteCreatedBranch`) keeps a protected name (`RepositoryHost.protectedBranchNames`), then keeps a branch that `git worktree list --porcelain` lists as `branch refs/heads/<name>` (`checkedOutBranchRefs`; a failed read keeps it), then runs `git update-ref --no-deref -d refs/heads/<name> <start commit>` (`deleteBranch(named:ifAt:)`): git compares the old value and deletes in one locked update, so a branch that moved stays, also when it moves during the cleanup. A failure of any step keeps the branch. `update-ref` leaves the `branch.<name>` config that `git branch` set, so after a deletion, and only when `refs/heads/<name>` does not exist again (a new branch of another tool owns that config then), `git config --remove-section branch.<name>` removes it; a failure there is logged and does not keep the branch. `deleteLocalBranch` (`git branch -d/-D`) is unchanged for its other callers. A branch that stays is in `WorktreeCreationOutcome.failed(keptBranch:)` and in `details.kept_branch`. No ownership comes from the text of git output. For a local repository, a destination that is a file or a folder that is not empty still fails before git runs (`WorktreePlacementError.destinationNotEmpty`), so it makes no branch. A creation from the Mac has the same flow and cleanup |
| Lists from before a creation | `worktreeCreationGeneration` counts the creations that ended with a worktree, and `lastWorktreeCreationGenerations` keeps the value of the last one in each repository. A load (`repositoriesLoaded` with `readRepositoryIDs` nil, `openRepositoriesFinished`) and a remote poll (`remoteRepositoryRefreshed`) carry the value from their start. When a repository that the result read (not a remote repository that the load kept as it was) had a creation after that value, the result is not applied and changes no state: a full load reads again as a reload (`loadRepositories`), the load of an add reads again as the load of an add, and a poll starts a new poll at once. This replaces the flag `openLoadInvalidatedByCreation`, which a full load during an add cleared (a project removal starts one) |
| `--base` | Absent: `.repositorySetting`. After the fetch and before the creation, each creation asks git for the commit of the final base ref (`rev-parse --verify --quiet <ref>^{commit}`). No commit: `BASE_REF_NOT_FOUND`, and no folder or branch exists. A creation on the Mac makes the same check since the branch step needs the start commit; its failure is an alert. `git branch` gets the base ref by its name, so a remote-tracking branch becomes the upstream, as with `git worktree add -b` before; the cleanup compares with the commit of the check. A ref that moves between the check and `git branch` makes a branch that the cleanup keeps (the safe side) |
| Ref that starts with `-` | `BASE_REF_NOT_FOUND` before the fetch, and no git command gets it: no branch or tag name starts with `-`, and `wt`, `git fetch` and `git worktree add` read it as an option. `GitClient.commitID` also gives nil for it without git. The first version used `rev-parse --end-of-options`, which Git before 2.30 does not know: `--verify` then exits 1 for each ref, so each background creation on a remote host with such a Git (Ubuntu 20.04 has 2.25) failed with `BASE_REF_NOT_FOUND` |
| Branch from `HEAD` | Without a base ref, the branch starts at `HEAD`, as `wt` started it (`rev-parse HEAD`). The check asks for the commit of `HEAD`, and `git branch` gets that commit. A repository without a commit gives `BASE_REF_NOT_FOUND` and not a failure of git |
| `--fetch` | Forces the fetch. Absent: the global setting `fetchOriginBeforeWorktreeCreation`. The fetch is of the remote that the base ref names (`origin` for `origin/main`); a local base ref has no remote and nothing is fetched. A failed fetch does not stop the creation: the success payload has a `fetch_failed` warning |
| Setup script | The first tab runs it, and `create tab` does not. A success says that the first tab exists, so a `create tab` that follows cannot take its place. The wait has a limit of 10 seconds; after that the command fails with `WORKTREE_CREATE_FAILED` and `details.created`. A success with a warning was the first design; the review replaced it, because a caller that reads only `ok` would then skip the setup script |
| Returned id | One id from the start: `GitClient.listedWorktreeURL(forCreatedPath:)` gives a new local worktree the physical folder that git lists, also when the folder for worktrees is behind a link (`wt` prints the path through the link). The setup-script flag, the terminal state and the answer then use the same id. The reducer also marks the outcome as loaded only when the state has the worktree after a load that answered for its repository (`readRepositoryIDs`; a refresh of another remote repository is no evidence), and the handler waits for that mark for 30 seconds; after that the error says that the worktree exists (`details.created`, with `path` and `name`) |
| Time limits | 30 seconds for the saved project list after launch. None for the creation itself: a copy of many files can take minutes. When the client disconnects, the handler stops and the creation continues |
| Remote Mirror | Not exposed. `MirrorCommandRequest.Command` is a separate type and does not change |

## `worktree archive` (second command)

```bash
prowl worktree archive <worktree> [--force] [--json]
```

An orchestrating agent archives a worktree that it has finished with. `unarchive`,
`remove` and `delete` are not part of this entry.

| Topic | Decision |
| --- | --- |
| Execution | In the background: no alert, no toast, no change of the focus, and an alert that the person looks at stays. The selection moves, by the rule of the app, only when the archived worktree is the selected one |
| One archive path | `archiveWorktreeInBackground` and `archiveWorktreeConfirmed` start the same function (`beginWorktreeArchive`). The script effect, `archiveScriptSucceeded`, `archiveScriptFailed` and `archiveWorktreeApply` are the actions of the app. `backgroundWorktreeArchives[worktreeID]` names the request that owns an archive in flight; only one archive runs for a worktree (`archivingWorktreeIDs`), so the owner tells a background archive from one of the app without a change of those actions |
| `<worktree>` | A worktree id, path or name, with the rules of `create` (id or path before name, `.` and `..`, `alias:/path`, no local preference). The matches are not merged by repository: a name in two worktrees is `TARGET_NOT_UNIQUE` with the candidate ids. A plain folder or a workspace resolves, and is then refused |
| Refusals | One function, `State.worktreeArchiveReadiness`, serves the handler, the reducer, and the archive requests of the app (`requestArchiveWorktree(s)`): `NOT_GIT_REPOSITORY`, `WORKTREE_IS_MAIN`, and `WORKTREE_BUSY` with `details.reason` (`archiving`, `creating`, `deleting`, `repository_removing`). `creating`: `backgroundWorktreeCreationOutcomes` has a `created` outcome for the worktree, so a `worktree create` still waits for its load or its first tab. No refusal has an effect |
| Protected terminal work | The archive closes each terminal of the worktree without a question (`prune` to `closeAllSurfaces`). The handler asks `WorktreeTerminalState.archiveCloseCheck()`, which runs `closeProtectionCandidates` and `TerminalCloseConfirmationPolicy.decision(protectsUnseenResult: false)` for each pane of each tab. Without `--force`, a protected pane refuses the archive with `WORKTREE_PROTECTED` and `details.panes`; no script runs. An agent that is done with a result that nobody saw is not protected: the success has an `unseen_result` warning with the pane ids, also with `--force`. The close confirmation of the app keeps the default, which protects that result, also for a `prowl close` from a person or from a caller that Prowl cannot identify; for a close from an agent, see [contracts/close.md](contracts/close.md). `--force` skips this check and no other check, as `prowl close --force`. The check and the start are in one main-actor step without a suspension. The check runs once: the script time is not checked again, as in the app |
| Archive script | It runs as in the app, without a time limit. A failure archives nothing and closes no terminal: `ARCHIVE_SCRIPT_FAILED` with `details.output_tail` (at most 20 lines) |
| Remote worktree | The app does not run the archive script there. The command archives, shows no toast, and gives an `archive_script_skipped` warning only when the repository has an archive script: without one, nothing was skipped |
| Already archived | Success with an `already_archived` warning, and no script. A retry after a disconnect is safe. The command still waits for the saved list and for the terminals, as below |
| When the command answers | The worktree is in the archived list, the saved archived list has the worktree (`RepositoryPersistenceClient.savedArchivedListContains`), and the terminal state of the worktree is gone. The handler reads both; no record of one request stands for them. The wait after the archive has a limit of 10 seconds; after that the error says that the worktree is archived (`details.archived`) |
| Outcome | `backgroundWorktreeArchiveOutcomes` and `awaitedBackgroundWorktreeArchiveIDs`, as for `create`. The handler consumes the outcome before it answers |
| Cancellation | `CancelID.archiveScript` is cancelled only by `cancelInFlight`, which needs a second script start for the worktree; `archivingWorktreeIDs` blocks that. The paths that drop the worktree from `archivingWorktreeIDs` while a script runs (`worktreeDeleted`, `cleanupWorktreeState`) and a script result for a worktree that is not in the set end the owner with an `interrupted` failure, so a waiter never waits without an end |

## `worktree list` (third command)

```bash
prowl worktree list [<repository>] [--include-archived] [--json]
```

An orchestrating agent needs each worktree of a repository, also one without a pane:
`prowl list` shows only worktrees with a pane. Slice A1c of
[Agent Teams](../103-agent-teams/slices.md).

| Topic | Decision |
| --- | --- |
| Read only | The handler reads `isReady` and `repositories` of the environment and nothing else. It sends no action and changes no state. The environment did not change: the list comes from the same `repositoryReferences(in:)` as the resolution of `create` and `archive` |
| `[<repository>]` | Absent: each loaded repository with `supportsWorktrees`, so plain folders and workspaces are left out. Present: `resolveRepository`, the rules of `create`, with the same `TARGET_NOT_FOUND` text and the same `TARGET_NOT_UNIQUE` candidates; a plain folder or a workspace is `NOT_GIT_REPOSITORY` with the text of `create`. A blank value is `INVALID_ARGUMENT` in the CLI and in the app |
| Archived worktrees | They stay in `repository.worktrees`; the archived set is `State.archivedWorktrees` (`id`, `archivedAt`). `WorktreeReference` has `archivedAt`, and the handler leaves out each reference with a date unless `--include-archived`. Each item has `archived`; only an archived item has `archived_at` (ISO 8601 in UTC, `ISO8601DateFormatter` with its default options, as `agents` and `projects`) |
| Order | `repositoryReferences(in:)` orders the worktrees of each repository: `State.orderedWorktrees(in:)` (main, pinned, then the order of the person), then the archived ones by `archivedAt`, the oldest first (ties by id), then each other loaded worktree. The repositories keep `orderedRepositoryIDs()`. The archive resolution reads the same list, so its candidates are now in the order of the sidebar; their set did not change |
| Pending creations | Not listed. A pending row is in `pendingWorktrees`, not in `repository.worktrees` |
| Startup | `waitForProjectList()`, which `create` and `archive` now share: the poll of `isReady` with the limit of 30 seconds, and the same timeout text |
| Error code | `WORKTREE_LIST_FAILED` is new, for a timeout of the project list or a cancel. The fallback of `.failed` picks the code by command name, so `list` never gets `WORKTREE_CREATE_FAILED` |
| Refresh | No `--refresh`. A refresh that a caller can wait for needs a load generation in the reducer (see Follow-ups). The contract gives the timing of the loads that exist |

## Change

`worktree create`:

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

`worktree archive`:

- Shared: `Command.worktreeArchive` (`worktree.archive`, `prowl.cli.worktree.archive.v1`),
  `WorktreeArchiveInput`, `WorktreeArchiveCommandPayload`, the details
  `WorktreeProtectedDetails`, `WorktreeBusyDetails` and `WorktreeArchivedDetails`, and the
  error codes `WORKTREE_IS_MAIN`, `WORKTREE_BUSY`, `WORKTREE_PROTECTED`,
  `ARCHIVE_SCRIPT_FAILED` and `WORKTREE_ARCHIVE_FAILED`.
- CLI: `WorktreeArchiveCommand`, the text renderer, the response definition in the schema.
- App: `WorktreeArchiveOutcome`, `WorktreeArchiveFailure` and `WorktreeArchiveReadiness`
  in `App/Sources/Domain/WorktreeArchiveOutcome.swift`; `beginWorktreeArchive`,
  `worktreeArchiveReadiness` and `endBackgroundArchive` in
  `RepositoriesFeature+WorktreeLifecycle.swift`; `closeProtectedPanes` on
  `WorktreeTerminalState`; `App/Sources/CLIService/WorktreeCommandHandler+Archive.swift`.

`worktree list`:

- Shared: `Command.worktreeList` (`worktree.list`, `prowl.cli.worktree.list.v1`),
  `WorktreeListInput`, `WorktreeListCommandPayload` and `WorktreeListItem`, and the error
  code `WORKTREE_LIST_FAILED`.
- CLI: `WorktreeListCommand`, `OutputRenderer.renderWorktreeList`, and
  `worktreeListItem`, `worktreeListData` and `worktreeListResponse` in the schema.
- App: `App/Sources/CLIService/WorktreeCommandHandler+List.swift`; `isMain`, `archivedAt`
  and the order of `WorktreeReference` in `repositoryReferences(in:)`.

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
  creation from the Mac behaves as before (since the third review round it also makes the
  check of the base ref); `aCreationFromTheMacSelectsTheRowAndShowsAnAlert` and the
  existing `RepositoriesFeatureTests` hold that.
- A background creation sends `delegate(.selectedWorktreeChanged)` only when the selection
  did change (the person selected the pending row). That delegate resets the run-script
  prompt and the custom commands of the selected worktree in `AppFeature`.
- The remote creation script prints the physical path. The local creation resolves the
  path that `wt` prints. The integration test runs in a folder behind the `/var` link, with
  the folder for worktrees behind one more link, and resolves the returned id through
  `resolveCLITabCreationTarget` after another reload.
- A separate commit adds the optional `host` object to the shared `worktree` definition of
  the schema bundle. The app sends it since docs-ai 084 C2, and the definition was closed.
- The second review round added two corrections in a third commit. `--fetch` reads the
  spellings `remotes/origin/main` and `refs/remotes/origin/main` as `origin/main`
  (`GitRemoteMatcher.remoteToFetch`); before, it fetched nothing for them. The
  already-created details carry `id` (when the app has the worktree) and `host` (for a
  remote folder), because a bare path of a remote worktree names a folder of this Mac.
- The review of PR 1252 found six more gaps, which the review-fix commits close: the
  check of the base ref used `rev-parse --end-of-options` (Git 2.30 and later only), a
  failed creation kept the branch that `git worktree add -b` made, a remote poll that
  started before a creation could drop the new worktree, a full load during an add (from a
  project removal) cleared the flag that protected the new worktree, a background failure
  answered before its cleanup ended, and the two creation actions made different checks.
  `worktreeCreationTarget` now makes the checks for both. Each fix has a test that failed
  first, where the test could run against the old code.
- The third review round of PR 1252 showed that the evidence of the branch cleanup was
  not proof. The cleanup deleted the branch of the name when no branch had the name at the
  validation (and, from the second round, at a read just before git). Another tool can
  make the branch after that read: `wt sw` then stops with "branch exists without worktree",
  or with `--path` checks out the branch of that tool, and the cleanup deleted the branch of
  that tool. The rule now: delete only a branch that the request proved that it made;
  when the result is unknown, keep the branch and name it in `details.kept_branch`, and
  the manual says how to check and delete it. The proof is a separate `git branch` before
  `wt` (see "Branch after a failure"); no `wt` change was needed. The read just before git
  is gone. A remote creation costs one more command on the host. Regression tests:
  `aBranchThatAnotherToolMadeAfterTheChecksIsNotDeleted` (reducer) and
  `aBranchThatAnotherToolMakesDuringTheCreationStays` (real Git). They failed against a
  reducer with the old ownership rule.
- The Review Loop of the task found four gaps, which a second commit closes: two requests
  for one branch (the reservations above), the id of a worktree in a folder behind a link
  together with the success without a first tab, a redundant selection delegate after a
  failure, and the missing check of `HEAD`. Each has a regression test that failed first.
  The change of `listedWorktreeURL` also applies to a creation from the Mac: there the
  worktree lost its terminal state and its setup-script flag at the reload, when its folder
  was behind a link.

Verification on 2026-12-20: `make check`, `make build-cli`, `make test-cli-smoke`,
`make test-cli-unit`, `make test-cli-integration`, `make build-app` and the full `make test`
passed. A separate Debug instance (`PROWL_DEBUG_DATA_DIRECTORY` and its own
`PROWL_CLI_SOCKET`) with a temporary repository and a setup script that writes a marker
file ran `worktree create --json`, then `create tab` with the returned id at once: both
succeeded, the marker file existed, the pane of the main worktree kept the focus, and the
`fetch_failed` warning showed for a remote that does not exist. After the review fixes
the same instance check ran with the folder for worktrees behind a link (the id was the
physical folder, and the setup script ran), with two requests for one branch at the same
time (one worktree, one `BRANCH_ALREADY_EXISTS`), and with a repository without a commit
(`BASE_REF_NOT_FOUND` for `HEAD`). A disconnect in the middle of a creation was not tried
on the live app; the reducer and handler tests cover it.

- The fourth review round of PR 1252 found two more gaps. First, the cleanup read the tip
  of the branch, then ran more commands (the branch list, the default branch; SSH calls on
  a remote host), then `git branch -D`: a commit that landed on the branch in that window
  was lost with it. The cleanup now deletes with `git update-ref --no-deref -d <ref> <start
  commit>`, after a check of `git worktree list --porcelain`, and removes the upstream
  config itself. Second, `git branch` can exit non-zero after it wrote the ref; the failure
  was a plain `BRANCH_ALREADY_EXISTS` without the git error and without the branch. Now the
  error carries both, and nothing is deleted. Regression tests:
  `aBranchThatMovesJustBeforeItsDeletionIsKeptAndNamed` (reducer; it failed with the old
  tip read and `-D`) and `aGitBranchThatFailsAfterItWroteTheRefNamesTheBranch` (real Git
  with `.git/config.lock`; it failed with the old error shape), with
  `aBranchThatMovesBeforeItsDeletionKeepsTheNewCommit` (real Git),
  `theCleanupKeepsABranchThatItCannotProveIsFree`,
  `theConfigStaysForABranchWithTheNameThatExistsAgain` and
  `theCleanupOfACreatedBranchRunsOneCommandForEachStep` (remote command shape).

### `worktree archive` (2026-12-20)

Facts from the implementation:

- The body of `archiveWorktreeConfirmed` moved to `beginWorktreeArchive` without a change
  for the app. The background start differs in three places only: it does not close the
  alert, it shows no toast for a remote worktree, and a failed script records an outcome
  in place of the alert. `archiveScriptFailed` has a new optional `exitCode`.
- `archiveWorktreeApply` and its save effect are as they were for the app. The handler
  waits until the saved archived list has the worktree
  (`RepositoryPersistenceClient.savedArchivedListContains`) and until the terminal state of
  the worktree left the terminal manager (`stateIfExists` is nil after `prune`).
- Review round 1 found that an in-memory record ("the outcome is saved", "the worktree is
  in the archived list") stood for effects that end later: a retry after a disconnect, and
  a request for a worktree that another caller archived, answered with a success before
  the save and the close of the terminals. The first version had an `isSaved` field and a
  `backgroundArchiveSaved` action; both are gone. Each success, also `already_archived`,
  now waits on the saved list and on the terminal state.
- A caller that left gets no outcome, and the archive still shows no alert: the owner entry
  of the archive stays until the archive ends.
- `long_running_command` is narrower than its name. The close rule reads
  `surfaceRunningStartedAtById`, which `updateRunningState` sets only from the progress
  report of the pane (OSC 9;4). The live check showed it: a plain `sleep` that ran for 14
  seconds did not refuse the archive, and `prowl close` closed such a pane without a
  question; the same command after a progress report refused the archive. The lead decided
  on 2026-12-20 to keep the rule as it is and to say so in the contract, the manual and
  the skill. Protection of a plain command needs a new signal for `close` and `archive`
  together (for example Ghostty `needsConfirmQuit`), which is separate work.
- Review round 2 (PR #1253):
  - An unseen `done` blocked the archive. `PaneAgentState.displayState` is `done` for an
    idle agent until somebody views the pane in Prowl, and only the view or the focus marks
    it seen; `prowl read` and `prowl agents wait` do not. An orchestrator could never
    archive the worktree of a finished worker without `--force`, and `agents wait` returned
    `done` at once. The archive now protects only `working` and `blocked`, and warns with
    `unseen_result`.
  - An archive while a `worktree create` still waited for its load or its first tab could
    close that tab. The refusal `creating` reads the outcome of the creation, which stays
    until the create command answers. `pendingSetupScriptWorktreeIDs` is not that signal:
    only a tab with a setup script clears it, so it stays for a repository without one.
  - The archive, the unarchive, the delete, and the prune of a load each saved the whole
    archived list in a separate effect, so an older list could land after a newer one and
    drop an archive. Each save now uses `CancelID.archivedWorktreesSave` with
    `cancelInFlight` and runs on the main actor, and checks the cancel before the write.
  - A plain command is still not protected. Ghostty `ghostty_surface_needs_confirm_quit` is
    there, but it follows `confirm-close-surface` (`false` never protects, `always` always
    protects) and the prompt marks of the shell integration: a pane without them (a remote
    shell over SSH) and an agent CLI in the foreground read as busy. It is not a reliable
    signal for a caller without a person, so it is not used.
- Tests: `App/Tests/BackgroundWorktreeArchiveTests.swift` (reducer),
  `App/Tests/CLIWorktreeArchiveHandlerTests.swift` (handler, injected clock),
  `App/Tests/WorktreeArchiveIntegrationTests.swift` (real Git and a real script),
  `App/Tests/TerminalCloseProtectedPanesTests.swift`, the CLI parsing and schema tests, and
  the socket fixtures.

Live check on 2026-12-20, in a separate Debug instance with a temporary repository whose
archive script writes a marker file: `worktree create`, `create tab`, then
`worktree archive` succeeded, the marker file existed, `list` showed no pane of the
worktree, `create tab` with the id failed with `TARGET_NOT_FOUND`, and after a restart of
the instance the same archive answered with `already_archived` and the script did not run
again. A command that reported progress for 14 seconds in a tab that was not selected
refused the archive (`WORKTREE_PROTECTED` with the pane and `long_running_command`), kept
running, and closed with `--force`. A script that returned 3 gave `ARCHIVE_SCRIPT_FAILED`
with `exit_code` and `output_tail`; the worktree and its tab stayed, and the window had no
alert. The main worktree was refused with and without `--force`. A remote worktree, a
disconnect in the middle of a script, and the 10-second limit after the archive were not
tried on the live app; the reducer and handler tests cover them.

Known limits:

- `repository_removing` covers only a removal that still does work (a workspace with its
  files). `confirmRemoveRepository` sets `removingRepositoryIDs` and `repositoryRemoved`
  clears it in the same step, before the saved list and the reload drop the repository.
  In that window an archive from the CLI starts, as `worktree create`, an archive from the
  app, and a creation from the app do. Review round 1 found this. A fix belongs in the
  removal flow (keep the mark until a load that started after the removal drops the root,
  and clear it when the removal fails or the folder is added again); it changes each
  reader of the mark. Decision of the mission lead (2026-12-20): no fix in this entry; it
  is a separate task for the removal flow. A target that leaves the state while the
  archive script runs ends the command with an error, not with a success and not with a
  wait that has no end (test
  `aTargetThatLeftTheStateDuringItsArchiveEndsTheWaitWithAFailure`).
- `worktree archive` and `prowl close` do not protect a command that reports no progress
  (see the `long_running_command` fact above): an archive without `--force` closes a plain
  build, test run or development server. The contract, the manual and the skill tell the
  caller to look at the worktree first.
- A branch that the cleanup keeps (a moved tip, a worktree that still has it checked out,
  a protected name, a failed step of the cleanup, a `git branch` that failed with the name
  in the list after it, or a remote `git branch` whose result is unknown) stays until a
  person or the caller deletes it, and a second try with the same name gets
  `BRANCH_ALREADY_EXISTS`. Manual cleanup is accepted: the failure names the branch. A
  branch that another tool deleted before the cleanup is also named, because
  `update-ref` fails for it.
- `git update-ref -d` does not refuse a branch that a worktree has checked out. The cleanup
  checks `git worktree list --porcelain` just before it, but a checkout that another tool
  starts after that check and before the deletion is not seen: the branch is deleted under
  that worktree. No commit of the branch is lost, because git deletes it only while it is
  at the start commit. The window is one git command (one SSH call on a remote host); this
  risk is accepted.
- A remote destination is not checked before git runs: the folder is on the host. There,
  `git branch` makes the branch and `wt` then refuses the destination; the cleanup deletes
  the branch.
- A path reference matches as text, after the CLI resolved `.` and `..`. An absolute path
  through a link that the app does not store (`/private/tmp/…` for `/tmp/…`) does not
  match. `create tab` has the same limit; use the id, the name, or `.`.
- Remote folders: a reload keeps a loaded remote repository as it is, so the reload after
  a creation is no proof that the host lists the worktree. A poll that started before a
  creation is not applied (see "Lists from before a creation"); before the review of PR
  1252 it could drop the new worktree and close its first tab. The fix was not checked on a
  real SSH host; the reducer test uses the remote scripts through a local lane.
- The text of a failed git command (`fetch_failed`, `WORKTREE_CREATE_FAILED`) is fixed
  English with the output of git. Any other error text (the placement, a remote host) is
  the localized description of the error. No code depends on a text.

### `worktree list` (2026-12-22)

Facts from the implementation:

- `ProwlApp.makeWorktreeHandler` did not change: the `repositories` closure already gave
  each loaded worktree, also the archived ones.
- The schema item is a `oneOf` of two closed objects: `archived` `false` without
  `archived_at`, and `archived` `true` with it. The JSON Schema library of the tests does not
  check `format: date-time`, so the tests do not check the date text.
- Local refresh: `GitWorktreeRegistryMonitor` watches `<git common dir>/worktrees`, and
  `WorktreeInfoWatcherManager` sends `.repositoryWorktreesChanged` after a debounce of 2
  seconds; the reducer answers with `.reloadRepositories`. Remote refresh: the poll of
  `RepositoriesFeature+RemoteRefresh.swift` (10 seconds for the selected repository, 45
  seconds for the others, a backoff up to 300 seconds, paused while the app is inactive).
  A reload does not read a remote repository again. An activation of the app reloads.
- Tests: `App/Tests/CLIWorktreeListHandlerTests.swift` (handler, injected clock, and the
  order from a `RepositoriesFeature.State` with pins, a custom order, archived worktrees
  and a pending row), `App/Tests/WorktreeListIntegrationTests.swift` (real Git: a
  `git worktree add` outside Prowl, then `.repositoryWorktreesChanged`; an archive, then
  the list with and without `--include-archived`), `App/Tests/CLICommandRouterTests.swift`,
  and in the CLI the parsing, schema and socket tests.

## Follow-ups

We found these issues when we tested `worktree create` and `worktree archive` before we
merged PR #1253 (2026-12-21). They do not block the commands. Each one makes a caller try
or look again without need.

- `recent_input` does not tell the caller how long to wait. An agent that runs `prowl send`
  and then `worktree archive` gets `WORKTREE_PROTECTED` with this reason. The rule
  (`TerminalCloseConfirmationPolicy.recentEditingThreshold`) protects a pane for 10 seconds
  after its last edit, and for all the time that it has marked text. The error message, the
  manual and the skill should tell the caller to try again more than 10 seconds after the
  last edit. If the pane has marked text, do not give a fixed wait time.
- An archived worktree keeps its branch and its folder. A later `worktree create` with the
  same branch name fails with `BRANCH_ALREADY_EXISTS`, and the caller cannot see that an
  archived worktree holds the branch. The manual should say this next to the error. A
  `details` field that names the archived worktree is a possible next step.
- The text output of `worktree archive` names a pane by its full UUID (for example in
  `WORKTREE_PROTECTED`), but the text output of `prowl list` shows the short `pN` handle.
  A caller cannot match the two without `--json`. The text output should show the same
  handle as `list`, or both.
- `worktree list` has no `--refresh`. A caller that ran `git worktree add` outside Prowl
  must wait about 3 seconds for a local repository, and for the next poll for a remote
  one. A refresh that the command can wait for needs a load generation in the reducer: a
  number that each load gets at its start and records at its end, so the handler can
  start a load and wait until a load that started after the request has ended. A remote
  repository needs the same for its poll.
