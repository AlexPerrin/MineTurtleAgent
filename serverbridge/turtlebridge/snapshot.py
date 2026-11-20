"""Read JSON snapshots exported by kubejs/server_scripts/turtlebridge_snapshot.js.

The KubeJS script writes two files into <game dir>/kubejs/exported/turtlebridge/:

  server_snapshot.json  small, rewritten every N ticks (schema below)
  recipe_ids.json       list of recipe ids the live recipe manager loaded

This module only reads them. KubeJS's JsonIO.write deletes then rewrites the
file (not atomic), so a read can hit a missing or half-written file. We keep
the last good parse in memory and report its age instead of failing.

The files come from the game server and are treated as untrusted data: they
are parsed as JSON, size-capped, type-checked, and never executed.
"""

from __future__ import annotations

import json
import os
import time
from typing import Any

SCHEMA = "turtlebridge.snapshot/1"
SNAPSHOT_FILE = "server_snapshot.json"
RECIPE_IDS_FILE = "recipe_ids.json"
MAX_SNAPSHOT_BYTES = 2 * 1024 * 1024
MAX_RECIPE_IDS_BYTES = 16 * 1024 * 1024
STALE_AFTER_S = 180


class SnapshotError(ValueError):
    pass


def validate_snapshot(doc: Any) -> dict:
    """Minimal structural check. Raises SnapshotError."""
    if not isinstance(doc, dict):
        raise SnapshotError("snapshot is not an object")
    if doc.get("schema") != SCHEMA:
        raise SnapshotError(f"unexpected schema {doc.get('schema')!r}, want {SCHEMA!r}")
    if not isinstance(doc.get("generated_at_ms"), (int, float)):
        raise SnapshotError("generated_at_ms missing")
    server = doc.get("server")
    if not isinstance(server, dict):
        raise SnapshotError("server section missing")
    watch = doc.get("watch", [])
    if not isinstance(watch, list):
        raise SnapshotError("watch must be a list")
    for w in watch:
        if not isinstance(w, dict) or not isinstance(w.get("name"), str):
            raise SnapshotError("watch entries need a name")
    return doc


class SnapshotStore:
    def __init__(self, snapshot_dir: str | None, clock=time.time):
        self.dir = snapshot_dir
        self.clock = clock
        self._last: dict | None = None
        self._last_error: str | None = None
        self._recipe_ids: set[str] | None = None
        self._recipe_ids_mtime: float | None = None

    def _read_json(self, name: str, limit: int) -> Any:
        path = os.path.join(self.dir, name)
        if os.path.getsize(path) > limit:
            raise SnapshotError(f"{name} larger than {limit} bytes")
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)

    def snapshot(self) -> dict:
        """Latest snapshot plus freshness info, or an explanation of why there is none."""
        if not self.dir:
            return {"available": False, "reason": "bridge started without --snapshot-dir"}
        try:
            self._last = validate_snapshot(self._read_json(SNAPSHOT_FILE, MAX_SNAPSHOT_BYTES))
            self._last_error = None
        except (OSError, ValueError) as exc:  # json.JSONDecodeError is a ValueError
            self._last_error = f"{type(exc).__name__}: {exc}"
        if self._last is None:
            return {"available": False, "reason": self._last_error}
        age = self.clock() - self._last["generated_at_ms"] / 1000.0
        out = {"available": True, "age_seconds": round(age, 1), "stale": age > STALE_AFTER_S,
               "snapshot": self._last}
        if self._last_error:
            out["read_error_using_cached"] = self._last_error
        return out

    def recipe_ids(self) -> set[str] | None:
        """Ids of recipes the live server loaded, or None if not exported."""
        if not self.dir:
            return None
        path = os.path.join(self.dir, RECIPE_IDS_FILE)
        try:
            mtime = os.path.getmtime(path)
            if self._recipe_ids is not None and mtime == self._recipe_ids_mtime:
                return self._recipe_ids
            doc = self._read_json(RECIPE_IDS_FILE, MAX_RECIPE_IDS_BYTES)
        except (OSError, ValueError):
            return self._recipe_ids
        ids = doc.get("ids") if isinstance(doc, dict) else None
        if isinstance(ids, list):
            self._recipe_ids = {i for i in ids if isinstance(i, str)}
            self._recipe_ids_mtime = mtime
        return self._recipe_ids

    def watch_entry(self, name: str) -> dict:
        snap = self.snapshot()
        if not snap["available"]:
            return snap
        for w in snap["snapshot"].get("watch", []):
            if w.get("name") == name:
                return {"available": True, "age_seconds": snap["age_seconds"], "stale": snap["stale"], "entry": w}
        names = [w.get("name") for w in snap["snapshot"].get("watch", [])]
        return {"available": False, "reason": f"no watched position named {name!r}", "watched": names}
