import os
import shutil

import pytest

from turtlebridge.world import anvil, nbt
from turtlebridge.world.anvil import WorldReader, region_dir
from turtlebridge.world.claims import Claims
from turtlebridge.world.service import PolicyError, WorldService
from conftest import make_chunk, terrain, write_region

OW = "minecraft:overworld"


def test_snbt_ftb_style():
    doc = nbt.read_snbt('{\n\tid: "abc"\n\tn: 5L\n\tf: 0.5d\n\tb: 1b\n\tok: true\n'
                        '\tranks: { 3c209549-11a2: "owner" }\n\tlist: [ { x: -1, z: 2 } { x: 3, z: 4 } ]\n'
                        '\tarr: [I; 1, 2]\n\t"quoted:key": minecraft:stone\n}')
    assert doc["id"] == "abc" and doc["n"] == 5 and doc["f"] == 0.5 and doc["b"] == 1 and doc["ok"] is True
    assert doc["ranks"] == {"3c209549-11a2": "owner"}
    assert doc["list"] == [{"x": -1, "z": 2}, {"x": 3, "z": 4}]
    assert doc["arr"] == [1, 2]
    assert doc["quoted:key"] == "minecraft:stone"
    with pytest.raises(nbt.NBTError):
        nbt.read_snbt("{ a: ")


def test_binary_nbt_rejects_garbage():
    with pytest.raises(nbt.NBTError):
        nbt.read_nbt(b"\x0a\x00\x00\x09\x01\x7f\xff\xff\xff")  # list with absurd length
    with pytest.raises(nbt.NBTError):
        nbt.read_nbt(b"\x01\x00\x00")


def test_region_dirs():
    assert region_dir("/w", OW) == "/w/region"
    assert region_dir("/w", "minecraft:the_nether") == "/w/DIM-1/region"
    assert region_dir("/w", "allthemodium:mining") == "/w/dimensions/allthemodium/mining/region"
    with pytest.raises(ValueError):
        region_dir("/w", "../../etc:passwd")


def test_anvil_blocks_heightmap_block_entities(world_dir):
    r = WorldReader(world_dir)
    assert r.block(OW, 0, -64, 0)["id"] == "minecraft:bedrock"
    assert r.block(OW, 3, 30, 3)["id"] == "minecraft:stone"
    assert r.block(OW, 5, 10, 5)["id"] == "minecraft:diamond_ore"
    assert r.block(OW, 3, 60, 3)["id"] == "minecraft:dirt"
    assert r.block(OW, 3, 61, 3)["id"] == "minecraft:air"
    assert r.block(OW, 16 + 8, 65, 0)["id"] == "minecraft:stone"  # wall in chunk (1, 0)
    assert r.block(OW, 100, 60, 100)["known"] is False             # chunk never generated
    assert r.block(OW, 3, 400, 3)["out_of_world"] is True          # above build height
    chunk = r.chunk(OW, 0, 0)
    assert chunk.top_y(0, 0) == 60 and chunk.top_y(8, 0) == 70
    assert r.block(OW, 2, 61, 2)["block_entity"] == "minecraft:chest"


def test_live_file_rewrite_refreshes_cache(world_dir):
    """The game rewrites region files; a changed file must not be served from cache."""
    r = WorldReader(world_dir)
    assert r.block(OW, 3, 61, 3)["id"] == "minecraft:air"
    path = os.path.join(world_dir, "region", "r.0.0.mca")
    st = os.stat(path)
    write_region(path, {(0, 0): make_chunk(0, 0, lambda x, y, z: "minecraft:glass" if y == 61 else terrain(x, y, z))})
    os.utime(path, ns=(st.st_atime_ns, st.st_mtime_ns + 10**9))
    assert r.block(OW, 3, 61, 3)["id"] == "minecraft:glass"


def test_torn_read_is_retried(world_dir, monkeypatch):
    real = anvil._read_chunk_once
    calls = {"n": 0}

    def flaky(path, cx, cz):
        calls["n"] += 1
        if calls["n"] == 1:
            raise nbt.NBTError("chunk payload truncated")
        return real(path, cx, cz)
    monkeypatch.setattr(anvil, "_read_chunk_once", flaky)
    monkeypatch.setattr(anvil, "RETRY_SLEEP_S", 0)
    assert WorldReader(world_dir).block(OW, 3, 60, 3)["id"] == "minecraft:dirt"
    assert calls["n"] == 2


def test_torn_chunk_reported_not_fatal(world_dir, monkeypatch):
    monkeypatch.setattr(anvil, "RETRY_SLEEP_S", 0)
    path = os.path.join(world_dir, "region", "r.0.0.mca")
    with open(path, "r+b") as fh:          # simulate a half-written chunk in the test's own file
        fh.seek(2 * 4096 + 5)
        fh.write(b"\x00" * 64)
    w = WorldService(world_dir, "team-own")
    out = w.block_at(OW, 3, 60, 3)
    assert out["known"] is False and "unreadable" in out["reason"]


