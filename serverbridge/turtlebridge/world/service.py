"""World navigation queries with the colony's safety policy applied.

Policy (JSON file, see world_policy.example.json):
  world_dir   path to a COPY of the world save (region files + ftbchunks/ftbteams)
  regions     approved boxes; every query must lie inside one of them
  own_team    FTB team UUID of the colony (claims of other teams are no-go)
  hide_ores   if true (default), ore blocks are reported as 'hidden:ore'

Everything is read from files; nothing touches the running server.
"""

from __future__ import annotations

import heapq
import json
import os
import time
from typing import Any, Iterable

from .anvil import AIR, WorldReader, region_dir, summarize_block_entity
from .claims import Claims
from .nbt import NBTError

FLUIDS = {"minecraft:water", "minecraft:lava", "minecraft:bubble_column"}
PASSABLE = AIR | FLUIDS
PROTECTED = {
    "minecraft:bedrock", "minecraft:barrier", "minecraft:reinforced_deepslate",
    "minecraft:end_portal_frame", "minecraft:end_portal", "minecraft:nether_portal",
    "minecraft:end_gateway", "minecraft:command_block", "minecraft:spawner",
    "minecraft:trial_spawner", "minecraft:vault", "minecraft:structure_block", "minecraft:jigsaw",
}
MAX_SURFACE_SIDE = 64
MAX_SCAN_VOLUME = 64 * 64 * 64
MAX_RESULTS = 200
MAX_EXPANSIONS = 30000
SEARCH_MARGIN = 16
HEURISTIC_WEIGHT = 2.5
DIRS = {"+x": (1, 0, 0), "-x": (-1, 0, 0), "+y": (0, 1, 0), "-y": (0, -1, 0), "+z": (0, 0, 1), "-z": (0, 0, -1)}


class PolicyError(ValueError):
    pass


def is_ore(block_id: str | None, ore_ids: set[str]) -> bool:
    if not block_id:
        return False
    path = block_id.split(":", 1)[-1]
    return (block_id in ore_ids or path.endswith("_ore") or "_ore_" in path
            or path.startswith("ore_") or path == "ancient_debris")


class Box:
    def __init__(self, dimension: str, a: Iterable[int], b: Iterable[int], name: str = ""):
        a, b = list(map(int, a)), list(map(int, b))
        self.dimension = dimension
        self.name = name
        self.min = [min(a[i], b[i]) for i in range(3)]
        self.max = [max(a[i], b[i]) for i in range(3)]

    def contains(self, dimension: str, x: int, y: int, z: int) -> bool:
        return (dimension == self.dimension and self.min[0] <= x <= self.max[0]
                and self.min[1] <= y <= self.max[1] and self.min[2] <= z <= self.max[2])

    def contains_box(self, other: "Box") -> bool:
        return self.contains(other.dimension, *other.min) and self.contains(other.dimension, *other.max)

    def volume(self) -> int:
        return (self.max[0] - self.min[0] + 1) * (self.max[1] - self.min[1] + 1) * (self.max[2] - self.min[2] + 1)

    def as_dict(self) -> dict:
        return {"name": self.name, "dimension": self.dimension, "min": self.min, "max": self.max}


