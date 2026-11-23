#!/usr/bin/env python3
"""Write manifest.json: every file the turtles run, with a checksum the installer verifies.

Usage (from the repo root):  python3 -I tools/make_manifest.py
The checksum is the same cheap rolling hash as colony/lib/store.lua (detects
truncated or garbled downloads; it is not a security signature).
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
INCLUDE = ["colony", "install.lua"]
EXCLUDE_DIRS = {"data"}  # never ship a machine's saved state
VERSION_FILE = os.path.join(ROOT, "VERSION")


def checksum(data: bytes) -> int:
    h = 7
    for b in data:
        h = (h * 31 + b) % 2147483629
    return h


def git_tracked(root):
    """Files git tracks or has staged (repo-relative, "/"), or None outside a git checkout.
    Untracked files never ship to turtles."""
    import subprocess
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-z"], capture_output=True, check=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return set(p.decode("utf-8") for p in out.split(b"\0") if p)


def main():
    files = {}
    for entry in INCLUDE:
        path = os.path.join(ROOT, entry)
        if os.path.isfile(path):
            names = [entry]
        else:
            names = []
            for dirpath, dirnames, filenames in os.walk(path):
                dirnames[:] = [d for d in dirnames if d not in EXCLUDE_DIRS]
                for fn in filenames:
                    if fn.endswith(".lua"):
                        names.append(os.path.relpath(os.path.join(dirpath, fn), ROOT))
        tracked = git_tracked(ROOT)
        for name in sorted(names):
            if tracked is not None and name.replace(os.sep, "/") not in tracked:
                print("skipped (not tracked by git):", name)
                continue
            with open(os.path.join(ROOT, name), "rb") as f:
                data = f.read()
            files[name.replace(os.sep, "/")] = {"size": len(data), "sum": checksum(data)}
    version = open(VERSION_FILE).read().strip() if os.path.exists(VERSION_FILE) else "0"
    with open(os.path.join(ROOT, "manifest.json"), "w") as f:
        json.dump({"version": version, "files": files}, f, indent=1, sort_keys=True)
    print("manifest.json:", len(files), "files, version", version)


if __name__ == "__main__":
    sys.exit(main())
