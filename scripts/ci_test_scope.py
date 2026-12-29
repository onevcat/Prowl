"""Select independent Mac jobs for a pull request."""

import os
import re
import subprocess


def changed_paths(base, root="."):
    # A PR checkout is the merge result. Compare it with its actual first parent.
    # Include the old path of a rename, even when it crosses a job boundary.
    if not re.fullmatch("[0-9a-f]{40}", base):
        return []
    try:
        parent = subprocess.check_output(["git", "rev-parse", "HEAD^1"], cwd=root)
        if parent.decode().strip() != base:
            return []
        names = subprocess.check_output(
            ["git", "diff", "--no-renames", "--name-only", "-z", base, "HEAD", "--"], cwd=root
        )
    except subprocess.CalledProcessError:
        return []
    return [os.fsdecode(path) for path in names.split(b"\0") if path]


def jobs(paths):
    # Only skip work for known independent inputs. CLI tests read App/Resources,
    # and the app embeds the CLI and relay. Source changes there need both jobs.
    app = cli = False
    for path in paths:
        if path in ("README.md", "CHANGELOG.md") or (path.startswith(("docs/", "docs-ai/")) and path.endswith(".md")):
            continue
        if path.startswith(("App/Sources/", "App/Tests/")):
            app = True
        elif path.startswith(("CLI/Tests/", "Mirror/Relay/Tests/")):
            cli = True
        else:
            return True, True
    return (app, cli) if paths else (True, True)


def select_jobs(paths):
    # Apply the former workflow filter to the whole diff. A mixed PR keeps its usual scope.
    def ignored(path):
        return (
            path.startswith(("Mirror/iOS/", "Mirror/Android/", "docs-ai/"))
            or path == "CHANGELOG.md"
            or re.fullmatch(r"\.github/workflows/mirror-[^/]*\.yml", path)
        )

    if paths and all(map(ignored, paths)):
        return dict(checks=False, app=False, cli=False)
    app, cli = jobs(paths)
    return dict(checks=True, app=app, cli=cli)


def defer_draft(selected, draft):
    # Five Macs serve all branches, and most pushes go to drafts. The short checks job stays.
    return dict(selected, app=False, cli=False) if draft else selected


if __name__ == "__main__":
    paths = changed_paths(os.environ.get("PR_BASE", ""))
    draft = os.environ.get("PR_DRAFT") == "true"
    selected = defer_draft(select_jobs(paths), draft)
    print(f"Compared {len(paths)} paths. Selected jobs: {selected}")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for name, enabled in selected.items():
            print(f"{name}={str(enabled).lower()}", file=output)
    if draft:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as output:
            print("**Draft: the app build, the app tests and the CLI tests are deferred.** "
                  "Mark the pull request as ready for review to run them.", file=output)
