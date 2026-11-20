"""World navigation queries over the LIVE world save, read-only, with fair-play rules.

The bridge runs on the game server host and reads <server>/world directly. It never
writes, locks or force-loads anything; files are opened 'rb' only.

Every dimension and position may be queried, but:
  - heavy queries are size-capped (areas, scan volumes, path search);
  - ores are always reported as 'hidden:ore' and cannot be searched for;
  - no oracle searches: spawners, loot containers, suspicious blocks and other
    structure markers cannot be searched for, and unopened loot is never shown;
  - other teams' claimed chunks are never entered by planned paths, never appear
    in search results, and their containers' contents are hidden.
"""

from __future__ import annotations

import heapq
import os
import time
from typing import Any, Iterable

from .anvil import AIR, WorldReader, region_dir, summarize_block_entity
from .claims import Claims
from .nbt import NBTError

FLUIDS = {"minecraft:water", "minecraft:lava", "minecraft:bubble_column"}
PROTECTED = {
    "minecraft:bedrock", "minecraft:barrier", "minecraft:reinforced_deepslate",
    "minecraft:end_portal_frame", "minecraft:end_portal", "minecraft:nether_portal",
    "minecraft:end_gateway", "minecraft:command_block", "minecraft:spawner",
    "minecraft:trial_spawner", "minecraft:vault", "minecraft:structure_block", "minecraft:jigsaw",
}
# Blocks that would turn find_blocks into a "where is the nearest X" oracle.
ORACLE_IDS = {
    "minecraft:spawner", "minecraft:trial_spawner", "minecraft:vault", "minecraft:end_portal_frame",
    "minecraft:suspicious_sand", "minecraft:suspicious_gravel", "minecraft:budding_amethyst",
    "minecraft:reinforced_deepslate", "minecraft:sculk_shrieker", "minecraft:decorated_pot",
}
ORACLE_NAMESPACES = {"lootr"}
MAX_SURFACE_SIDE = 64
MAX_SCAN_VOLUME = 64 * 64 * 64
MAX_CLAIM_SIDE = 1024
MAX_PATH_SPAN = 256
MAX_RESULTS = 200
MAX_EXPANSIONS = 30000
SEARCH_MARGIN = 16
HEURISTIC_WEIGHT = 2.5
CLAIMS_TTL_S = 30
DIRS = {"+x": (1, 0, 0), "-x": (-1, 0, 0), "+y": (0, 1, 0), "-y": (0, -1, 0), "+z": (0, 0, 1), "-z": (0, 0, -1)}


class PolicyError(ValueError):
    pass


def is_ore(block_id: str | None, ore_ids: set[str]) -> bool:
    if not block_id:
        return False
    path = block_id.split(":", 1)[-1]
    return (block_id in ore_ids or path.endswith("_ore") or "_ore_" in path
            or path.startswith("ore_") or path == "ancient_debris")


def is_oracle(block_id: str, ore_ids: set[str]) -> bool:
    ns, _, path = block_id.partition(":")
    return (is_ore(block_id, ore_ids) or block_id in ORACLE_IDS or ns in ORACLE_NAMESPACES
            or path.endswith("_spawner") or path.startswith("suspicious_"))


def has_unopened_loot(be: dict | None) -> bool:
    return bool(be) and ("LootTable" in be or str(be.get("id", "")).startswith("lootr:"))


class Box:
    def __init__(self, a: Iterable[int], b: Iterable[int]):
        a, b = list(map(int, a)), list(map(int, b))
        if len(a) != 3 or len(b) != 3:
            raise ValueError("corners must be [x, y, z]")
        self.min = [min(a[i], b[i]) for i in range(3)]
        self.max = [max(a[i], b[i]) for i in range(3)]

    def contains(self, p: tuple) -> bool:
        return all(self.min[i] <= p[i] <= self.max[i] for i in range(3))

    def volume(self) -> int:
        return (self.max[0] - self.min[0] + 1) * (self.max[1] - self.min[1] + 1) * (self.max[2] - self.min[2] + 1)


