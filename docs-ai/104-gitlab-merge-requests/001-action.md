# 104 — GitLab Merge Requests: Action

## What was done

- 2026-12-29: implemented as planned, on branch `feat/gitlab-integration`.
- 2026-12-29: changes from the review of #1372; see the amendment in the plan.

## Key files

- `App/Sources/Clients/Github/GitlabCLI.swift` — the `glab` commands, and
  `GithubCLIClient.routingGitlabHosts`, which picks `glab` or `gh` for each call.
- `App/Sources/Clients/Github/GitlabHosts.swift` — the hosts `glab` has a token for, and the parser
  for project paths with nested groups. `CodeHost.from(host:)` and
  `GitClient.parseGithubRemoteInfo` read it.
- `App/Sources/Clients/Github/GitlabMergeRequestResponse.swift` — GraphQL answer and its translation
  to `GithubPullRequest`.
- `App/Tests/GitlabCLITests.swift`

## Facts to keep in mind

- One query with 25 branches and the job list of one branch scored 108 on gitlab.com, where the limit
  without sign-in is 200.
- `glab auth status` exits 1 when one host does not answer, but still prints every host as JSON.
- `glab mr merge` schedules an auto-merge by default; Prowl passes `--auto-merge=false`.
- A pipeline retry and job logs use the target project's path, so they do not reach the pipeline of a
  fork.
- `glab` 1.121.0 answers "Unknown flag: --output" to the host query; 1.122.0 is the first that has it.
  `mr merge --auto-merge` is older (1.31.0).
- `glab auth status --all` asks the hosts one after another, with a timeout of 30 seconds each, and prints
  nothing before the last one. Do not make GitHub work wait for it.
- A `glab` or `gh` that was not found is not looked up again on each refresh. **Settings → GitHub** checks
  `glab` again; the next availability check does so for `gh`.
- `GitlabHosts` is a task-local, so a test binds its own set instead of changing the app's.
- `gitlabHostsFound` runs only for the first hosts. A host added later through Settings gets its merge
  requests with the next refresh, and its **Open on** label with the next repository reload.
