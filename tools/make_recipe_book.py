#!/usr/bin/env python3
"""Generate colony/lib/recipes.lua, the fabricator's turtle recipe book, from the
pack's own recipe and tag data (jars or extracted data folders).

Only the turtle tree is included (ROOTS, every planks type, and three furnace
smelts), so the book stays small and a turtle never crafts something unexpected.
A tag ingredient becomes a list of alternatives (declaration order, nested tags
expanded in place); the planner picks one the colony can get.

Data sources, in the order given (a later source adds to tags, and its recipes are
used only where no earlier source had that file): the vanilla data jar (the inner
server jar of the bundler), the NeoForge universal jar (c: tags), the loaded
CC:Tweaked jar, then (M5) the Mekanism, All The Ores and Generator Galore jars, (M6) Iron Furnaces. Copy them
read-only (the dev server's copies under ~/atm10-dev/data are identical to live), e.g.

  ssh alex-server 'cd /opt/minecraft/atm10/data && unzip -p \
    libraries/net/minecraft/server/1.21.1/server-1.21.1.jar \
    META-INF/versions/1.21.1/server-1.21.1.jar' > jars/vanilla-inner-1.21.1.jar
  ssh alex-server 'cat /opt/minecraft/atm10/data/libraries/net/neoforged/neoforge/21.1.266/neoforge-21.1.266-universal.jar' > jars/neoforge.jar
  ssh alex-server 'cat /opt/minecraft/atm10/data/mods/cc-tweaked-1.21.1-forge-1.120.2.jar' > jars/cc-tweaked.jar

  python3 -I tools/make_recipe_book.py jars/vanilla-inner-1.21.1.jar jars/neoforge.jar jars/cc-tweaked.jar \
    jars/Mekanism-1.21.1-10.7.19.85.jar jars/alltheores-3.2.0_neoforge_1.21.1.jar jars/generatorgalore-1.21.1-1.7.0.jar \
    jars/ironfurnaces-neoforge-1.21.1-4.3.2.jar

M5 adds tool cells (ore hammers), Mekanism machine routes, and several routes per item.
KubeJS (checked 2026-11-23): Mekanism's infuser/casing/chamber, Galore's generators and the ATO
hammer and dust recipes are not removed (AllTheOres/Recipes.js only adds ingot->dust recipes).

KubeJS (checked 2026-11-22): no script removes or changes a recipe of these outputs;
the only touch is an identical re-definition of minecraft:crafting_table. Re-check
kubejs/server_scripts when the pack updates.
"""
import argparse
import json
import os
import sys
import zipfile

