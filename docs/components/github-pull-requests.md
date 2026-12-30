# GitHub / Pull Request Integration

> See a worktree's PR status and CI, and act on it — merge, mark-ready, re-run
> failed jobs, copy failure logs — without leaving Prowl.

**Keywords:** github, gitlab, merge request, MR, glab, pull request, PR, CI, checks, merge, mark ready, re-run, failing jobs, code host, gh cli, rate limit

**Related:** [command-palette](command-palette.md) · [repositories-and-worktrees](repositories-and-worktrees.md) · [diff-view](diff-view.md) · [settings](settings.md)

## What it is

For git repositories hosted on GitHub, Prowl fetches the pull request associated
with a worktree's branch and exposes its status and actions. It works through the
**`gh` CLI**, so it uses your existing `gh auth` — Prowl never handles tokens
itself.

If a repository has multiple GitHub remotes, Prowl checks each remote for a PR on
the worktree branch. `origin` is preferred, `upstream` comes next, and other
named remotes are used alphabetically, so fork-based worktrees can show upstream
PRs without changing `origin` or restarting the app. A returned PR's head
repository must match one of the repository's configured GitHub remotes; PRs
from unrelated forks that happen to use the same branch name are ignored.

Prowl also watches the repository's git config while the app is running. When
remote URLs are added, removed, or changed, it refreshes the repository's PR
state and code-host label automatically; if the repository no longer has a
GitHub remote, stale PR badges are cleared.

## What it shows

- PR number, title, state (open/closed/merged), draft status.
- Additions/deletions, author, base/head branches.
- Review decision (approved / changes requested / pending).
- **CI status:** a rollup of all checks (success / failure / in-progress /
  expected / skipped) with failing/success counts and per-check detail URLs.
  Every worktree's pull request carries the counts; the selected worktree's
  also lists each check with its URL. Hovering the PR tag of another worktree
  shows the counts and asks you to select that worktree to list each check.
- **Merge readiness:** Prowl evaluates blockers in order — merge conflicts,
  changes requested, failed checks, other non-mergeable states.
- **Merge queue:** for repos that use GitHub merge queues, an open PR waiting in
  the queue shows a brown **Queued** state in the sidebar and badges, and the PR
  checks popover adds an "In merge queue" row with its position and estimated
  time remaining.

PR status can surface as a badge on the worktree and as a summary in the command
palette. The **PR #N** tag in a sidebar row is plain text, so a click anywhere on
the row selects the worktree. To open the pull request in the browser,
right-click the row → **Open Pull Request**, or use the toolbar PR button or its
shortcut. When the worktree has no PR, the context menu shows **Open Repository
on GitHub** (or the name of the code host) in its place, which opens the
repository page. A
workspace child row has its own **Open Pull Request** in its context menu, shown
when the child has a pull request.

## Actions (via Command Palette, when a PR exists)

