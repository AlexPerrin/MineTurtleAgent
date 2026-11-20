#!/usr/bin/env python3
"""Bill of materials for the MI Star Altar multiblock + ways to get its controller and hatches.

Run: python3 -I /home/alex/MineTurtleAgent/tools/star_altar_bom.py
Reads (text only, nothing executed): kubejs/startup_scripts/Modern-Industrialization/multiblocks/runic_star_altar.js
and data/recipe_index.json. Writes data/star_altar_requirements.json.
"""
import json
import os
import re
import sys
from collections import Counter

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import kubejs_text as kt  # noqa: E402

SERVER = "/home/alex/atm10-data/serverfiles"
DATA = "/home/alex/MineTurtleAgent/data"
SRC = SERVER + "/kubejs/startup_scripts/Modern-Industrialization/multiblocks/runic_star_altar.js"

toks = kt.tokenize(open(SRC, encoding="utf-8-sig").read())
# const NAME = allthemods.memberOfBlock('id')
consts = {}
for i, t in enumerate(toks):
    if t == ("id", "const") and toks[i + 2] == ("p", "="):
        try:
            node = kt.Parser(toks, i + 3).postfix()
            segs = kt.flatten_chain(node)
            if segs and segs[-1][0] == "call" and segs[-1][1] == "memberOfBlock":
                consts[toks[i + 1][1]] = kt.eval_node(segs[-1][2][0], {})
        except kt.ParseError:
            pass
layers = None
keys = {}
for i, t in enumerate(toks):
    if t == ("id", "layeredShape"):
        p = kt.Parser(toks, i + 1)
        args = p.args()
        layers = kt.eval_node(args[1], {})
    if t == ("id", "key") and toks[i + 1] == ("p", "(") and toks[i + 2][0] == "str":
        k = toks[i + 2][1]
        v = toks[i + 4]
        keys[k] = v[1]
cnt = Counter()
for layer in layers:
    for row in layer:
        cnt.update(row)
idx = json.load(open(os.path.join(DATA, "recipe_index.json")))["index"]
bom = {}
for ch, n in sorted(cnt.items()):
    if ch == " ":
        continue
    ref = keys.get(ch)
    block = consts.get(ref, ref)
    bom[ch] = {"count": n, "block": block}
    if block and block in idx:
        bom[ch]["recipes"] = [{"id": e["recipe_id"], "type": e["type"]} for e in idx[block][:3]]
blocks = Counter()
for ch, v in bom.items():
    if ch == "#":
        continue
    blocks[v["block"] or "?"] += v["count"]

out = {
    "source": "kubejs/startup_scripts/Modern-Industrialization/multiblocks/runic_star_altar.js (text parsed)",
    "machine_recipe_type": "modern_industrialization:star_altar (item in 8 slots / item out 1, electric; recipes use 2048 EU/t, 200 ticks)",
    "shape_chars": bom,
    "blocks_total": dict(blocks.most_common()),
    "notes": [
        "'#' = controller position (1). 'h' = darkstone OR a hatch (item_input, item_output, energy_input) - 'hatchOf' in the script.",
        "A second structure (MMR 'atm:runic_star_altar', server_scripts/mods/modular_machinery/multiblocks/atm/runic_star_altar.js) exists only to make an MMR controller that is converted to the MI controller by a shapeless recipe.",
    ],
}
ctrl = []
for rid_item in ("modern_industrialization:star_altar", "modern_industrialization:runic_item_input_hatch",
                 "modern_industrialization:runic_item_output_hatch", "modern_industrialization:runic_energy_input_hatch",
                 "modern_industrialization:runic_fluid_input_hatch", "modern_industrialization:runic_fluid_output_hatch"):
    out.setdefault("acquisition", {})[rid_item] = [
        {"recipe_id": e["recipe_id"], "type": e["type"], "ingredients": e["ingredients"], "extra": e.get("extra"), "src": e["src"]}
        for e in idx.get(rid_item, [])]
json.dump(out, open(os.path.join(DATA, "star_altar_requirements.json"), "w"), indent=1)
print(json.dumps(out["blocks_total"], indent=1))
