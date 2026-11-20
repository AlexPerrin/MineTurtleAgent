"""Read blocks, heightmaps and block entities from the LIVE Anvil region files, read-only.

Format (MC 1.18+ / 1.21.1): region r.<rx>.<rz>.mca, 4 KiB header of 1024
chunk locations; each chunk is length + compression byte + zlib NBT. Chunk NBT
has 'sections' (Y, block_states{palette, data}), 'Heightmaps', 'block_entities',
'yPos' and 'Status'. Paletted data does not span longs (since 1.16).

The running server rewrites region files in place. We only ever open them 'rb'
(no locks, no writes), retry a chunk a few times if a read looks torn, refresh the
cache when a region file's mtime/size changes, and otherwise report the chunk as
unreadable instead of failing.
"""

from __future__ import annotations

import gzip
import os
import struct
import time
import zlib
from collections import OrderedDict
from typing import Any

from .nbt import NBTError, read_nbt

MAX_CHUNK_BYTES = 8 * 1024 * 1024
CHUNK_CACHE = 256
READ_RETRIES = 3
RETRY_SLEEP_S = 0.05
AIR = {"minecraft:air", "minecraft:cave_air", "minecraft:void_air"}


def region_dir(world_dir: str, dimension: str) -> str:
    """Where a dimension's region files live inside a world save."""
    if dimension == "minecraft:overworld":
        return os.path.join(world_dir, "region")
    if dimension == "minecraft:the_nether":
        return os.path.join(world_dir, "DIM-1", "region")
    if dimension == "minecraft:the_end":
        return os.path.join(world_dir, "DIM1", "region")
    ns, _, path = dimension.partition(":")
    if not ns or not path or ".." in dimension or "/" in ns:
        raise ValueError(f"bad dimension id {dimension!r}")
    return os.path.join(world_dir, "dimensions", ns, *path.split("/"), "region")


def _decompress(kind: int, payload: bytes) -> bytes:
    try:
        return _decompress_raw(kind, payload)
    except (zlib.error, EOFError, OSError) as exc:  # torn or corrupt payload
        raise NBTError(f"cannot decompress chunk: {exc}") from exc


def _decompress_raw(kind: int, payload: bytes) -> bytes:
    if kind == 2:
        d = zlib.decompressobj()
        out = d.decompress(payload, MAX_CHUNK_BYTES)
        if d.unconsumed_tail:
            raise NBTError("chunk too large")
        return out
    if kind == 1:
        out = gzip.decompress(payload)
        if len(out) > MAX_CHUNK_BYTES:
            raise NBTError("chunk too large")
        return out
    if kind == 3:
        return payload
    raise NBTError(f"unsupported chunk compression {kind}")


def read_chunk_nbt(region_path: str, cx: int, cz: int) -> dict | None:
    """Raw chunk NBT, or None if the chunk was never saved. Retries torn reads."""
    for attempt in range(READ_RETRIES):
        try:
            return _read_chunk_once(region_path, cx, cz)
        except NBTError:
            if attempt == READ_RETRIES - 1:
                raise
            time.sleep(RETRY_SLEEP_S)
    return None


def _read_chunk_once(region_path: str, cx: int, cz: int) -> dict | None:
    if not os.path.isfile(region_path):
        return None
    with open(region_path, "rb") as fh:
        header = fh.read(4096)
        if len(header) < 4096:
            return None
        i = 4 * ((cx & 31) + (cz & 31) * 32)
        loc = int.from_bytes(header[i:i + 3], "big")
        sectors = header[i + 3]
        if loc == 0 or sectors == 0:
            return None
        fh.seek(loc * 4096)
        head = fh.read(5)
        if len(head) < 5:
            raise NBTError("chunk header truncated")
        length, kind = struct.unpack(">IB", head)
        if kind & 0x80:
            raise NBTError("chunk stored in external .mcc file (not supported)")
        if length < 1 or length > sectors * 4096:
            raise NBTError("bad chunk length")
        payload = fh.read(length - 1)
        if len(payload) != length - 1:
            raise NBTError("chunk payload truncated")
    return read_nbt(_decompress(kind, payload))


def _unsigned(v: int) -> int:
    return v & 0xFFFFFFFFFFFFFFFF