class WorldService:
    def __init__(self, policy: dict, ore_ids: set[str] | None = None, policy_dir: str = "."):
        world_dir = policy.get("world_dir")
        if not world_dir:
            raise PolicyError("policy needs world_dir")
        self.world_dir = os.path.normpath(os.path.join(policy_dir, os.path.expanduser(world_dir)))
        self.regions = [Box(r["dimension"], r["min"], r["max"], r.get("name", f"region{i}"))
                        for i, r in enumerate(policy.get("regions", []))]
        self.hide_ores = bool(policy.get("hide_ores", True))
        self.own_team = policy.get("own_team")
        self.ore_ids = ore_ids or set()
        self.reader = WorldReader(self.world_dir)
        self._claims: Claims | None = None

    @classmethod
    def from_file(cls, path: str, ore_ids: set[str] | None = None) -> "WorldService":
        with open(path, encoding="utf-8") as fh:
            policy = json.load(fh)
        return cls(policy, ore_ids, os.path.dirname(os.path.abspath(path)))

    # ------------------------------------------------------------ helpers
    @property
    def claims(self) -> Claims:
        if self._claims is None:
            self._claims = Claims(self.world_dir, self.own_team)
        return self._claims

    def _require(self, box: Box) -> Box:
        for r in self.regions:
            if r.contains_box(box):
                return r
        raise PolicyError(f"outside the approved regions: {box.as_dict()}; approved: "
                          f"{[r.as_dict() for r in self.regions]}")

    def _view(self, block: dict) -> dict:
        if self.hide_ores and is_ore(block.get("id"), self.ore_ids):
            return {"id": "hidden:ore", "known": True, "hidden": True}
        return block

    def copy_age_seconds(self, dimension: str, x: int, z: int) -> float | None:
        path = os.path.join(region_dir(self.world_dir, dimension), f"r.{x >> 9}.{z >> 9}.mca")
        try:
            return round(time.time() - os.path.getmtime(path), 1)
        except OSError:
            return None

    def _block(self, dimension: str, x: int, y: int, z: int) -> dict:
        try:
            return self.reader.block(dimension, x, y, z)
        except (NBTError, OSError) as exc:
            return {"id": None, "known": False, "reason": f"unreadable chunk: {exc}"}

    # -------------------------------------------------------------- tools
    def describe(self) -> dict:
        return {"world_copy": os.path.isdir(self.world_dir), "hide_ores": self.hide_ores,
                "own_team": self.own_team, "regions": [r.as_dict() for r in self.regions]}

    def block_at(self, dimension: str, x: int, y: int, z: int) -> dict:
        self._require(Box(dimension, (x, y, z), (x, y, z)))
        out = self._view(self._block(dimension, x, y, z))
        out = dict(out, pos=[x, y, z], claim=self.claims.at_block(dimension, x, z),
                   copy_age_seconds=self.copy_age_seconds(dimension, x, z))
        return out

    def block_entity(self, dimension: str, x: int, y: int, z: int) -> dict:
        self._require(Box(dimension, (x, y, z), (x, y, z)))
        try:
            be = self.reader.block_entity(dimension, x, y, z)
        except (NBTError, OSError) as exc:
            return {"found": False, "reason": f"unreadable chunk: {exc}"}
        if be is None:
            return {"found": False, "pos": [x, y, z]}
        return {"found": True, "pos": [x, y, z], "block_entity": summarize_block_entity(be),
                "copy_age_seconds": self.copy_age_seconds(dimension, x, z)}

    def surface(self, dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict:
        if abs(x1 - x0) >= MAX_SURFACE_SIDE or abs(z1 - z0) >= MAX_SURFACE_SIDE:
            raise PolicyError(f"surface area limited to {MAX_SURFACE_SIDE}x{MAX_SURFACE_SIDE}")
        xs = range(min(x0, x1), max(x0, x1) + 1)
        zs = range(min(z0, z1), max(z0, z1) + 1)
        region = None
        for r in self.regions:
            if r.dimension == dimension and r.min[0] <= xs[0] and xs[-1] <= r.max[0] \
                    and r.min[2] <= zs[0] and zs[-1] <= r.max[2]:
                region = r
                break
        if region is None:
            raise PolicyError("surface area is outside the approved regions (x/z)")
        palette: list[str] = []
        heights, ids = [], []
        for z in zs:
            hrow, irow = [], []
            for x in xs:
                try:
                    chunk = self.reader.chunk(dimension, x >> 4, z >> 4)
                except (NBTError, OSError):
                    chunk = None
                y = chunk.top_y(x, z) if chunk else None
                hrow.append(y)
                if y is None:
                    irow.append(None)
                    continue
                bid = self._view(chunk.block(x, y, z))["id"]
                if bid not in palette:
                    palette.append(bid)
                irow.append(palette.index(bid))
            heights.append(hrow)
            ids.append(irow)
        return {"dimension": dimension, "x": [xs[0], xs[-1]], "z": [zs[0], zs[-1]],
                "rows": "heights[z][x] = y of top block (WORLD_SURFACE heightmap); top_block[z][x] indexes palette",
                "heights": heights, "palette": palette, "top_block": ids}

    def find_blocks(self, dimension: str, a: list[int], b: list[int], block_id: str, limit: int = 50) -> dict:
        box = Box(dimension, a, b)
        self._require(box)
        if box.volume() > MAX_SCAN_VOLUME:
            raise PolicyError(f"scan volume limited to {MAX_SCAN_VOLUME} blocks")
        if self.hide_ores and is_ore(block_id, self.ore_ids):
            raise PolicyError("ore search is disabled by policy (hide_ores); use the in-game geo scanner")
        limit = max(1, min(int(limit), MAX_RESULTS))
        found, unknown_chunks = [], 0
        for cx in range(box.min[0] >> 4, (box.max[0] >> 4) + 1):
            for cz in range(box.min[2] >> 4, (box.max[2] >> 4) + 1):
                try:
                    chunk = self.reader.chunk(dimension, cx, cz)
                except (NBTError, OSError):
                    chunk = None
                if chunk is None:
                    unknown_chunks += 1
                    continue
                for sy in range(box.min[1] >> 4, (box.max[1] >> 4) + 1):
                    sec = chunk.sections.get(sy)
                    names = [p.get("Name") for p in ((sec or {}).get("block_states") or {}).get("palette", [])]
                    if block_id not in names:
                        continue
                    for y in range(max(box.min[1], sy * 16), min(box.max[1], sy * 16 + 15) + 1):
                        for z in range(max(box.min[2], cz * 16), min(box.max[2], cz * 16 + 15) + 1):
                            for x in range(max(box.min[0], cx * 16), min(box.max[0], cx * 16 + 15) + 1):
                                if chunk.block(x, y, z)["id"] == block_id:
                                    found.append([x, y, z])
                                    if len(found) >= limit:
                                        return {"block": block_id, "positions": found, "truncated": True,
                                                "unknown_chunks": unknown_chunks}
        return {"block": block_id, "positions": found, "truncated": False, "unknown_chunks": unknown_chunks}

    def claims_in(self, dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict:
        if abs(x1 - x0) > 1024 or abs(z1 - z0) > 1024:
            raise PolicyError("claim query limited to 1024 blocks per side")
        rows = self.claims.in_box(dimension, x0, z0, x1, z1)
        return {"dimension": dimension, "claimed_chunks": rows[:MAX_RESULTS], "n": len(rows),
                "errors": self.claims.errors[:10]}

    def plan_path(self, dimension: str, start: list[int], goal: list[int], allow_dig: bool = True,
                  avoid_fluids: bool = False) -> dict:
        """A* over 6-neighbour moves inside the approved region that holds start and goal.

        Cost: move 1, dig +2. Never digs block entities, protected blocks, or blocks in
        chunks claimed by another team; unknown (unsaved) chunks are treated as walls.
        """
        s, g = tuple(map(int, start)), tuple(map(int, goal))
        # Search only near the straight line: the start/goal box grown by SEARCH_MARGIN,
        # clipped to the approved region that contains both ends.
        outer = self._require(Box(dimension, s, g))
        region = Box(dimension,
                     [max(outer.min[i], min(s[i], g[i]) - SEARCH_MARGIN) for i in range(3)],
                     [min(outer.max[i], max(s[i], g[i]) + SEARCH_MARGIN) for i in range(3)],
                     outer.name)
        cache: dict[tuple, float | None] = {}

        def cost(p: tuple) -> float | None:
            if p in cache:
                return cache[p]
            c: float | None
            if not region.contains(dimension, *p) or self.claims.foreign(dimension, p[0] >> 4, p[2] >> 4):
                c = None
            else:
                blk = self._block(dimension, *p)
                bid = blk.get("id")
                if not blk.get("known") or "block_entity" in blk:
                    c = None  # unknown, or someone's chest/machine: never enter or dig
                elif bid in AIR:
                    c = 1.0
                elif bid in FLUIDS:
                    c = None if avoid_fluids else 1.0
                elif not allow_dig or bid in PROTECTED or "block_entity" in blk:
                    c = None
                else:
                    c = 3.0
            cache[p] = c
            return c

        def h(p: tuple) -> float:
            # Weighted (inadmissible) heuristic: paths may be a little longer than optimal,
            # but the search stays small when it has to tunnel through solid ground.
            return HEURISTIC_WEIGHT * (abs(p[0] - g[0]) + abs(p[1] - g[1]) + abs(p[2] - g[2]))

        if cost(g) is None and g != s:
            return {"found": False, "reason": "goal block is not enterable (protected, foreign claim, unknown or dig disallowed)"}
        frontier = [(h(s), 0.0, s)]
        came: dict[tuple, tuple | None] = {s: None}
        best = {s: 0.0}
        expansions = 0
        while frontier:
            _, gcost, cur = heapq.heappop(frontier)
            if cur == g:
                break
            if gcost > best.get(cur, float("inf")):
                continue
            expansions += 1
            if expansions > MAX_EXPANSIONS:
                return {"found": False, "reason": f"search limit ({MAX_EXPANSIONS} nodes) reached"}
            for d in DIRS.values():
                nxt = (cur[0] + d[0], cur[1] + d[1], cur[2] + d[2])
                c = cost(nxt)
                if c is None:
                    continue
                ng = gcost + c
                if ng < best.get(nxt, float("inf")):
                    best[nxt] = ng
                    came[nxt] = cur
                    heapq.heappush(frontier, (ng + h(nxt), ng, nxt))
        if g not in came:
            return {"found": False, "reason": "no path inside the approved region", "expansions": expansions}
        path = [g]
        while came[path[-1]] is not None:
            path.append(came[path[-1]])
        path.reverse()
        moves: list[dict[str, Any]] = []
        digs = 0
        for a, b in zip(path, path[1:]):
            step = (b[0] - a[0], b[1] - a[1], b[2] - a[2])
            name = next(k for k, v in DIRS.items() if v == step)
            dig = cost(b) == 3.0
            digs += dig
            if moves and moves[-1]["dir"] == name:
                moves[-1]["n"] += 1
                moves[-1]["digs"] += int(dig)
            else:
                moves.append({"dir": name, "n": 1, "digs": int(dig)})
        return {"found": True, "steps": len(path) - 1, "digs": digs, "moves": moves,
                "expansions": expansions, "region": region.name,
                "copy_age_seconds": self.copy_age_seconds(dimension, s[0], s[2]),
                "caveat": "planned on a saved copy; blocks may have changed since. Re-check with the turtle's own inspect()."}
