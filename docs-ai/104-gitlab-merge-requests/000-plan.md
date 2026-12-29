# 104 — GitLab Merge Requests: Plan

| | |
| --- | --- |
| **Status** | Implemented |
| **Anchor date** | 2026-12-29 |
| **Primary PRs** | [#1372](https://github.com/onevcat/Prowl/pull/1372) |
| **Related** | [028-pr-status-tracking](../028-pr-status-tracking/000-plan.md), [039-gh-cli-hardening](../039-gh-cli-hardening/000-plan.md), `docs/components/github-pull-requests.md` |

## Background

Prowl shows the pull request of a worktree's branch, its CI state, and actions on it, but only for
GitHub (028 lists other code hosts as a non-goal). A GitLab repository only gets **Open on GitLab**.

## Goals

- Merge request status, CI state, merge readiness, and the existing pull request actions for
  repositories on gitlab.com and self-managed GitLab, also on a host name without "gitlab" in it.
- No change for people who do not use `glab`.

**Non-goals**

- A code-host-neutral rename of the `Github*` types, settings keys, and reducer actions.
- Logs and re-run for a merge request whose source branch is in a fork.
- Account pins, merge trains, child pipelines, and a rate-limit gate for GitLab.

## Design / Approach

- **Transport:** the official `glab` CLI, as `gh` for GitHub. Prowl never handles tokens.
- **Seam:** `GithubCLIClient.routingGitlabHosts` wraps the live client. A call for a GitLab host goes
  to `GitlabCLI`; every other call goes to `gh`. `GitlabCLI` returns the existing `GithubPullRequest`
  and `GithubWorkflowRun` values, so the coordinator, reducers, and views stay the same.
- **Which hosts are GitLab:** the hosts for which `glab auth status --all` reports a token, kept in
  `GitlabHosts`. Without `glab` the set is empty and GitLab remotes are ignored, as before.
- **Remote identity:** `owner` is the full namespace (`group/subgroup`), `repo` the last component.
- **Queries:** one GraphQL query per project, at most 4 at a time. GitLab limits the complexity of a
  query (200 without sign-in, 250 with), so projects cannot share one query as on GitHub.
- **CI:** the pipeline status counts as one check. The selected worktree lists the jobs.

## Alternatives & decisions

- REST instead of GraphQL: needs extra requests per merge request for line counts and pipelines.
- Match "gitlab" in the host name: misses self-managed hosts and would run `glab` for people
  who do not have it.
- Read `glab`'s config file for the hosts: it holds tokens, and its location varies.

## Amendments

- 2026-12-29 (review of #1372): GitHub availability no longer waits for `glab auth status`, which
  contacts every host. With `gh` present, the hosts load afterwards, and `gitlabHostsFound` then
  refreshes the repositories that had no known host. The minimum `glab` is 1.122.0, the first release with
  `auth status --output json`; Settings tells a missing, outdated, and signed-out `glab` apart.