ROOTS = [
    "computercraft:turtle_normal",
    "computercraft:computer_normal",
    "computercraft:wireless_modem_normal",
    "computercraft:disk_drive",
    "minecraft:diamond_pickaxe",
    "minecraft:glass_pane",
    "minecraft:chest",
    "minecraft:stick",
    "minecraft:furnace",
    "minecraft:crafting_table",
]
# M5: more grid recipes by recipe id, several per output allowed (preference order).
# output -> [recipe ids]
GRIDS = {
    "mekanism:metallurgic_infuser": ["mekanism:metallurgic_infuser"],
    "mekanism:steel_casing": ["mekanism:steel_casing"],
    "mekanism:enrichment_chamber": ["mekanism:enrichment_chamber"],
    "generatorgalore:copper_generator": ["generatorgalore:generators/copper_generator"],
    "generatorgalore:iron_generator": ["generatorgalore:generators/iron_generator"],
    "generatorgalore:gold_generator": ["generatorgalore:generators/gold_generator"],
    "generatorgalore:diamond_generator": ["generatorgalore:generators/diamond_generator"],
    "minecraft:redstone_block": ["minecraft:redstone_block"],
    "minecraft:copper_block": ["minecraft:copper_block"],
    "alltheores:copper_ore_hammer": ["alltheores:copper_ore_hammer"],
    # ore doubling on the grid: raw ore + an ore hammer (a tool: stays, loses durability) -> 2 dust
    "alltheores:iron_dust": ["alltheores:crafting/hammer/iron/dust_from_raw"],
    "alltheores:copper_dust": ["alltheores:crafting/hammer/copper/dust_from_raw"],
    "alltheores:gold_dust": ["alltheores:crafting/hammer/gold/dust_from_raw"],
    "alltheores:osmium_dust": ["alltheores:crafting/hammer/osmium/dust_from_raw"],
    # M6a: in-place upgrades (machine stage 3): the furnace's Iron Furnaces kits, Mekanism's tier installer
    "mekanism:basic_tier_installer": ["mekanism:tier_installer/basic"],
    "ironfurnaces:upgrade_iron": ["ironfurnaces:upgrades/upgrade_iron"],
    "ironfurnaces:upgrade_gold": ["ironfurnaces:upgrades/upgrade_gold"],
    "ironfurnaces:upgrade_diamond": ["ironfurnaces:upgrades/upgrade_diamond"],
    "minecraft:gold_block": ["minecraft:gold_block"],
}
# Tool ingredients: a tag whose members stay in the grid and lose 1 durability per craft.
# value = crafts per tool (the copper ore hammer's maxDamage, measured on the dev server 2026-11-23).
TOOLS = {"alltheores:ore_hammers": 64}
# output -> furnace recipe file(s), preference order (namespace:path under data/<ns>/recipe/)
SMELTS = {
    "minecraft:iron_ingot": ["alltheores:smelting/iron/dust_smelting", "minecraft:iron_ingot_from_smelting_raw_iron"],
    "minecraft:copper_ingot": ["alltheores:smelting/copper/dust_smelting", "minecraft:copper_ingot_from_smelting_raw_copper"],
    "minecraft:gold_ingot": ["alltheores:smelting/gold/dust_smelting", "minecraft:gold_ingot_from_smelting_raw_gold"],
    "alltheores:osmium_ingot": ["alltheores:smelting/osmium/dust_smelting", "alltheores:smelting/osmium/raw_smelting"],
    "alltheores:steel_ingot": ["alltheores:smelting/steel/dust_smelting"],
    "minecraft:stone": ["minecraft:stone"],
    "minecraft:glass": ["minecraft:glass"],
}
# Mekanism machine recipes: output -> [(machine, recipe id)], tried after the grid/smelt ones.
MEK = {
    "mekanism:enriched_iron": [("infuser", "mekanism:processing/iron/enriched")],
    "alltheores:steel_dust": [("infuser", "mekanism:processing/steel/enriched_iron_to_dust")],
    "mekanism:basic_control_circuit": [("infuser", "mekanism:control_circuit/basic")],
    "mekanism:alloy_infused": [("infuser", "mekanism:metallurgic_infusing/alloy/infused")],
    "alltheores:iron_dust": [("chamber", "mekanism:processing/iron/dust/from_raw_ore")],
    "alltheores:copper_dust": [("chamber", "mekanism:processing/copper/dust/from_raw_ore")],
    "alltheores:gold_dust": [("chamber", "mekanism:processing/gold/dust/from_raw_ore")],
    "alltheores:osmium_dust": [("chamber", "mekanism:processing/osmium/dust/from_raw_ore")],
}
MEK_TYPES = {"infuser": "mekanism:metallurgic_infusing", "chamber": "mekanism:enriching"}
# AlmostUnified replaces Mekanism's outputs in game (seen on the dev server: dust_steel and
# dust_iron came out as the alltheores items). [I] for copper/gold/osmium, same rule.
UNIFY = {
    "mekanism:dust_steel": "alltheores:steel_dust",
    "mekanism:dust_iron": "alltheores:iron_dust",
    "mekanism:dust_copper": "alltheores:copper_dust",
    "mekanism:dust_gold": "alltheores:gold_dust",
    "mekanism:dust_osmium": "alltheores:osmium_dust",
}
# AlmostUnified (config/almostunified/unification/materials.json, checked 2026-11-23) keeps only
# one item per unified tag in game: the member of the first mod in this list. Those tags are
# reduced to that member so the planner never chases an item that cannot exist.
UNIFIED_TAG_PREFIXES = ("c:dusts/", "c:ingots/", "c:raw_materials/", "c:nuggets/", "c:ores/", "c:plates/",
                        "c:gems/", "c:rods/", "c:gears/", "c:storage_blocks/")
