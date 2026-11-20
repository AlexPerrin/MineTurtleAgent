import pytest

from turtlebridge.world import nbt
from turtlebridge.world.anvil import WorldReader, region_dir
from turtlebridge.world.claims import Claims
from turtlebridge.world.service import PolicyError, WorldService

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
    assert r.block(OW, 100, 60, 100)["known"] is False             # chunk not in the copy
    chunk = r.chunk(OW, 0, 0)
    assert chunk.top_y(0, 0) == 60 and chunk.top_y(8, 0) == 70
    assert r.block(OW, 2, 61, 2)["block_entity"] == "minecraft:chest"


def test_claims(world_dir):
    c = Claims(world_dir, own_team="team-own")
    assert c.at_block(OW, 5, 5)["own_team"] is True
    other = c.at_block(OW, 20, 5)
    assert other["own_team"] is False and other["team_name"] == "Neighbours" and other["force_loaded"]
    assert c.at_block(OW, 40, 5) == {"claimed": False, "chunk": [2, 0]}
    assert c.foreign(OW, 1, 0) and not c.foreign(OW, 0, 0)
    assert not c.errors


def make_service(policy_file):
    return WorldService.from_file(policy_file, ore_ids={"mod:shiny_ore"})


def test_region_policy_and_ore_hiding(policy_file):
    w = make_service(policy_file)
    assert w.block_at(OW, 5, 10, 5)["id"] == "hidden:ore"
    assert w.block_at(OW, 3, 60, 3)["id"] == "minecraft:dirt"
    with pytest.raises(PolicyError):
        w.block_at(OW, 40, 60, 3)        # outside the region
    with pytest.raises(PolicyError):
        w.block_at("minecraft:the_nether", 3, 60, 3)
    with pytest.raises(PolicyError):
        w.find_blocks(OW, [0, 0, 0], [15, 20, 15], "minecraft:diamond_ore")
    w.hide_ores = False
    assert w.find_blocks(OW, [0, 0, 0], [15, 20, 15], "minecraft:diamond_ore")["positions"] == [[5, 10, 5]]


def test_find_surface_block_entity(policy_file):
    w = make_service(policy_file)
    found = w.find_blocks(OW, [0, 60, 0], [15, 61, 15], "minecraft:dirt", limit=5)
    assert len(found["positions"]) == 5 and found["truncated"]
    surf = w.surface(OW, 6, 0, 9, 1)
    assert surf["heights"][0] == [60, 60, 70, 60]
    assert surf["palette"] == ["minecraft:dirt", "minecraft:stone"]
    be = w.block_entity(OW, 2, 61, 2)
    assert be["found"] and be["block_entity"]["items"][0] == {"slot": 0, "id": "minecraft:coal", "count": 12}
    with pytest.raises(PolicyError):
        w.surface(OW, 0, 0, 100, 0)


def test_plan_path_avoids_walls_claims_and_protected(policy_file):
    w = make_service(policy_file)
    # Walk-only: must go through the gap in the wall at z == 3.
    p = w.plan_path(OW, [2, 61, 0], [12, 61, 0], allow_dig=False)
    assert p["found"] and p["digs"] == 0
    assert p["steps"] == 10 + 2 * 3
    # With digging allowed it may tunnel; never through bedrock.
    p2 = w.plan_path(OW, [2, 61, 0], [12, 61, 0], allow_dig=True)
    assert p2["found"] and p2["steps"] <= 16
    assert w.plan_path(OW, [2, 61, 0], [2, -64, 0])["found"] is False
    # Chunk (1, 0) belongs to another team: no route may enter it.
    w.regions[0].max[0] = 31
    blocked = w.plan_path(OW, [2, 61, 0], [20, 61, 0])
    assert blocked["found"] is False
    # Never dig the chest (a block entity).
    around = w.plan_path(OW, [1, 61, 2], [3, 61, 2], allow_dig=True)
    assert around["found"] and around["steps"] > 2
