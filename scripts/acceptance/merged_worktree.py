"""Deliver a merge to two real worktrees in a private acceptance copy. No remote or sign-in."""

import hashlib
import json
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time


def prepare(app, action, after_restart):
    # `Instance` puts the private directory first on PATH. Use the same interpreter as the runner.
    gh = app.root / "gh"
    gh.write_text("#!/bin/sh\nexec " + shlex.join([sys.executable, str(Path(__file__).resolve()), str(app.root)])
                  + ' "$@"\n')
    gh.chmod(0o700)
    if after_restart:
        (app.root / "defer").touch()
    settings = dict(appearanceMode="dark", updatesAutomaticallyCheckForUpdates=False,
                    updatesAutomaticallyDownloadUpdates=False, mergedWorktreeAction=action)
    (app.data / "settings.json").write_text(json.dumps({"global": settings}))


def open_team(app, repo):
    # ProwlPaths.repositorySettingsDirectory(for:) keys a local repository by its absolute path.
    key = hashlib.sha256(str(repo).encode()).hexdigest()[:8]
    directory = app.data / "repo" / f"{repo.name}-{key}"
    directory.mkdir(parents=True, exist_ok=True)
    script = 'echo "$PWD" >> ' + shlex.quote(str(app.logs / 'archives'))
    (directory / "prowl.json").write_text(json.dumps({"archiveScript": script}))
    for name in ("team", "control"):
        subprocess.run(["git", "-C", repo, "worktree", "add", "-q", "-b", name, app.root / name],
                       check=True, env=app.env)
    head = subprocess.check_output(["git", "-C", repo, "rev-parse", "HEAD"], env=app.env, text=True).strip()
    (app.root / "merged-head").write_text(head)
    app.run("open", str(repo))
    rows = app.run("worktree", "list", str(repo))["items"]
    team, = [row["worktree"] for row in rows if row["worktree"]["name"] == "team"]
    return team["id"]


def check(replay, action, wait_for, require):
    app = replay.app
    team, control = app.root / "team", app.root / "control"
    proof = team / "proof"
    proof.write_text("keep")
    before = replay.status()
    require(Path(before["worktree"]["path"]) == team, before)
    (app.root / "merge").touch()

    def settled():
        failure = app.logs / "merge-error"
        if failure.exists():
            raise AssertionError(failure.read_text())
        items = app.run("worktree", "list", str(replay.repo), "--include-archived")["items"]
        rows = {item["worktree"]["name"]: item["archived"] for item in items}
        done = rows.get("control") if action == "archive" else "control" not in rows and not control.exists()
        if done:
            require(rows.get("team") is False, rows)
        return done

    # A missing notification, a bad setting, or a failed query must not look like a successful guard.
    wait_for(f"The control worktree did not {action}", settled, 45)
    require((app.logs / "both").exists(), "The merge must include both worktrees in one response")
    for flags in ([], ["--force"]):
        error = app.run("worktree", "archive", str(team), *flags, error="WORKTREE_BUSY")
        require(error["details"] == {"reason": "mission", "mission_ids": [replay.mission]}, error)
    archives = app.logs / "archives"
    scripts = archives.read_text().splitlines() if archives.exists() else []
    require(scripts == ([str(control)] if action == "archive" else []), scripts)
    require(proof.read_text() == "keep" and (team / ".git").is_file(), team)
    require(replay.status() == before, "Cleanup changed the Mission or its members")


def close(replay, action, wait_for, require):
    """After a restart the person can release the clean tree. No second merge transition is needed."""
    app = replay.app
    team = app.root / "team"
    proof = team / "proof"
    require(proof.read_text() == "keep", "The draft was lost during restart")
    # Wait until the initial batch has gone through the repo view barrier.
    # Only the detail query needs a real remote name. Keep network access disabled.
    for args in (["config", "protocol.https.allow", "never"],
                 ["remote", "add", "origin", "https://github.com/prowl-test/fixture.git"]):
        subprocess.run(["git", "-C", replay.repo, *args], check=True, env=app.env)
    proof.unlink()
    # Use a person shell outside the checkout that the action can remove.
    main = app.run("open", str(replay.repo))["target"]["worktree"]["id"]
    app.person_shell = app.run("create", "tab", "--worktree", main)["target"]["pane"]["id"]
    closed = replay.ask("person", "", "mission", "close", replay.mission)
    require(not closed["replayed"], closed)

    def cleaned():
        rows = app.run("worktree", "list", str(replay.repo), "--include-archived")["items"]
        by_name = {item["worktree"]["name"]: item["archived"] for item in rows}
        if action == "archive":
            return by_name.get("team") and team.exists()
        return "team" not in by_name and not team.exists()

    wait_for(f"The released worktree did not {action}", cleaned, 30)
    require(replay.ask("person", "", "mission", "close", replay.mission)["replayed"], "The close ran twice")
    archives = app.logs / "archives"
    runs = archives.read_text().splitlines() if archives.exists() else []
    require(runs.count(str(team)) == int(action == "archive"), runs)
    require((app.logs / "detail").read_text().splitlines() == ["team"], "Expected one merge check")


def respond(root, args):
    if args == ["--version"]:
        print("gh version 2.80.0")
    elif args[:2] == ["repo", "view"]:
        # Resolve the remote before Prowl starts its 12 s GraphQL timer. An early empty
        # answer would keep the unselected control branch out of queries for 5 minutes.
        if not (root / "defer").exists():
            deadline = time.monotonic() + 45
            while not (root / "merge").exists():
                if time.monotonic() >= deadline:
                    message = "gh repo view timed out waiting for the Mission step's merge signal"
                    (root / "logs/merge-error").write_text(message)
                    sys.exit(message)
                time.sleep(0.05)
        print(json.dumps(dict(owner=dict(login="prowl-test"), name="fixture",
                              url="https://github.com/prowl-test/fixture")))
    elif args[:2] == ["api", "graphql"]:
        query = next(arg for arg in args if arg.startswith("query="))
        if "request: pullRequest(number: 71)" in query:
            with (root / "logs/detail").open("a") as log:
                print("team", file=log)
            request = dict(number=71, state="MERGED", url="https://github.com/prowl-test/fixture/pull/71",
                           branch="team", head=(root / "merged-head").read_text(), source=dict(path="prowl-test/fixture"))
            output = json.dumps(dict(data=dict(target=dict(path="prowl-test/fixture", request=request))))
            if "--include" in args or "-i" in args:
                print("HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n" + output)
            else:
                print(output)
            return
        fields = re.findall(r'(r\d+)_b(\d+): pullRequests\([^)]*headRefName: "([^"]+)"', query)
        both = {"team", "control"} <= {branch for _, _, branch in fields}
        merged = both and (root / "merge").exists()
        if merged:
            (root / "logs/both").touch()
        data = {}
        for repo, index, branch in fields:
            number = 71 if branch == "team" else 72
            node = dict(number=number, title="Merged", state="MERGED", additions=1, deletions=0,
                        isDraft=False, url=f"https://github.com/prowl-test/fixture/pull/{number}",
                        headRefName=branch, headRefOid=(root / "merged-head").read_text(), baseRefName="main",
                        headRepository=dict(name="fixture", owner=dict(login="prowl-test")))
            nodes = [node] if merged and branch in ("team", "control") else []
            data.setdefault(repo, {})[f"{repo}_b{index}"] = {"nodes": nodes}
        print("HTTP/2.0 200 OK\r\nContent-Type: application/json\r\n\r\n" + json.dumps({"data": data}))
    else:
        sys.exit(1)


if __name__ == "__main__":
    respond(Path(sys.argv[1]), sys.argv[2:])