MOD_PRIORITIES = ["minecraft", "alltheores", "allthemodium", "kubejs", "mekanism", "modern_industrialization"]
# infusion chemical -> [(item, amount per item)], from mekanism:chemical_conversion recipe files
CHEMS = {
    "mekanism:carbon": [("minecraft:coal", "mekanism:chemical_conversion/carbon/from_coal"),
                        ("minecraft:charcoal", "mekanism:chemical_conversion/carbon/from_charcoal")],
    "mekanism:redstone": [("minecraft:redstone", "mekanism:chemical_conversion/redstone/from_dust")],
}
CRAFT_TYPES = {"minecraft:crafting_shaped", "minecraft:crafting_shapeless", "computercraft:transform_shaped"}


class Data:
    def __init__(self, sources):
        self.files = {}  # "data/<ns>/..." -> [(source, text)]
        self.sources = []
        for src in sources:
            name = os.path.basename(src.rstrip("/"))
            self.sources.append(name)
            if os.path.isdir(src):
                for dp, _, names in os.walk(src):
                    for n in names:
                        full = os.path.join(dp, n)
                        rel = os.path.relpath(full, src).replace(os.sep, "/")
                        i = rel.find("data/")
                        if i >= 0 and rel.endswith(".json"):
                            with open(full, encoding="utf-8") as f:
                                self.files.setdefault(rel[i:], []).append((name, f.read()))
            else:
                with zipfile.ZipFile(src) as z:
                    for n in z.namelist():
                        if n.startswith("data/") and n.endswith(".json"):
                            self.files.setdefault(n, []).append((name, z.read(n).decode("utf-8")))

    def recipe(self, rid):
        ns, path = rid.split(":", 1)
        got = self.files.get(f"data/{ns}/recipe/{path}.json")
        if not got:
            return None, None
        src, text = got[0]
        return json.loads(text), f"{src}:data/{ns}/recipe/{path}.json"

    def tag(self, tid, seen=None):
        """Members of an item tag, declaration order, nested tags in place, no dups."""
        seen = seen or set()
        if tid in seen:
            return []
        seen.add(tid)
        ns, path = tid.split(":", 1)
        out = []
        for _, text in self.files.get(f"data/{ns}/tags/item/{path}.json", []):
            j = json.loads(text)
            if j.get("replace"):
                out = []
            for v in j.get("values", []):
                if isinstance(v, dict):
                    v = v.get("id")
                if not isinstance(v, str):
                    continue
                if v.startswith("#"):
                    out += self.tag(v[1:], seen)
                else:
                    out.append(v)
        res = []
        for v in out:
            if v not in res:
                res.append(v)
        return res


def ingredient(data, ing):
    """-> (label, [item ids])"""
    if isinstance(ing, list):
        items, labels = [], []
        for x in ing:
            label, its = ingredient(data, x)
            labels.append(label)
            items += [i for i in its if i not in items]
        return " | ".join(labels), items
    if "item" in ing:
        return ing["item"], [ing["item"]]
    if "tag" in ing:
        members = data.tag(ing["tag"])
        if not members:
            raise SystemExit(f"tag #{ing['tag']} has no members in the given sources")
        if ing["tag"].startswith(UNIFIED_TAG_PREFIXES):
            for mod in MOD_PRIORITIES:
                top = [m for m in members if m.split(":", 1)[0] == mod]
                if top:
                    members = top[:1]
                    break
        return "#" + ing["tag"], members
    raise SystemExit(f"unsupported ingredient {ing}")


