"""Fixtures: a tiny data dir, a synthetic world save, config and snapshot files.

Nothing here needs a game server or network.
"""

from __future__ import annotations

import json
import os
import struct
import zlib

import pytest

REPO_DATA = os.path.normpath(os.path.join(os.path.dirname(__file__), "..", "..", "data"))


# ----------------------------------------------------------------- tiny data
RECIPE_INDEX = {
    "_meta": {"n_recipes": 6, "n_outputs_indexed": 4, "n_tags": 3},
    "index": {
        "mod:gear": [
            {"recipe_id": "mod:gear", "type": "minecraft:crafting_shaped",
             "ingredients": [{"item": "mod:plate", "count": 4}, {"tag": "c:ingots/iron", "count": 1}],
             "result_count": 1, "src": "jar:mod.jar"},
            {"recipe_id": "mod:gear_press", "type": "mod:press",
             "ingredients": [{"item": "mod:plate", "count": 2}], "result_count": 1,
             "extra": {"energy": 4000, "conditions": json.dumps([{"type": "neoforge:mod_loaded", "modid": "x"}])},
             "flags": ["conditional", "condition_unevaluated"], "src": "jar:mod.jar"},
            {"recipe_id": "mod:gear_old", "type": "minecraft:crafting_shaped",
             "ingredients": [{"item": "minecraft:stick"}], "result_count": 1, "src": "jar:mod.jar",
             "removed_by_kubejs": True},
        ],
        "mod:plate": [
            {"recipe_id": "mod:plate", "type": "minecraft:crafting_shapeless",
             "ingredients": [{"item": "minecraft:iron_ingot", "count": 2}], "result_count": 2, "src": "jar:mod.jar"},
        ],
        "mod:loop_a": [{"recipe_id": "mod:loop_a", "type": "minecraft:crafting_shapeless",
                        "ingredients": [{"item": "mod:loop_b"}], "result_count": 1, "src": "x"}],
        "mod:loop_b": [{"recipe_id": "mod:loop_b", "type": "minecraft:crafting_shapeless",
                        "ingredients": [{"item": "mod:loop_a"}, {"fluid": "minecraft:water", "count": 1000}],
                        "result_count": 1, "src": "x"}],
    },
    "tags": {"c:ingots/iron": ["minecraft:iron_ingot"], "c:ingots": ["#c:ingots/iron", "mod:tin_ingot"],
             "c:ores": ["mod:shiny_ore", "minecraft:diamond_ore"]},
    "kubejs_removals": [], "kubejs_replacements": [], "overridden": {},
}
LOOT_INDEX = {
    "items": {"mod:heart": ["mod:entities/boss", "mod:chests/vault", "mod:blocks/heart_block"]},
    "hostilenetworks_data_models": {
        "hostilenetworks:boss": {"jar": {"entity": "mod:boss", "fabricator_drops": [{"id": "mod:heart", "count": 3}]}}},
    "loot_modifiers": [{"file": "jar:x!data/x/loot_modifiers/a.json", "item": "mod:heart", "table": "minecraft:entities/zombie"}],
}
CLOSURE = {
    "_meta": {"guesses": ["test guess"]},
    "routes": {
        "A": {"label": "A: test", "root": {"recipe": "A: test", "inputs": [{"id": "mod:gear", "count": 2}]},
              "n_nodes": 3, "nodes": {
                  "mod:gear": {"id": "mod:gear", "recipe": "mod:gear", "method": "grid", "turtle": "ok", "total_demand": 2},
                  "mod:heart": {"id": "mod:heart", "recipe": None, "method": "boss_drop", "turtle": "blocked",
                                "source": {"basis": "boss only"}, "total_demand": 1},
                  "mod:dust": {"id": "mod:dust", "method": "machine:mod:press", "turtle": "hard", "total_demand": 5}}},
    },
}
RAW_TOTALS = {"A": {"leaf_totals": {"raw": {"minecraft:iron_ingot": 8.0, "minecraft:stick": 1.0}}}}