Open the [Command Palette](command-palette.md) (`⌘P`) on a worktree that has a PR
(or focus that worktree's card in Canvas):

- **Open Pull Request on GitHub** — open it in the browser. (`⌘⌃G` "Open on Code
  Host" also opens the PR/repo page, including from Canvas.)
- **Mark PR Ready for Review** — convert a draft to ready (only when it's a draft).
- **Copy failing job URL** — copy the first failing check's URL.
- **Copy CI Failure Logs** — extract and copy the failed run's logs (great to hand
  back to an agent to fix).
- **Re-run Failed Jobs** — re-trigger the latest failed workflow.
- **Open Failing Check Details** — open a failing check in the browser.
- **Merge PR** — merge when mergeable (not draft, checks pass, no conflicts, no
  changes requested). Merge strategy comes from `pullRequestMergeStrategy`
  (global) or the per-repo override (`merge` / `squash` / `rebase`).
- **Close PR** — close an open PR.

## Requirements & settings

- The **`gh` CLI** must be installed and authenticated (`gh auth login`). Prowl
  locates `gh` via `which` (directly, then through a login shell), falling back to
  common install paths (`/opt/homebrew/bin`, `/usr/local/bin`, `~/.local/bin`)
  when the shell `PATH` misses it. Login-shell probing works even with a
  non-POSIX login shell (nushell, pwsh, …) — Prowl falls back to `/bin/zsh` for
  one-shot commands in that case.
- `githubIntegrationEnabled` (global) gates all GitHub features.
- Per repo: `fetchPullRequestState` (auto-fetch PR state; on by default — turn off
  for big/expensive repos), `pullRequestMergeStrategy` override, and
  `githubAccountOverride` for repositories that need a specific `gh` account.
- Settings → **GitHub** tab shows every authenticated `gh` host/account and which
  account is active for each host.

When a repository has `githubAccountOverride` set, Prowl temporarily runs
`gh auth switch --hostname <host> --user <login>` before GitHub operations for
that repository, then switches the host back to the previously active account.
This uses `gh`'s stored authentication state; Prowl still never reads or stores
GitHub tokens.

## GitLab merge requests

Repositories on gitlab.com or a self-managed GitLab show their merge requests in
the same places, with the same actions. Everything above about pull requests
applies, with these differences:

- The **`glab` CLI** 1.122.0 or later must be installed and signed in (`glab auth login`, with
  `--hostname <host>` for a self-managed GitLab). Prowl treats exactly the hosts
  for which `glab` has a token as GitLab, so the host name can be anything. Without
  `glab`, GitLab repositories have no merge request status. `gh` is not needed.
- Settings → **GitHub** → **GitLab CLI** lists those hosts, or says that `glab` is
  missing, too old, or not signed in. After you install `glab` or sign in to another
  host while Prowl runs, open this page once so that Prowl finds it. If you use only
  `glab` and install `gh` later, open this page too.
- `glab` contacts every configured host when Prowl starts. GitHub pull requests do not
  wait for it, but merge requests show only after all hosts answered or timed out (30
  seconds for each host).
- `githubIntegrationEnabled`, `fetchPullRequestState`, and the merge strategy also
  apply to GitLab. `githubAccountOverride` does not.
- **CI status** counts the head pipeline as one check. The selected worktree lists
  the pipeline's jobs. A failed job that is allowed to fail counts as successful.
- **Merge PR** merges at once and does not schedule an auto-merge. The project's
  own merge method and squash rules still apply.
- **Re-run Failed Jobs** retries the failed and canceled jobs of the head pipeline.
  **Copy CI Failure Logs** copies the logs of its failed jobs, but not those of
  child pipelines. Both need a source branch in the same project, not in a fork.
- Rows show `MR !12`, and the toolbar shows `!12`. Menus and commands still say "Pull Request".
- Prowl waits 10 seconds for each project. A project that does not answer does not hold back the
  others. Its rows say **MR not checked**, or **Not updated** in the place of the last known status,
  until GitLab answers. The toolbar shows the last known status after "Not updated". Hold the
  pointer over **MR not checked** to see the host. A row without this text and without a merge
  request has none. When a repository also has a remote on a different host and
  that one fails, a merge request that Prowl cannot confirm says **Not updated** too.
- With the merge strategy **Rebase**, `glab` first rebases the source branch on the server. This
  rewrites the commits of the remote branch, also when the merge then fails. The local branch
  does not change.
- Prowl reads the 100 merge requests with the latest changes for each group of up to 25 branches.
  A branch can have an older one that does not show.
- The rate-limit handling below is only for GitHub.
- The host in the git remote must be the host of the GitLab web address, or the
  `ssh_host` set for it in `glab`. The web address must use the default HTTPS port.

## Which pull requests a refresh asks about

Background refreshes skip pull requests that are unlikely to have changed, so
each query to the shared `gh` account stays small:

- The selected worktree is always refreshed.
- An open PR with checks still running, mergeability still being computed, or a
  place in the merge queue is refreshed every time.
- A settled open PR is refreshed every 3 minutes, a branch without a PR every 5
  minutes, and a merged or closed PR every 30 minutes.
- A new worktree is refreshed right away, and so is a worktree that switched to
  another branch and every worktree of a repository whose remotes change.
- A refresh that GitHub answered only in part is repeated on the next sweep.

A PR opened outside Prowl therefore appears within 5 minutes, or at once when you
select its worktree.

## When a merge closes a Mission

With Missions and pull request refreshes enabled, a merge can close a Mission waiting
for your decision. Prowl must have seen exactly one open pull request or merge request
for the revision the lead reported. It checks again on refresh. After a search found
nothing, Prowl waits five minutes to search again unless you force a refresh or receive
a new result.

A later commit, a dirty worktree, new input from you or unfinished work can prevent
the close. Run `prowl mission status` to see why. If the request opened and merged
between checks, review the result manually. Missions that report to another agent
still need that agent’s decision.

A successful automatic close records `merged` and releases the worktree. It does
not change your archive and deletion preferences.

## How often Prowl asks GitHub

The `gh` account Prowl uses is usually shared with other tools and agents, so
Prowl paces its pull request queries:

- The selected worktree's repository refreshes every 30 seconds. Every other
  repository refreshes in one background sweep, every 60 seconds or every 2
  seconds per worktree Prowl tracks, whichever is longer — about every 100
  seconds with 50 worktrees.
- Adding or removing worktrees refreshes only the repositories they belong to.
- Prowl keeps one query queue for each GitHub host and account pin. Each queue
  runs one query at a time and waits at least 15 seconds between queries,
  including the queries of one large refresh. Refreshes requested in the
  meantime join the next query, so opening many worktrees at once costs one
  query, not one each. A repository pinned to an account has its own queue,
  even when the pin names the account `gh` already uses.

## Rate limits

The `gh` account Prowl uses is usually shared with other tools and agents, and
GitHub limits requests per account. GitHub keeps a separate budget for each host
and each API (GraphQL and REST), so Prowl holds back requests per host and API.
When GitHub refuses a request for its rate limit:

- A primary limit (the hourly budget of one API, such as "API rate limit
  exceeded") holds back only that API on that host. PR status uses GraphQL;
  `gh run` commands (re-run, copy logs) use REST.
- A secondary limit (`Retry-After`, "secondary rate limit", abuse detection), or a
  refusal that does not say which limit, holds back every API on that host.
- Other hosts are not affected. `gh run` and pull request commands name their
  repository (`--repo HOST/OWNER/REPO`), so they count against that host.
  Commands that let `gh` pick the host from the repository's remotes
  (`gh repo view`, `gh auth status`) share one "default host" group.
- It waits as long as GitHub's `Retry-After` header asks. Without one, it waits
  until `X-RateLimit-Reset` when GitHub reports an exhausted budget. Otherwise,
  it waits one minute, then doubles the wait after each further refusal, up to
  one hour, with a little random spread.
- When the wait ends, one request goes out first. If GitHub answers it, Prowl
  resumes; if GitHub refuses again, the next, longer wait starts.
- It never retries a refused query as smaller per-repository queries.
- `gh` stderr counts only for commands that print no HTTP response. When the
  response is there, Prowl reads only the status, headers, and body, so text that
  shell startup files print cannot mark a request as refused.
- The toolbar shows **GitHub rate-limited, retrying at HH:MM** when GraphQL on a
  host of the selected worktree's repository is held back. PR status keeps its
  last known state until then. Click the status to see each held-back host and
  API and why (APIs that one refusal holds back show as one entry):
  - the request GitHub refused; for a pull request query, how many repositories
    and branches it asked about and its size in bytes;
  - its HTTP status, the limit (primary or secondary), and which part of the
    answer marked it as refused (GraphQL errors with their type, the response
    message, `gh` stderr, rate-limit headers, or the HTTP status alone);
  - the `Retry-After` and `X-RateLimit-*` headers, plus `X-GitHub-Request-Id`,
    `Server`, and `Via`. A server administrator can find the request in the
    server logs by its request ID; `Via` names a proxy on the way;
  - GitHub's message, or the start of the response body when there is none.

  **Retry Now** sends the next request at once instead of at the retry time.
- Settings → **GitHub** lists every held-back host and API with the same details
  and a **Retry Now** button.
- Prowl logs each hold with the same details (subsystem `com.onevcat.prowl`,
  category `GithubRateLimit`).
- PR actions (merge, close, mark ready, re-run, copy logs) whose host and API are
  held back are refused with **GitHub rate-limited until HH:MM** and send nothing
  to GitHub.

## Gotchas for agents

- A working terminal `gh` command does not prove that Prowl can send the same
  request: a closed rate-limit gate rejects it before launching `gh`. Start with
  the refused request and evidence in the toolbar popover or Settings →
  **GitHub**. A high remaining quota does not rule out a refusal: a GraphQL
  response can carry a top-level `RATE_LIMIT` error even with HTTP 200.
- Prowl runs the resolved `gh` executable in a non-interactive login shell and
  explicitly sources `~/.zshrc`, `~/.bashrc`, or `~/.config/fish/config.fish`,
  depending on the shell. It resolves the executable using the app's inherited
  environment first, then the login shell, then the fixed paths listed above.
  A bare `$SHELL -l -c` command, including one run with `env -i`, does not
  reproduce this sequence or the app's environment. Shell configuration guarded
  by an interactive-shell check can still behave differently. Compare the
  executable path, version, host, and account before attributing a failure to
  credentials; do not collect token values or a full environment dump.
- "GitHub rate-limited until HH:MM" means Prowl is holding off for that host and
  API. Requests from other tools on that account can extend the limit too. Click
  the toolbar status, or open Settings → **GitHub**, to see which request GitHub
  refused and what it answered.
- A remote GitHub cannot resolve for the account (a deleted fork, a repository the
  account cannot see) fails only its own repository's refresh, and Prowl does not
  retry it with smaller queries. Fix or remove the remote to stop the failure.
- No `gh` / not authenticated → no PR features. If a human expects PR actions and
  they're missing, check `gh auth status`.
- If a repo is pinned to a specific GitHub identity and PR actions fail, verify
  that `gh auth status` lists that account on the repo's host.
- PR actions appear in the palette **only when the selected worktree's branch has a
  PR**. No PR → no actions.
- "Copy CI Failure Logs" is the high-value loop for agents: copy logs → feed to the
  agent → it fixes → "Re-run Failed Jobs".
