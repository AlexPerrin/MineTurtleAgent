"""FTB Chunks claims and force-loads, read from a copy of world/ftbchunks/*.snbt.

Each file is one team (file name = team UUID):
  chunks: { "<dimension>": [ { x, z, time, force_loaded? }, ... ] }
Team display names come from world/ftbteams/party/<uuid>.snbt (properties
"ftbteams:display_name"); player teams have no display name there.
"""

from __future__ import annotations

import os

from .nbt import NBTError, read_snbt

MAX_FILE_BYTES = 4 * 1024 * 1024


def _read(path: str):
    if os.path.getsize(path) > MAX_FILE_BYTES:
        raise NBTError("claim file too large")
    with open(path, encoding="utf-8", errors="replace") as fh:
        return read_snbt(fh.read())


class Claims:
    def __init__(self, world_dir: str, own_team: str | None = None):
        self.own_team = own_team
        self.by_chunk: dict[tuple[str, int, int], dict] = {}
        self.team_names: dict[str, str] = {}
        self.errors: list[str] = []
        self._load(world_dir)

    def _load(self, world_dir: str) -> None:
        parties = os.path.join(world_dir, "ftbteams", "party")
        if os.path.isdir(parties):
            for name in sorted(os.listdir(parties)):
                if not name.endswith(".snbt"):
                    continue
                try:
                    doc = _read(os.path.join(parties, name))
                    display = (doc.get("properties") or {}).get("ftbteams:display_name")
                    if isinstance(display, str):
                        self.team_names[name[:-5]] = display
                except (OSError, NBTError) as exc:
                    self.errors.append(f"{name}: {exc}")
        claims_dir = os.path.join(world_dir, "ftbchunks")
        if not os.path.isdir(claims_dir):
            return
        for name in sorted(os.listdir(claims_dir)):
            if not name.endswith(".snbt"):
                continue
            team = name[:-5]
            try:
                doc = _read(os.path.join(claims_dir, name))
            except (OSError, NBTError) as exc:
                self.errors.append(f"{name}: {exc}")
                continue
            chunks = doc.get("chunks") if isinstance(doc, dict) else None
            if not isinstance(chunks, dict):
                continue
            for dim, entries in chunks.items():
                for e in entries if isinstance(entries, list) else []:
                    if isinstance(e, dict) and isinstance(e.get("x"), int) and isinstance(e.get("z"), int):
                        self.by_chunk[(dim, e["x"], e["z"])] = {
                            "team": team, "force_loaded": "force_loaded" in e}

    def at_chunk(self, dimension: str, cx: int, cz: int) -> dict:
        c = self.by_chunk.get((dimension, cx, cz))
        if c is None:
            return {"claimed": False, "chunk": [cx, cz]}
        return {
            "claimed": True,
            "chunk": [cx, cz],
            "own_team": self.own_team is not None and c["team"] == self.own_team,
            "team": c["team"],
            "team_name": self.team_names.get(c["team"]),
            "force_loaded": c["force_loaded"],
        }

    def at_block(self, dimension: str, x: int, z: int) -> dict:
        return self.at_chunk(dimension, x >> 4, z >> 4)

    def foreign(self, dimension: str, cx: int, cz: int) -> bool:
        c = self.by_chunk.get((dimension, cx, cz))
        return c is not None and c["team"] != self.own_team

    def in_box(self, dimension: str, x0: int, z0: int, x1: int, z1: int) -> list[dict]:
        out = []
        for cx in range(min(x0, x1) >> 4, (max(x0, x1) >> 4) + 1):
            for cz in range(min(z0, z1) >> 4, (max(z0, z1) >> 4) + 1):
                info = self.at_chunk(dimension, cx, cz)
                if info["claimed"]:
                    out.append(info)
        return out