@pytest.fixture
def data_dir(tmp_path):
    d = tmp_path / "data"
    d.mkdir()
    for name, doc in (("recipe_index.json", RECIPE_INDEX), ("loot_index.json", LOOT_INDEX),
                      ("atm_star_closure.json", CLOSURE), ("atm_star_raw_totals.json", RAW_TOTALS)):
        (d / name).write_text(json.dumps(doc))
    return str(d)


@pytest.fixture
def config_dir(tmp_path):
    d = tmp_path / "config"
    (d / "Advancedperipherals").mkdir(parents=True)
    (d / "computercraft-server.toml").write_text(
        '[http]\nenabled = true\nwebsocket_enabled = true\nmax_websockets = 4\n'
        '[[http.rules]]\nhost = "$private"\naction = "deny"\n'
        '[[http.rules]]\nhost = "*"\naction = "allow"\n'
        '[turtle]\nneed_fuel = true\nnormal_fuel_limit = 20000\nadvanced_fuel_limit = 100000\n')
    (d / "Advancedperipherals" / "world.toml").write_text("[World]\ngivePlayerBookOnJoin = false\n")
    (d / "notes.txt").write_text("not toml")
    (d / "othermod-server.toml").write_text('secret_key = "must-not-be-exposed"\n')
    (d / "Othermod").mkdir()
    (d / "Othermod" / "x.toml").write_text('a = 1\n')
    return str(d)


# ------------------------------------------------------------- NBT writer (test-only)
def _nbt_payload(value, tag):
    if tag == 1:
        return struct.pack(">b", value)
    if tag == 3:
        return struct.pack(">i", value)
    if tag == 8:
        b = value.encode()
        return struct.pack(">H", len(b)) + b
    if tag == 10:
        out = b""
        for k, (t, v) in value.items():
            kb = k.encode()
            out += struct.pack(">bH", t, len(kb)) + kb + _nbt_payload(v, t)
        return out + b"\x00"
    if tag == 9:
        inner, items = value
        return struct.pack(">bi", inner if items else 0, len(items)) + b"".join(_nbt_payload(i, inner) for i in items)
    if tag == 12:
        return struct.pack(">i", len(value)) + struct.pack(f">{len(value)}q", *value)
    raise ValueError(tag)


def nbt_root(compound):
    return struct.pack(">bH", 10, 0) + _nbt_payload(compound, 10)


def pack_longs(values, bits):
    per = 64 // bits
    longs = []
    for i in range(0, len(values), per):
        word = 0
        for j, v in enumerate(values[i:i + per]):
            word |= v << (j * bits)
        if word >= 1 << 63:
            word -= 1 << 64
        longs.append(word)
    return longs


def make_chunk(cx, cz, column_fn, block_entities=()):
    """column_fn(x, y, z) -> block id for local coords; world height -64..319."""
    sections = []
    for sy in range(-4, 20):
        ids = [column_fn(x, sy * 16 + y, z) for y in range(16) for z in range(16) for x in range(16)]
        palette = sorted(set(ids))
        pal_nbt = [{"Name": (8, p)} for p in palette]
        states = {"palette": (9, (10, pal_nbt))}
        if len(palette) > 1:
            bits = max(4, (len(palette) - 1).bit_length())
            states["data"] = (12, pack_longs([palette.index(i) for i in ids], bits))
        sections.append({"Y": (1, sy), "block_states": (10, states)})
    heights = []
    for z in range(16):
        for x in range(16):
            top = max((y for y in range(-64, 320) if column_fn(x, y, z) != "minecraft:air"), default=-65)
            heights.append(top + 1 + 64)
    bes = []
    for be in block_entities:
        tag = {"id": (8, be["id"]), "x": (3, be["x"]), "y": (3, be["y"]), "z": (3, be["z"]),
               "Items": (9, (10, [{"Slot": (1, 0), "id": (8, "minecraft:coal"), "count": (3, 12)}]))}
        if be.get("loot"):
            tag["LootTable"] = (8, "minecraft:chests/simple_dungeon")
        bes.append(tag)
    root = {"DataVersion": (3, 3955), "xPos": (3, cx), "zPos": (3, cz), "yPos": (3, -4),
            "Status": (8, "minecraft:full"), "sections": (9, (10, sections)),
            "Heightmaps": (10, {"WORLD_SURFACE": (12, pack_longs(heights, 9))}),
            "block_entities": (9, (10, bes))}
    return nbt_root(root)