def test_claims(world_dir):
    c = Claims(world_dir, own_team="team-own")
    assert c.at_block(OW, 5, 5)["own_team"] is True
    other = c.at_block(OW, 20, 5)
    assert other["own_team"] is False and other["team_name"] == "Neighbours" and other["force_loaded"]
    assert c.at_block(OW, 40, 5) == {"claimed": False, "chunk": [2, 0]}
    assert c.foreign(OW, 1, 0) and not c.foreign(OW, 0, 0)
    assert not c.errors


def svc(world_dir):
    return WorldService(world_dir, "team-own", ore_ids={"mod:shiny_ore"})


def test_any_dimension_any_position_no_region_gate(world_dir):
    w = svc(world_dir)
    assert w.block_at(OW, 5000, 60, -5000)["known"] is False
    assert w.block_at("allthemodium:mining", 0, 60, 0)["known"] is False
    assert w.block_at(OW, 3, 60, 3)["id"] == "minecraft:dirt"


def test_ores_always_hidden_and_no_oracles(world_dir):
    w = svc(world_dir)
    assert w.block_at(OW, 5, 10, 5)["id"] == "hidden:ore"
    for oracle in ("minecraft:diamond_ore", "mod:shiny_ore", "minecraft:ancient_debris", "minecraft:spawner",
                   "minecraft:trial_spawner", "lootr:lootr_chest", "minecraft:suspicious_sand",
                   "somemod:dungeon_spawner"):
        with pytest.raises(PolicyError):
            w.find_blocks(OW, [0, 0, 0], [15, 70, 15], oracle)
    assert w.surface(OW, 0, 0, 15, 15)["palette"].count("hidden:ore") == 0  # ore is underground anyway


def test_loot_and_foreign_contents_hidden(world_dir):
    w = svc(world_dir)
    own = w.block_entity(OW, 2, 61, 2)
    assert own["block_entity"]["items"][0] == {"slot": 0, "id": "minecraft:coal", "count": 12}
    loot = w.block_entity(OW, 4, 61, 4)
    assert "items" not in loot["block_entity"] and "unopened loot" in loot["hidden"]
    foreign = w.block_entity(OW, 18, 61, 2)
    assert "items" not in foreign["block_entity"] and "another team" in foreign["hidden"]
    found = w.find_blocks(OW, [0, 61, 0], [31, 61, 15], "minecraft:chest")
    assert found["positions"] == [[2, 61, 2]]        # loot chest and foreign chunk excluded
    assert found["foreign_claim_chunks_skipped"] == 1


def test_size_limits(world_dir):
    w = svc(world_dir)
    with pytest.raises(PolicyError):
        w.surface(OW, 0, 0, 100, 0)
    with pytest.raises(PolicyError):
        w.find_blocks(OW, [0, -64, 0], [64, 64, 64], "minecraft:dirt")
    with pytest.raises(PolicyError):
        w.claims_in(OW, 0, 0, 5000, 0)
    with pytest.raises(PolicyError):
        w.plan_path(OW, [0, 61, 0], [1000, 61, 0])
    found = w.find_blocks(OW, [0, 60, 0], [15, 61, 15], "minecraft:dirt", limit=5)
    assert len(found["positions"]) == 5 and found["truncated"]
    surf = w.surface(OW, 6, 0, 9, 1)
    assert surf["heights"][0] == [60, 60, 70, 60]


def test_plan_path_rules(world_dir):
    w = svc(world_dir)
    p = w.plan_path(OW, [2, 61, 0], [12, 61, 0], allow_dig=False)   # walk through the wall gap
    assert p["found"] and p["digs"] == 0 and p["steps"] == 16
    p2 = w.plan_path(OW, [2, 61, 0], [12, 61, 0], allow_dig=True)
    assert p2["found"] and p2["steps"] <= 16
    assert w.plan_path(OW, [2, 61, 0], [2, -64, 0])["found"] is False   # bedrock
    assert w.plan_path(OW, [2, 61, 0], [20, 61, 0])["found"] is False   # other team's claim
    assert w.plan_path(OW, [2, 61, 0], [2, 316, 0])["found"] is True     # top of build height reachable
    assert w.plan_path(OW, [2, 300, 0], [2, 325, 0])["found"] is False   # above build height
    around = w.plan_path(OW, [1, 61, 2], [3, 61, 2], allow_dig=True)   # never dig the chest
    assert around["found"] and around["steps"] > 2


def test_world_dir_untouched_by_queries(world_dir, tmp_path):
    """Belt and braces next to test_no_writes: file bytes are identical after heavy use."""
    before = {}
    for root, _, files in os.walk(world_dir):
        for f in files:
            p = os.path.join(root, f)
            before[p] = (open(p, "rb").read(), os.stat(p).st_mtime_ns)
    w = svc(world_dir)
    w.surface(OW, 0, 0, 31, 15)
    w.find_blocks(OW, [0, 0, 0], [31, 70, 15], "minecraft:stone", limit=200)
    w.plan_path(OW, [2, 61, 0], [12, 61, 0])
    w.claims_in(OW, -100, -100, 100, 100)
    for p, (data, mtime) in before.items():
        assert open(p, "rb").read() == data and os.stat(p).st_mtime_ns == mtime
    assert shutil.disk_usage(world_dir)  # dir still there