def grid_of(data, r):
    """-> list of 9 (label, items) or None"""
    cells = [None] * 9
    t = r["type"]
    if t in ("minecraft:crafting_shaped", "computercraft:transform_shaped"):
        pat = r["pattern"]
        if len(pat) > 3 or any(len(row) > 3 for row in pat):
            raise SystemExit("pattern larger than 3x3")
        for y, row in enumerate(pat):
            for x, ch in enumerate(row):
                if ch != " ":
                    cells[y * 3 + x] = ingredient(data, r["key"][ch])
    else:
        ings = r["ingredients"]
        if len(ings) > 9:
            raise SystemExit("more than 9 ingredients")
        for k, ing in enumerate(ings):
            cells[k] = ingredient(data, ing)
    return cells


def tool_cells(data, cells):
    """grid positions (1-based) whose ingredient is a tool tag -> crafts per tool"""
    tools = {}
    for g, c in enumerate(cells):
        if c and c[0].startswith("#") and c[0][1:] in TOOLS:
            tools[g + 1] = TOOLS[c[0][1:]]
    return tools


def grid_entry(data, item, rid):
    r, src = data.recipe(rid)
    if r is None:
        raise SystemExit(f"no recipe file for {item} ({rid})")
    if r.get("type") not in CRAFT_TYPES:
        raise SystemExit(f"{item}: unexpected recipe type {r.get('type')} in {src}")
    res = r["result"]
    if res.get("id") != item:
        raise SystemExit(f"{src} makes {res.get('id')}, not {item}")
    cells = grid_of(data, r)
    return dict(kind="grid", cells=cells, n=res.get("count", 1), src=src, type=r["type"], tools=tool_cells(data, cells))


def chem_items(data, chem):
    out = []
    for item, rid in CHEMS[chem]:
        r, src = data.recipe(rid)
        if r is None or r.get("type") != "mekanism:chemical_conversion" or r["output"]["id"] != chem:
            raise SystemExit(f"bad chemical conversion {rid}")
        label, items = ingredient(data, r["input"].get("children") or r["input"])
        if item not in items:
            raise SystemExit(f"{rid} does not take {item}")
        out.append((item, r["output"]["amount"]))
    return out


def mek_entry(data, item, machine, rid):
    r, src = data.recipe(rid)
    if r is None or r.get("type") != MEK_TYPES[machine]:
        raise SystemExit(f"{item}: no {MEK_TYPES[machine]} recipe {rid}")
    out = r["output"]
    if UNIFY.get(out["id"], out["id"]) != item:
        raise SystemExit(f"{src} makes {out['id']}, not {item}")
    inp = r.get("item_input") or r["input"]
    e = dict(kind="mek", machine=machine, input=ingredient(data, {k: v for k, v in inp.items() if k != "count"}),
             n_in=inp.get("count", 1), n=out.get("count", 1), src=src, type=r["type"])
    if "chemical_input" in r:
        chem = r["chemical_input"].get("tag") or r["chemical_input"].get("chemical")
        if chem not in CHEMS:
            raise SystemExit(f"{src}: unknown infusion {chem}")
        e["chem"], e["amount"], e["infuse"] = chem, r["chemical_input"]["amount"], chem_items(data, chem)
    return e


