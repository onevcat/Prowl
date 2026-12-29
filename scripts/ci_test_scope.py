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


def acceptance(paths):
    # Include the app boundaries that launch, identify, and type into an agent.
    if not paths:
        return True
    for path in paths:
        if path.startswith(("docs/", "docs-ai/")) or path in ("README.md", "CHANGELOG.md"):
            continue
        if path.startswith(("App/Sources/", "App/Tests/")):
            if re.search(
                r"Agent|Coordination|Mission|Workflow|Terminal|Ghostty|CLIService|ProwlApp|ProwlPaths"
                r"|AppFeature|LaunchRestore|UserGlobalSettings|RepositoriesFeature|SettingsFilePersistence"
                r"|/Clients/Git/|/App/WindowSurfacing\.swift", path
            ):
                return True
        elif not path.startswith(("CLI/Tests/", "Mirror/Relay/Tests/")):
            return True
    return False


def select_jobs(paths):
    # Apply the former workflow filter to the whole diff. A mixed PR keeps its usual scope.
    def ignored(path):
        return (
            path.startswith(("Mirror/iOS/", "Mirror/Android/", "docs-ai/"))
            or path == "CHANGELOG.md"
            or re.fullmatch(r"\.github/workflows/mirror-[^/]*\.yml", path)
        )

    if paths and all(map(ignored, paths)):
        return dict(checks=False, app=False, cli=False, acceptance=False)
    app, cli = jobs(paths)
    return dict(checks=True, app=app, cli=cli, acceptance=acceptance(paths))


def defer_acceptance(selected, draft):
    # The pack is almost half of the Mac time. A draft waits for it until it is ready for review.
    # "draft" is not "false": the acceptance check must show that the pack did not run.
    return dict(selected, acceptance="draft") if draft and selected["acceptance"] else selected


if __name__ == "__main__":
    paths = changed_paths(os.environ.get("PR_BASE", ""))
    # A push has no draft state, so main always runs the pack.
    selected = defer_acceptance(select_jobs(paths), os.environ.get("PR_DRAFT") == "true")
    print(f"Compared {len(paths)} paths. Selected jobs: {selected}")
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for name, enabled in selected.items():
            print(f"{name}={str(enabled).lower()}", file=output)