def write_region(path, chunks):
    """chunks: {(cx, cz): nbt_bytes} for chunks inside one region."""
    header = bytearray(8192)
    body = b""
    sector = 2
    for (cx, cz), raw in chunks.items():
        data = zlib.compress(raw)
        blob = struct.pack(">IB", len(data) + 1, 2) + data
        blob += b"\x00" * (-len(blob) % 4096)
        n = len(blob) // 4096
        i = 4 * ((cx & 31) + (cz & 31) * 32)
        header[i:i + 3] = sector.to_bytes(3, "big")
        header[i + 3] = n
        body += blob
        sector += n
    with open(path, "wb") as fh:
        fh.write(bytes(header) + body)


def terrain(x, y, z):
    """Flat test world: bedrock -64, stone to 59, dirt 60, air above. Ore at local (5,10,5).
    A stone wall at local x == 8 from y 61..70 except a gap at local z == 3.
    Chests at local (2,61,2) and (4,61,4); a spawner at local (6,61,12)."""
    if (x, y, z) in ((2, 61, 2), (4, 61, 4)):
        return "minecraft:chest"
    if (x, y, z) == (6, 61, 12):
        return "minecraft:spawner"
    if y == -64:
        return "minecraft:bedrock"
    if (x, y, z) == (5, 10, 5):
        return "minecraft:diamond_ore"
    if y < 60:
        return "minecraft:stone"
    if y == 60:
        return "minecraft:dirt"
    if x == 8 and 61 <= y <= 70 and z != 3:
        return "minecraft:stone"
    return "minecraft:air"


@pytest.fixture
def world_dir(tmp_path):
    w = tmp_path / "world"
    (w / "region").mkdir(parents=True)
    chunks = {
        (0, 0): make_chunk(0, 0, terrain, block_entities=[
            {"id": "minecraft:chest", "x": 2, "y": 61, "z": 2},
            {"id": "minecraft:chest", "x": 4, "y": 61, "z": 4, "loot": True}]),
        (1, 0): make_chunk(1, 0, terrain, block_entities=[{"id": "minecraft:chest", "x": 18, "y": 61, "z": 2}]),
    }
    write_region(w / "region" / "r.0.0.mca", chunks)
    (w / "ftbchunks").mkdir()
    (w / "ftbchunks" / "team-own.snbt").write_text(
        '{\n\tchunks: {\n\t\t"minecraft:overworld": [\n\t\t\t{ x: 0, z: 0, time: 1L }\n\t\t]\n\t}\n}\n')
    (w / "ftbchunks" / "team-other.snbt").write_text(
        '{\n\tmax_claim_chunks: 500\n\tchunks: {\n\t\t"minecraft:overworld": [\n'
        '\t\t\t{ x: 1, z: 0, time: 2L, force_loaded: 3L }\n\t\t]\n\t}\n}\n')
    (w / "ftbteams" / "party").mkdir(parents=True)
    (w / "ftbteams" / "party" / "team-other.snbt").write_text(
        '{\n\tid: "team-other"\n\tranks: {\n\t\t3c209549-11a2-4fa6-a5a2-1b3c54663bae: "owner"\n\t}\n'
        '\tproperties: {\n\t\t"ftbteams:display_name": "Neighbours"\n\t}\n}\n')
    return str(w)


@pytest.fixture
def snapshot_dir(tmp_path):
    d = tmp_path / "snapshots"
    d.mkdir()
    sample = os.path.join(os.path.dirname(__file__), "..", "schema", "server_snapshot.sample.json")
    with open(sample) as fh:
        (d / "server_snapshot.json").write_text(fh.read())
    (d / "recipe_ids.json").write_text(json.dumps({"ids": ["mod:gear", "mod:plate"]}))
    return str(d)