class WorldService:
    def __init__(self, world_dir: str, own_team: str | None = None, ore_ids: set[str] | None = None):
        self.world_dir = os.path.abspath(world_dir)
        self.own_team = own_team
        self.ore_ids = ore_ids or set()
        self.hide_ores = True  # fair play: deliberately not configurable from the CLI
        self.reader = WorldReader(self.world_dir)
        self._claims: Claims | None = None
        self._claims_at = 0.0

    # ------------------------------------------------------------ helpers
    @property
    def claims(self) -> Claims:
        if self._claims is None or time.time() - self._claims_at > CLAIMS_TTL_S:
            self._claims = Claims(self.world_dir, self.own_team)
            self._claims_at = time.time()
        return self._claims

    def _view(self, block: dict) -> dict:
        if self.hide_ores and is_ore(block.get("id"), self.ore_ids):
            return {"id": "hidden:ore", "known": True, "hidden": True}
        return block

    def file_age_seconds(self, dimension: str, x: int, z: int) -> float | None:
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

    def _chunk(self, dimension: str, cx: int, cz: int):
        try:
            return self.reader.chunk(dimension, cx, cz)
        except (NBTError, OSError):
            return None

    # -------------------------------------------------------------- tools
    def describe(self) -> dict:
        return {"world_dir": self.world_dir, "world_readable": os.path.isdir(self.world_dir),
                "own_team": self.own_team, "ores_hidden": self.hide_ores,
                "limits": {"surface_side": MAX_SURFACE_SIDE, "scan_volume": MAX_SCAN_VOLUME,
                           "claims_side": MAX_CLAIM_SIDE, "path_span": MAX_PATH_SPAN},
                "freshness": "reads the save files; the game writes them on autosave (about every 5 min)"}

    def block_at(self, dimension: str, x: int, y: int, z: int) -> dict:
        out = self._view(self._block(dimension, x, y, z))
        return dict(out, pos=[x, y, z], claim=self.claims.at_block(dimension, x, z),
                    file_age_seconds=self.file_age_seconds(dimension, x, z))

    def block_entity(self, dimension: str, x: int, y: int, z: int) -> dict:
        try:
            be = self.reader.block_entity(dimension, x, y, z)
        except (NBTError, OSError) as exc:
            return {"found": False, "reason": f"unreadable chunk: {exc}"}
        if be is None:
            return {"found": False, "pos": [x, y, z]}
        out = {"found": True, "pos": [x, y, z], "file_age_seconds": self.file_age_seconds(dimension, x, z)}
        if self.claims.foreign(dimension, x >> 4, z >> 4):
            out["block_entity"] = {"id": be.get("id")}
            out["hidden"] = "inside another team's claim; contents not shown"
        elif has_unopened_loot(be):
            out["block_entity"] = {"id": be.get("id")}
            out["hidden"] = "unopened loot container; contents not shown"
        else:
            out["block_entity"] = summarize_block_entity(be)
        return out

    def surface(self, dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict:
        if abs(x1 - x0) >= MAX_SURFACE_SIDE or abs(z1 - z0) >= MAX_SURFACE_SIDE:
            raise PolicyError(f"surface area limited to {MAX_SURFACE_SIDE}x{MAX_SURFACE_SIDE}")
        xs = range(min(x0, x1), max(x0, x1) + 1)
        zs = range(min(z0, z1), max(z0, z1) + 1)
        palette: list[str] = []
        heights, ids = [], []
        for z in zs:
            hrow, irow = [], []
            for x in xs:
                chunk = self._chunk(dimension, x >> 4, z >> 4)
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
        box = Box(a, b)
        if box.volume() > MAX_SCAN_VOLUME:
            raise PolicyError(f"scan volume limited to {MAX_SCAN_VOLUME} blocks (64x64x64)")
        if is_oracle(block_id, self.ore_ids):
            raise PolicyError("searching for ores, spawners, loot containers or structure markers is "
                              "not allowed (fair play); explore with the turtles' own scanners")
        limit = max(1, min(int(limit), MAX_RESULTS))
        found, unknown_chunks, skipped = [], 0, 0
        for cx in range(box.min[0] >> 4, (box.max[0] >> 4) + 1):
            for cz in range(box.min[2] >> 4, (box.max[2] >> 4) + 1):
                if self.claims.foreign(dimension, cx, cz):
                    skipped += 1
                    continue
                chunk = self._chunk(dimension, cx, cz)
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
                                if chunk.block(x, y, z)["id"] != block_id:
                                    continue
                                if has_unopened_loot(chunk.block_entities.get((x, y, z))):
                                    continue
                                found.append([x, y, z])
                                if len(found) >= limit:
                                    return {"block": block_id, "positions": found, "truncated": True,
                                            "unknown_chunks": unknown_chunks, "foreign_claim_chunks_skipped": skipped}
        return {"block": block_id, "positions": found, "truncated": False,
                "unknown_chunks": unknown_chunks, "foreign_claim_chunks_skipped": skipped}

    def claims_in(self, dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict:
        if abs(x1 - x0) > MAX_CLAIM_SIDE or abs(z1 - z0) > MAX_CLAIM_SIDE:
            raise PolicyError(f"claim query limited to {MAX_CLAIM_SIDE} blocks per side")
        rows = self.claims.in_box(dimension, x0, z0, x1, z1)
        return {"dimension": dimension, "claimed_chunks": rows[:MAX_RESULTS], "n": len(rows),
                "errors": self.claims.errors[:10]}

    def plan_path(self, dimension: str, start: list[int], goal: list[int], allow_dig: bool = True,
                  avoid_fluids: bool = False) -> dict:
        """Weighted A* over 6-neighbour moves near the start-goal line.

        Cost: move 1, dig 3. Never enters block entities, protected blocks, blocks in
        chunks claimed by another team, or chunks that were never saved.
        """
        s, g = tuple(map(int, start)), tuple(map(int, goal))
        if len(s) != 3 or len(g) != 3:
            raise ValueError("start and goal must be [x, y, z]")
        if any(abs(s[i] - g[i]) > MAX_PATH_SPAN for i in range(3)):
            raise PolicyError(f"start and goal must be within {MAX_PATH_SPAN} blocks per axis; plan in legs")
        area = Box([min(s[i], g[i]) - SEARCH_MARGIN for i in range(3)],
                   [max(s[i], g[i]) + SEARCH_MARGIN for i in range(3)])
        cache: dict[tuple, float | None] = {}

        def cost(p: tuple) -> float | None:
            if p in cache:
                return cache[p]
            c: float | None
            if not area.contains(p) or self.claims.foreign(dimension, p[0] >> 4, p[2] >> 4):
                c = None
            else:
                blk = self._block(dimension, *p)
                bid = blk.get("id")
                if not blk.get("known") or blk.get("out_of_world") or "block_entity" in blk:
                    c = None  # unknown, outside build height, or someone's chest/machine
                elif bid in AIR:
                    c = 1.0
                elif bid in FLUIDS:
                    c = None if avoid_fluids else 1.0
                elif not allow_dig or bid in PROTECTED:
                    c = None
                else:
                    c = 3.0
            cache[p] = c
            return c

        def h(p: tuple) -> float:
            # Weighted (inadmissible) heuristic: slightly longer paths, much smaller search.
            return HEURISTIC_WEIGHT * (abs(p[0] - g[0]) + abs(p[1] - g[1]) + abs(p[2] - g[2]))

        if g != s and cost(g) is None:
            return {"found": False, "reason": "goal block is not enterable (protected, block entity, "
                                              "other team's claim, unknown chunk, or dig disallowed)"}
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
            return {"found": False, "reason": "no path found near the start-goal line", "expansions": expansions}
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
                "expansions": expansions, "file_age_seconds": self.file_age_seconds(dimension, s[0], s[2]),
                "caveat": "planned on the last autosave; re-check with turtle.inspect() before digging."}
