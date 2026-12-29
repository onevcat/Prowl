# 104 — GitLab Merge Requests: Action

## What was done

- 2026-12-29: implemented as planned, on branch `feat/gitlab-integration`.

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
- `GitlabHosts` fills on the first availability check. A label that was detected before that shows
  **Code Host** for a host without "gitlab" in its name until the next repository reload.
