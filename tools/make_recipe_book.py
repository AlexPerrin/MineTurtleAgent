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
CC:Tweaked jar. Copy them read-only from the server first, e.g.

  ssh alex-server 'cd /opt/minecraft/atm10/data && unzip -p \
    libraries/net/minecraft/server/1.21.1/server-1.21.1.jar \
    META-INF/versions/1.21.1/server-1.21.1.jar' > jars/vanilla-inner-1.21.1.jar
  ssh alex-server 'cat /opt/minecraft/atm10/data/libraries/net/neoforged/neoforge/21.1.266/neoforge-21.1.266-universal.jar' > jars/neoforge.jar
  ssh alex-server 'cat /opt/minecraft/atm10/data/mods/cc-tweaked-1.21.1-forge-1.120.2.jar' > jars/cc-tweaked.jar

  python3 -I tools/make_recipe_book.py jars/vanilla-inner-1.21.1.jar jars/neoforge.jar jars/cc-tweaked.jar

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
# output -> recipe file (namespace:path under data/<ns>/recipe/)
SMELTS = {
    "minecraft:iron_ingot": "minecraft:iron_ingot_from_smelting_raw_iron",
    "minecraft:stone": "minecraft:stone",
    "minecraft:glass": "minecraft:glass",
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


def build(data):
    book = {}  # item -> dict(kind, cells|smelt, n, src, type)
    planks = data.tag("minecraft:planks")
    wanted = list(ROOTS) + [p for p in planks if p.startswith("minecraft:")]
    for item in wanted:
        r, src = data.recipe(item)
        if r is None:
            if item in ROOTS:
                raise SystemExit(f"no recipe file for {item}")
            continue
        if r.get("type") not in CRAFT_TYPES:
            raise SystemExit(f"{item}: unexpected recipe type {r.get('type')} in {src}")
        res = r["result"]
        if res.get("id") != item:
            raise SystemExit(f"{src} makes {res.get('id')}, not {item}")
        book[item] = dict(kind="grid", cells=grid_of(data, r), n=res.get("count", 1), src=src, type=r["type"])
    for item, rid in SMELTS.items():
        r, src = data.recipe(rid)
        if r is None or r.get("type") != "minecraft:smelting":
            raise SystemExit(f"no smelting recipe {rid}")
        if r["result"].get("id") != item:
            raise SystemExit(f"{src} makes {r['result']}, not {item}")
        book[item] = dict(kind="smelt", smelt=ingredient(data, r["ingredient"]), n=r["result"].get("count", 1),
                          src=src, type=r["type"], cook=r.get("cookingtime"))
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

    rows = []
    for item in sorted(book):
        e = book[item]
        if e["kind"] == "grid":
            cells = ", ".join("false" if c is None else ref(c) for c in e["cells"])
            body = f"grid = {{ {cells} }}, n = {e['n']}"
        else:
            body = f"smelt = {ref(e['smelt'])}, n = {e['n']}"
        rows.append(f"  [{lua_str(item)}] = {{ {body} }}, -- {e['src']} ({e['type']})")
    out = [
        "-- recipes.lua: the fabricator's turtle recipe book (turtle tree only).",
        "-- GENERATED by tools/make_recipe_book.py; do not edit by hand.",
        "-- Sources: " + ", ".join(sources),
        "-- grid: 9 cells row-major (turtle slots 1-3, 5-7, 9-11); a cell is an item id or a list",
        "-- of alternatives (a tag, declaration order). smelt: furnace input (or alternatives).",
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