def build(data):
    book = {}  # item -> [dict(kind, ...)] in preference order
    planks = data.tag("minecraft:planks")
    wanted = list(ROOTS) + [p for p in planks if p.startswith("minecraft:")]
    for item in wanted:
        r, src = data.recipe(item)
        if r is None:
            if item in ROOTS:
                raise SystemExit(f"no recipe file for {item}")
            continue
        book[item] = [grid_entry(data, item, item)]
    for item, rids in GRIDS.items():
        book.setdefault(item, [])
        for rid in rids:
            book[item].append(grid_entry(data, item, rid))
    for item, rids in SMELTS.items():
        for rid in rids:
            r, src = data.recipe(rid)
            if r is None or r.get("type") != "minecraft:smelting":
                raise SystemExit(f"no smelting recipe {rid}")
            if r["result"].get("id") != item:
                raise SystemExit(f"{src} makes {r['result']}, not {item}")
            book.setdefault(item, []).append(dict(kind="smelt", smelt=ingredient(data, r["ingredient"]),
                                                  n=r["result"].get("count", 1), src=src, type=r["type"],
                                                  cook=r.get("cookingtime")))
    for item, lst in MEK.items():
        for machine, rid in lst:
            book.setdefault(item, []).append(mek_entry(data, item, machine, rid))
    return book


def lua_str(s):
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def emit(book, sources):
    lists = {}  # label -> items (only for multi-item ingredients)

    def ref(cell):
        label, items = cell
        if len(items) == 1:
            return lua_str(items[0])
        lists.setdefault(label, items)
        return f"alt[{lua_str(label)}]"

    def body(e):
        if e["kind"] == "grid":
            cells = ", ".join("false" if c is None else ref(c) for c in e["cells"])
            b = f"grid = {{ {cells} }}, n = {e['n']}"
            if e.get("tools"):
                b += ", tools = { " + ", ".join(f"[{g}] = {u}" for g, u in sorted(e["tools"].items())) + " }"
            return b
        if e["kind"] == "smelt":
            return f"smelt = {ref(e['smelt'])}, n = {e['n']}"
        b = f"mek = {lua_str(e['machine'])}, input = {ref(e['input'])}, n_in = {e['n_in']}, n = {e['n']}"
        if e.get("chem"):
            items = ", ".join(f"{{ {lua_str(i)}, {a} }}" for i, a in e["infuse"])
            b += f", chem = {lua_str(e['chem'])}, amount = {e['amount']}, infuse = {{ {items} }}"
        return b

    rows = []
    for item in sorted(book):
        lst = book[item]
        if len(lst) == 1:
            e = lst[0]
            rows.append(f"  [{lua_str(item)}] = {{ {body(e)} }}, -- {e['src']} ({e['type']})")
        else:
            rows.append(f"  [{lua_str(item)}] = {{ -- {len(lst)} routes, tried in order")
            for e in lst:
                rows.append(f"    {{ {body(e)} }}, -- {e['src']} ({e['type']})")
            rows.append("  },")
    out = [
        "-- recipes.lua: the fabricator's turtle recipe book (turtle tree only).",
        "-- GENERATED by tools/make_recipe_book.py; do not edit by hand.",
        "-- Sources: " + ", ".join(sources),
        "-- grid: 9 cells row-major (turtle slots 1-3, 5-7, 9-11); a cell is an item id or a list",
        "-- of alternatives (a tag, declaration order). smelt: furnace input (or alternatives).",
        "-- tools: grid position -> crafts per tool (the item stays in the grid and wears out).",
        "-- mek: a Mekanism machine (infuser | chamber): input x n_in (+ chem amount from infuse",
        "-- items {item, amount each}) -> n. An item with several routes holds a list, tried in order.",
        "local alt = {}",
    ]
    for label in sorted(lists):
        items = ", ".join(lua_str(i) for i in lists[label])
        out.append(f"alt[{lua_str(label)}] = {{ {items} }}")
    out.append("return {")
    out += rows
    out.append("}")
    return "\n".join(out) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("sources", nargs="+", help="jars or extracted folders (vanilla, NeoForge, CC:Tweaked)")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "colony", "lib", "recipes.lua"))
    a = ap.parse_args()
    data = Data(a.sources)
    book = build(data)
    text = emit(book, data.sources)
    with open(a.out, "w", encoding="utf-8") as f:
        f.write(text)
    print(f"{a.out}: {len(book)} recipes")


if __name__ == "__main__":
    sys.exit(main())
