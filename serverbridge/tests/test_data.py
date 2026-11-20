import os

import pytest

from turtlebridge import data
from conftest import REPO_DATA


def test_normalize_id():
    assert data.normalize_id("Iron_Ingot") == "minecraft:iron_ingot"
    assert data.normalize_id("#c:ingots") == "#c:ingots"
    assert data.normalize_id("#ingots") == "#minecraft:ingots"
    for bad in ("", "a b", "x" * 300):
        with pytest.raises(ValueError):
            data.normalize_id(bad)


def test_recipe_lookup_status_and_conditions(data_dir):
    store = data.DataStore(data_dir)
    out = data.recipe_lookup(store, "mod:gear")
    assert out["n_recipes_total"] == 3
    assert out["n_hidden_inactive"] == 1  # the KubeJS-removed one
    ids = [r["recipe_id"] for r in out["recipes"]]
    assert ids == ["mod:gear", "mod:gear_press"]  # active crafting first
    press = out["recipes"][1]
    assert press["machine"] == "mod:press" and press["turtle_craft"] is False
    assert press["status"] == "conditional_unevaluated"
    assert press["conditions"][0]["modid"] == "x"
    assert press["machine_params"] == {"energy": 4000}
    assert out["recipes"][0]["turtle_craft"] is True
    assert "loaded_in_game" not in out["recipes"][0]

    every = data.recipe_lookup(store, "mod:gear", include_inactive=True)
    assert every["recipes"][-1]["status"] == "removed_by_kubejs"


def test_recipe_lookup_loaded_ids_and_tags(data_dir):
    store = data.DataStore(data_dir)
    out = data.recipe_lookup(store, "mod:gear", loaded_ids={"mod:gear"})
    assert out["recipes"][0]["loaded_in_game"] is True
    assert out["recipes"][1]["loaded_in_game"] is False
    tag = data.recipe_lookup(store, "#c:ingots")
    assert tag["members"] == ["minecraft:iron_ingot", "mod:tin_ingot"]
    none = data.recipe_lookup(store, "mod:nothing")
    assert none["n_recipes_total"] == 0 and "note" in none


def test_recipe_tree_counts_tags_cycles(data_dir):
    store = data.DataStore(data_dir)
    out = data.recipe_tree(store, "mod:gear", depth=3, count=3)
    root = out["tree"]
    assert root["recipe_id"] == "mod:gear" and root["crafts"] == 3
    plate, iron = root["inputs"]
    assert plate["id"] == "mod:plate" and plate["count"] == 12 and plate["crafts"] == 6
    assert plate["inputs"][0] == {"id": "minecraft:iron_ingot", "count": 12, "stop": "no_recipe"}
    assert iron["via_tag"] == "c:ingots/iron" and iron["count"] == 3

    loop = data.recipe_tree(store, "mod:loop_a", depth=5)["tree"]
    b = loop["inputs"][0]
    assert b["inputs"][0]["stop"] == "cycle"
    assert b["inputs"][1]["stop"] == "not_item" and b["inputs"][1]["kind"] == "fluid"

    shallow = data.recipe_tree(store, "mod:gear", depth=0)
    assert shallow["tree"]["stop"] == "depth_limit"


def test_item_sources(data_dir):
    store = data.DataStore(data_dir)
    out = data.item_sources(store, "mod:heart")
    assert out["dropped_by_mobs"] == ["mod:boss"]
    assert set(out["loot_tables"]) == {"mob_drop", "chest_loot", "block_drop"}
    assert out["hostile_networks"][0]["drop_count"] == 3
    assert out["loot_modifiers"][0]["table"] == "minecraft:entities/zombie"
    assert out["star_closure"]["A"]["turtle"] == "blocked"
    with pytest.raises(ValueError):
        data.item_sources(store, "#c:ingots")


def test_star_status(data_dir):
    store = data.DataStore(data_dir)
    out = data.star_status(store)
    a = out["routes"]["A"]
    assert a["nodes_by_turtle_class"] == {"ok": 1, "blocked": 1, "hard": 1}
    assert [p["id"] for p in a["blocked_or_hard"]] == ["mod:heart", "mod:dust"]
    assert a["top_raw_materials"][0] == {"id": "minecraft:iron_ingot", "amount": 8.0}
    assert out["assumptions"] == ["test guess"]
    with pytest.raises(ValueError):
        data.star_status(store, "Z")


@pytest.mark.skipif(not os.path.isfile(os.path.join(REPO_DATA, "recipe_index.json")),
                    reason="real data/ not present")
def test_real_data_spot_checks():
    store = data.DataStore(REPO_DATA)
    star = data.recipe_lookup(store, "allthetweaks:atm_star", limit=50)
    machines = {r["machine"] for r in star["recipes"]}
    assert "modern_industrialization:star_altar" in machines
    egg = data.recipe_lookup(store, "minecraft:dragon_egg", limit=50)
    assert "mekanism:nucleosynthesizing/dragon_egg" in [r["recipe_id"] for r in egg["recipes"]]
    heart = data.item_sources(store, "allthemodium:piglich_heart")
    assert "allthemodium:piglich" in heart["dropped_by_mobs"]
    status = data.star_status(store, "A")
    assert status["routes"]["A"]["n_nodes"] == 916