def _packed(data: list[int], index: int, bits: int) -> int:
    per_long = 64 // bits
    word = _unsigned(data[index // per_long])
    return (word >> ((index % per_long) * bits)) & ((1 << bits) - 1)


class Chunk:
    def __init__(self, nbt: dict):
        self.nbt = nbt
        self.status = nbt.get("Status", "")
        self.min_section = nbt.get("yPos", -4)
        self.sections = {s.get("Y"): s for s in nbt.get("sections", [])}
        self.block_entities = {}
        for be in nbt.get("block_entities", []):
            try:
                self.block_entities[(be["x"], be["y"], be["z"])] = be
            except (KeyError, TypeError):
                continue

    @property
    def min_y(self) -> int:
        return self.min_section * 16

    def block(self, x: int, y: int, z: int) -> dict:
        sec = self.sections.get(y >> 4)
        if sec is None:
            # 1.18+ saves store every section of the build height, so a missing one is
            # above/below the world: never treat it as open air.
            return {"id": "minecraft:void_air", "out_of_world": True}
        states = sec.get("block_states") or {}
        palette = states.get("palette") or [{"Name": "minecraft:air"}]
        data = states.get("data")
        if not data or len(palette) == 1:
            entry = palette[0]
        else:
            bits = max(4, (len(palette) - 1).bit_length())
            idx = ((y & 15) * 16 + (z & 15)) * 16 + (x & 15)
            p = _packed(data, idx, bits)
            if p >= len(palette):
                raise NBTError("palette index out of range")
            entry = palette[p]
        out = {"id": entry.get("Name", "?")}
        if entry.get("Properties"):
            out["properties"] = entry["Properties"]
        return out

    def top_y(self, x: int, z: int, kind: str = "WORLD_SURFACE") -> int | None:
        """Y of the highest block matching the heightmap kind, or None if absent."""
        hm = (self.nbt.get("Heightmaps") or {}).get(kind)
        if not hm:
            return None
        # 256 values packed without spanning longs; find the bit width that gives len(hm) longs
        # (9 bits -> 37 longs for a 384-high world).
        bits = next((b for b in range(1, 17) if -(-256 // (64 // b)) == len(hm)), None)
        if bits is None:
            return None
        v = _packed(hm, (z & 15) * 16 + (x & 15), bits)
        return v + self.min_y - 1


class WorldReader:
    """Read-only access to a world save, with a small chunk cache keyed on file mtime/size."""

    def __init__(self, world_dir: str):
        self.world_dir = os.path.abspath(world_dir)
        self._cache: OrderedDict[tuple, Chunk | None] = OrderedDict()

    def chunk(self, dimension: str, cx: int, cz: int) -> Chunk | None:
        path = os.path.join(region_dir(self.world_dir, dimension), f"r.{cx >> 5}.{cz >> 5}.mca")
        try:
            st = os.stat(path)
            version = (st.st_mtime_ns, st.st_size)
        except OSError:
            version = None
        key = (dimension, cx, cz, version)
        if key in self._cache:
            self._cache.move_to_end(key)
            return self._cache[key]
        nbt = read_chunk_nbt(path, cx, cz) if version else None
        chunk = Chunk(nbt) if nbt is not None else None
        self._cache[key] = chunk
        if len(self._cache) > CHUNK_CACHE:
            self._cache.popitem(last=False)
        return chunk

    def block(self, dimension: str, x: int, y: int, z: int) -> dict:
        chunk = self.chunk(dimension, x >> 4, z >> 4)
        if chunk is None:
            return {"id": None, "known": False, "reason": "chunk not generated or not in copy"}
        out = chunk.block(x, y, z)
        out["known"] = True
        if (x, y, z) in chunk.block_entities:
            out["block_entity"] = chunk.block_entities[(x, y, z)].get("id")
        return out

    def block_entity(self, dimension: str, x: int, y: int, z: int) -> dict | None:
        chunk = self.chunk(dimension, x >> 4, z >> 4)
        if chunk is None:
            return None
        return chunk.block_entities.get((x, y, z))


def summarize_block_entity(be: dict) -> dict[str, Any]:
    """Compact, size-bounded view of a block entity: id, items, energy-like numbers."""
    out: dict[str, Any] = {"id": be.get("id")}
    items = be.get("Items")
    if isinstance(items, list):
        out["items"] = [
            {"slot": it.get("Slot"), "id": it.get("id"), "count": it.get("count", it.get("Count", 1))}
            for it in items[:128] if isinstance(it, dict)
        ]
    numbers = {}
    for k, v in be.items():
        if isinstance(v, (int, float)) and not isinstance(v, bool) and k not in ("x", "y", "z"):
            numbers[k] = v
        elif isinstance(v, dict) and any(w in k.lower() for w in ("energy", "battery", "power")):
            numbers[k] = {kk: vv for kk, vv in v.items() if isinstance(vv, (int, float))}
    if numbers:
        out["numbers"] = dict(list(numbers.items())[:32])
    out["keys"] = sorted(be.keys())[:64]
    return out
