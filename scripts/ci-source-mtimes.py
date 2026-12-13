#!/usr/bin/env python3
"""Preserve build input times only when cached content still matches checkout."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess

# The SwiftPM packages. The app also compiles `Shared` and the relay wire types.
INPUTS = ["CLI", "Shared", "Mirror/Relay"]
# Xcode includes both projects' settings in the workspace build description,
# even when the selected scheme builds only the Mac app.
APP_INPUTS = ["App", "Mirror/Shared", "Mirror/iOS/Config", "Workspace.swift", "Tuist.swift", ".package.resolved"]


def tracked_inputs(root, scope):
    def listed(paths):
        output = subprocess.check_output(
            ["git", "ls-files", "-z", "--", *paths], cwd=root, text=True
        )
        return {name for name in output.split("\0") if name}

    # The app and CLI caches can come from different commits. Finish staging the CLI
    # before restoring the times that Xcode saw when it built the app.
    if scope == "cli":
        return sorted(listed(INPUTS))
    return sorted(listed([*APP_INPUTS, "Shared", "Mirror/Relay/Sources/MirrorRelayProtocol"]))


def regular_input(root, name):
    path = Path(name)
    if path.is_absolute() or ".." in path.parts:
        return None
    current = root
    for part in path.parts:
        current = current / part
        if current.is_symlink():
            return None
    return current if current.is_file() else None


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def input_fingerprints(root, names):
    catalogs = {}
    for name in names:
        path = regular_input(root, name)
        if path is None:
            continue
        checksum = digest(path)
        yield name, path, checksum
        prefix, separator, _ = name.partition(".xcassets/")
        if separator:
            catalogs.setdefault(root / (prefix + ".xcassets"), {})[name] = checksum

    # actool tracks the catalog and its subdirectories. A file-only restore
    # still runs both asset tasks. Require the complete tree, including names,
    # to match before restoring any directory timestamps.
    for catalog, files in catalogs.items():
        members = list(catalog.rglob("*"))
        if any(path.is_symlink() for path in members):
            continue
        directories = {str(catalog.relative_to(root)): catalog}
        actual_files = set()
        for path in members:
            name = str(path.relative_to(root))
            if path.is_dir():
                directories[name] = path
            else:
                actual_files.add(name)
        if actual_files != files.keys():
            continue
        tree = json.dumps([sorted(directories), files], sort_keys=True).encode()
        checksum = hashlib.sha256(tree).hexdigest()
        for name, path in directories.items():
            yield name, path, checksum


def save(root, names, manifest):
    files = {
        name: {"sha256": checksum, "mtime_ns": path.stat().st_mtime_ns}
        for name, path, checksum in input_fingerprints(root, names)
    }
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text(json.dumps({"version": 1, "root": str(root), "files": files}))


def restore(root, names, manifest):
    try:
        data = json.loads(manifest.read_text())
    except (OSError, ValueError):
        return 0
    if not isinstance(data, dict) or data.get("version") != 1 or data.get("root") != str(root):
        return 0
    files = data.get("files")
    if not isinstance(files, dict):
        return 0
    restored = 0
    for name, path, checksum in input_fingerprints(root, names):
        entry = files.get(name)
        if not isinstance(entry, dict):
            continue
        timestamp = entry.get("mtime_ns")
        if type(timestamp) is not int or not 0 <= timestamp < 2**63:
            continue
        if entry.get("sha256") != checksum:
            continue
        stat = path.stat()
        if stat.st_mtime_ns != timestamp:
            os.utime(path, ns=(stat.st_atime_ns, timestamp))
        restored += 1
    return restored


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["save", "restore"])
    parser.add_argument("--scope", choices=["cli", "app"], default="cli")
    parser.add_argument("--manifest", type=Path)
    args = parser.parse_args()
    root = Path.cwd().resolve()
    names = tracked_inputs(root, args.scope)
    manifest = args.manifest or root / "CLI/.build/prowl-ci-source-mtimes.json"
    if args.scope == "app" and args.manifest is None:
        parser.error("--scope app requires --manifest")
    if args.action == "save":
        save(root, names, manifest)
        print(f"Saved {args.scope} source content and modification times.")
    else:
        count = restore(root, names, manifest)
        print(f"Restored modification times for {count} unchanged {args.scope} inputs.")


if __name__ == "__main__":
    main()
