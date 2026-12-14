#!/usr/bin/env python3
"""Stage a debug SwiftPM product unless its inputs and embedded copy still match."""

import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inputs(packages):
    # A list of make prerequisites cannot see a removed source. Include names,
    # contents and the selected compiler, even across a branch or Xcode switch.
    compiler = Path(subprocess.check_output(["xcrun", "--find", "swiftc"], text=True).strip())
    key = hashlib.sha256()
    key.update(str((compiler, compiler.stat().st_mtime_ns, platform.machine(), os.getenv("SDKROOT"))).encode())
    files = [Path(__file__), Path("Makefile")]
    for package in packages:
        files.extend(package.glob("Package*swift"))
        files.append(package / "Package.resolved")
        files.extend((package / "Sources").rglob("*"))
    for path in sorted(files):
        if path.is_file():
            key.update(os.fsencode(path) + b"\0" + digest(path).encode())
    return key.hexdigest()


def stage(product, destination, packages):
    stamp = Path("build/debug-tools") / product
    target = destination / product
    signature = inputs(packages)
    if stamp.is_file() and target.is_file() and os.access(target, os.X_OK):
        if stamp.read_text() == f"{signature} {digest(target)}":
            return

    build = ["swift", "build", "--package-path", str(packages[0])]
    subprocess.run([*build, "--product", product], check=True)
    binary = Path(subprocess.check_output([*build, "--show-bin-path"], text=True).strip()) / product
    destination.mkdir(parents=True, exist_ok=True)
    shutil.copy2(binary, target)
    stamp.parent.mkdir(parents=True, exist_ok=True)
    stamp.write_text(f"{signature} {digest(target)}")


if __name__ == "__main__":
    stage(sys.argv[1], Path(sys.argv[2]), list(map(Path, sys.argv[3:])))
