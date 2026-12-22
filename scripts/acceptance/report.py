#!/usr/bin/env python3
"""Report a failed daily acceptance run in one GitHub issue. A person closes it."""

import json
from pathlib import Path
import subprocess
import sys

TITLE = "Daily acceptance run failed on main"


def body(manifest, commit, url):
    lines = [f"The daily run of all acceptance restarts failed at {commit}.", ""]
    if manifest is None:
        lines += ["No manifest was available. Check the job log.", ""]
    else:
        lines += [f"{len(manifest['passed'])} runs passed. Failed runs or checks:", ""]
        lines += [f"- `{label}`" for label in manifest["failed"]] or ["- None recorded"]
        lines += [""]
        if not manifest["finished"]:
            lines += ["The job stopped before the end, so some runs did not start.", ""]
    return "\n".join(lines + [f"Log: {url}", "", "Find the cause before you close this issue. A later run that "
                              "passes does not show that a rare failure is gone."])


def publish(text):
    listed = subprocess.check_output(["gh", "issue", "list", "--state", "open", "--author", "app/github-actions",
                                      "--limit", "100", "--json", "number,title"], text=True)
    number = next((issue["number"] for issue in json.loads(listed) if issue["title"] == TITLE), None)
    command = ["comment", str(number)] if number else ["create", "--title", TITLE]
    subprocess.run(["gh", "issue", *command, "--body-file", "-"], input=text, text=True, check=True)


if __name__ == "__main__":
    path, commit, url = sys.argv[1:]
    publish(body(json.loads(Path(path).read_text()) if Path(path).exists() else None, commit, url))
