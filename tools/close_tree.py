#!/usr/bin/env python3
"""Close the ATM Star dependency tree using data/recipe_index.json (+ loot_index.json).

Run:  python3 -I /home/alex/MineTurtleAgent/tools/close_tree.py [data_dir]

Method: cost fixpoint over the whole recipe graph (cheapest way to obtain every item; a 'raw' source such
as an ore, mob drop or boss drop is the base case), then a top-down expansion of both ATM Star routes using
the cheapest recipe per item, tag ingredients replaced by the cheapest member. Demands are aggregated over
the whole route DAG (ceil(demand / yield) crafts per node) to get raw totals.

Outputs: atm_star_closure.json, atm_star_raw_totals.json (and a 'closure' pointer added to atm_star_tree.json).
All 'vanilla knowledge' rules (VANILLA_RAW etc.) are GUESSES: the vanilla recipes/loot tables are not in the pack files.
"""
import heapq
import json
import math
import os
import re
import sys
from collections import defaultdict, deque

DATA = sys.argv[1] if len(sys.argv) > 1 else "/home/alex/MineTurtleAgent/data"
INF = float("inf")
UNKNOWN_LEAF = 100000.0   # an item with no recipe and no known source: dominated by any fully resolvable alternative
MAX_DEPTH = 12

idx = json.load(open(os.path.join(DATA, "recipe_index.json")))
loot = json.load(open(os.path.join(DATA, "loot_index.json")))
tree = json.load(open(os.path.join(DATA, "atm_star_tree.json")))
INDEX, TAGS = idx["index"], idx["tags"]
LOOT = loot["items"]

# ----------------------------------------------------------------------------- source rules (GUESSED vanilla knowledge)
VANILLA_RAW = set("""minecraft:cobblestone minecraft:stone minecraft:dirt minecraft:sand minecraft:red_sand minecraft:gravel
minecraft:netherrack minecraft:end_stone minecraft:clay_ball minecraft:diamond minecraft:emerald minecraft:coal
minecraft:charcoal minecraft:redstone minecraft:lapis_lazuli minecraft:quartz minecraft:amethyst_shard
minecraft:iron_ingot minecraft:gold_ingot minecraft:copper_ingot minecraft:netherite_scrap minecraft:glowstone_dust
minecraft:ice minecraft:snowball minecraft:sugar_cane minecraft:wheat minecraft:wheat_seeds minecraft:egg
minecraft:cactus minecraft:kelp minecraft:pumpkin minecraft:melon_slice minecraft:bamboo minecraft:nether_wart
minecraft:obsidian minecraft:water_bucket minecraft:lava_bucket minecraft:bucket minecraft:stick
minecraft:chorus_fruit minecraft:prismarine_shard minecraft:prismarine_crystals minecraft:sponge minecraft:sea_pickle
minecraft:nautilus_shell minecraft:heart_of_the_sea minecraft:honeycomb minecraft:ancient_debris
minecraft:oak_log minecraft:oak_planks minecraft:string minecraft:feather minecraft:leather minecraft:bone
minecraft:gunpowder minecraft:spider_eye minecraft:rotten_flesh minecraft:slime_ball minecraft:ender_pearl
minecraft:blaze_rod minecraft:ghast_tear minecraft:magma_cream minecraft:phantom_membrane minecraft:shulker_shell""".split())
MOB_DROP_GUESS = {"minecraft:wither_skeleton_skull", "minecraft:string", "minecraft:feather", "minecraft:leather", "minecraft:bone", "minecraft:gunpowder",
                  "minecraft:spider_eye", "minecraft:rotten_flesh", "minecraft:slime_ball", "minecraft:ender_pearl",
                  "minecraft:blaze_rod", "minecraft:ghast_tear", "minecraft:magma_cream", "minecraft:phantom_membrane",
                  "minecraft:shulker_shell", "minecraft:egg"}
# boss/unique drops that only exist as vanilla loot (not in files)
VANILLA_BOSS = {
    "minecraft:nether_star": "minecraft:wither", "minecraft:dragon_egg": "minecraft:ender_dragon",
    "minecraft:dragon_breath": "minecraft:ender_dragon (bottle the lingering breath cloud)",
}
BASE_MATERIALS = set("""iron gold copper tin lead silver nickel zinc aluminum aluminium osmium uranium platinum iridium
diamond emerald quartz lapis redstone coal netherite coal_coke sulfur fluorite salt cinnabar apatite amethyst
allthemodium vibranium unobtainium tungsten titanium antimony monazite certus_quartz charged_certus_quartz
fluix""".split())
DIM_MATERIALS = {"allthemodium", "vibranium", "unobtainium"}
BOSS_NAMES = {"netherite_monstrosity", "wither", "ender_dragon", "warden", "ignis", "the_leviathan", "the_harbinger", "ender_guardian", "netherite_monster",
              "scylla", "ancient_remnant", "maledictus", "naga", "lich", "minoshroom", "hydra", "knight_phantom", "ur_ghast",
              "snow_queen", "alpha_yeti", "lunar_monstrosity", "gatekeeper", "tangled_hatred", "starlight_golem", "elder_guardian",
              "stalker", "amethyst_crab_boss", "fire_dragon", "ice_dragon", "lightning_dragon"}
BOSS_WORDS = ("wither", "ender_dragon", "warden", "ignis", "leviathan", "harbinger", "ender_guardian", "netherite_monster",
              "scylla", "ancient_remnant", "maledictus", "naga", "lich", "minoshroom", "hydra", "knight_phantom", "ur_ghast",
              "snow_queen", "alpha_yeti", "lunar_monstrosity", "gatekeeper", "tangled_hatred", "starlight_golem", "elder_guardian",
              "bosses/", "piglich_boss", "dragon")
PREF_NS = ["minecraft", "alltheores", "allthemodium", "allthetweaks", "mekanism", "modern_industrialization", "create",
           "mysticalagriculture", "ae2", "immersiveengineering", "thermal", "c"]

MULTIBLOCK_MI = {"star_altar", "auto_forge", "runic_crucible", "runic_enchanter", "blast_furnace", "vacuum_freezer",
                 "distillation_tower", "implosion_compressor", "quarry", "heat_exchanger", "auto_reconstructor",
                 "auto_empowerer", "large_boiler", "electric_blast_furnace", "chemical_reactor"}


def type_info(rtype, rid, src):
    """-> (method, penalty, turtle)"""
    t = rtype
    if t.startswith("minecraft:crafting") or t.startswith("cucumber:") or t in ("crafting_shaped", "crafting_shapeless"):
        return "grid", 1.0, "ok"
    if t in ("minecraft:smelting", "minecraft:blasting", "minecraft:smoking", "minecraft:campfire_cooking",
             "minecraft:stonecutting", "minecraft:smithing_transform", "minecraft:smithing_trim"):
        return "machine:" + t, 2.0, "machine"
    low = t.lower()
    if "star_altar" in low:
        return "multiblock", 5.0, "machine"
    if low.startswith("modern_industrialization:") and low.split(":")[1] in MULTIBLOCK_MI:
        return "multiblock", 4.0, "machine"
    if "hephaestus_forge" in low or "ritual" in low or "enchanting_apparatus" in low or "infusion" in low and "apothic" not in low:
        return "ritual", 8.0, "hard"
    if any(w in low for w in ("farm", "cloche", "botanypot", "crop", ":market", "bee_produce", "advanced_beehive")):
        return "farming", 4.0, "machine"
    return "machine:" + t, 3.0, "machine"


# ----------------------------------------------------------------------------- tags
_members = {}
GUESSED_TAGS = {}   # tag -> guessed members (the tag is empty/absent in the pack files: vanilla/NeoForge-defined)
FAMILY_SUFFIX = {"ingots": "{m}_ingot", "nuggets": "{m}_nugget", "storage_blocks": "{m}_block", "dusts": "{m}_dust",
                 "gems": "{m}", "ores": "{m}_ore", "raw_materials": "raw_{m}", "rods": "{m}_rod", "gears": "{m}_gear",
                 "plates": "{m}_plate", "dyes": "{m}_dye", "crops": "{m}"}
VANILLA_TAG_GUESS = {"minecraft:soul_fire_base_blocks": ["minecraft:soul_sand", "minecraft:soul_soil"],
                     "minecraft:planks": ["minecraft:oak_planks"], "minecraft:logs": ["minecraft:oak_log"],
                     "minecraft:wool": ["minecraft:white_wool"], "minecraft:coals": ["minecraft:coal"],
                     "minecraft:sand": ["minecraft:sand"], "minecraft:stone_crafting_materials": ["minecraft:cobblestone"],
                     "c:stones": ["minecraft:stone"], "c:cobblestones": ["minecraft:cobblestone"], "c:sands": ["minecraft:sand"],
                     "c:rods/wooden": ["minecraft:stick"], "c:leathers": ["minecraft:leather"], "c:strings": ["minecraft:string"],
                     "c:bones": ["minecraft:bone"], "c:slime_balls": ["minecraft:slime_ball"], "c:ender_pearls": ["minecraft:ender_pearl"],
                     "c:feathers": ["minecraft:feather"], "c:glass_blocks": ["minecraft:glass"], "c:seeds": ["minecraft:wheat_seeds"],
                     "c:sugars": ["minecraft:sugar"], "c:ingots": ["minecraft:iron_ingot"],"c:nether_stars": ["minecraft:nether_star"], "c:obsidians": ["minecraft:obsidian"],
                     "c:gunpowders": ["minecraft:gunpowder"], "c:eggs": ["minecraft:egg"],
                     "c:rods/blaze": ["minecraft:blaze_rod"], "c:crops/nether_wart": ["minecraft:nether_wart"],
                     "c:cobblestones/deepslate": ["minecraft:cobbled_deepslate"], "c:dusts/redstone": ["minecraft:redstone"],
                     "c:dusts/glowstone": ["minecraft:glowstone_dust"], "c:shulker_boxes": ["minecraft:shulker_box"],
                     "c:gems/lapis": ["minecraft:lapis_lazuli"], "c:storage_blocks/lapis": ["minecraft:lapis_block"],
                     "c:storage_blocks/redstone": ["minecraft:redstone_block"], "c:storage_blocks/coal": ["minecraft:coal_block"],
                     "c:dragon_breath": ["minecraft:dragon_breath"]}
_UNIVERSE = None


def universe_items():
    global _UNIVERSE
    if _UNIVERSE is None:
        u = set()
        for k, v in INDEX.items():
            if not k.startswith(("#", "fluid:")):
                u.add(k)
            for e in v:
                for i in e["ingredients"]:
                    for r in [i] + i.get("alt", []):
                        if "item" in r:
                            u.add(r["item"])
        _UNIVERSE = u
    return _UNIVERSE


def guess_tag(tag):
    if tag in VANILLA_TAG_GUESS:
        return set(VANILLA_TAG_GUESS[tag])
    m = re.match(r"^c:([a-z_]+)/([a-z0-9_]+)$", tag)
    if m and m.group(1) not in FAMILY_SUFFIX:
        fam, mat = m.groups()
        sing = fam[:-1] if fam.endswith("s") else fam
        wants = {mat + "_" + sing, sing + "_" + mat}
        return {i for i in universe_items() if ":" in i and i.split(":", 1)[1] in wants}
    if m and m.group(1) in FAMILY_SUFFIX:
        fam, mat = m.groups()
        want = FAMILY_SUFFIX[fam].format(m=mat)
        cands = {i for i in universe_items() if ":" in i and i.split(":", 1)[1] == want}
        van = "minecraft:" + want
        if mat in ("iron", "gold", "copper", "netherite", "diamond", "emerald", "quartz", "coal", "amethyst"):
            cands.add(van)
        if fam == "dyes":
            cands = {"minecraft:" + want}
        return cands
    return set()


def members(tag, stack=()):
    if tag in _members:
        return _members[tag]
    if tag in stack:
        return set()
    out = set()
    for v in TAGS.get(tag, []):
        if v.startswith("#"):
            out |= members(v[1:], stack + (tag,))
        else:
            out.add(v)
    if not out and not tag.startswith("fluid:"):
        out = guess_tag(tag)
        if out:
            GUESSED_TAGS[tag] = sorted(out)
    _members[tag] = out
    return out


def tag_nodes_members(tn):
    """members of tag node '#tag' / '#fluid:tag' as graph node names"""
    t = tn[1:]
    ms = members(t)
    if t.startswith("fluid:"):
        return {"fluid:" + m for m in ms}
    return ms


def ns_rank(item):
    ns = item.split(":")[0]
    return PREF_NS.index(ns) if ns in PREF_NS else len(PREF_NS)


# ----------------------------------------------------------------------------- build recipe graph
TREE_VARIANT = {"allthemodium:unobtainium_vibranium_alloy_block": "awakened", "allthetweaks:patrick_star": "infused"}


BEE_ITEMS = {"productivebees:configurable_honeycomb", "productivebees:configurable_comb", "productivebees:spawn_egg_configurable_bee"}


def variant_of(item, comp):
    if item in BEE_ITEMS and comp:
        ms = [m for m in re.findall(r"productivebees:([a-z_0-9]+)", comp)
              if m not in ("bee_type", "configurable_bee", "entity_data", "configurable_comb", "configurable_honeycomb")]
        if ms:
            return "{" + ms[-1] + "}"
    return ""


def node_of(r):
    if "item" in r:
        return r["item"] + variant_of(r["item"], r.get("comp"))
    if "block" in r:
        return r["block"]
    if "tag" in r:
        return "#" + r["tag"]
    if "fluid" in r:
        return "fluid:" + r["fluid"]
    if "fluid_tag" in r:
        return "#fluid:" + r["fluid_tag"]
    if "chemical" in r:
        return "chem:" + r["chemical"]
    return None


def unit(r):
    c = r.get("count") or 1
    if "fluid" in r or "fluid_tag" in r or "chemical" in r:
        return c / 1000.0
    return float(c)


BANNED = {"allthetweaks:atm_star", "allthetweaks:atm_star_block", "#c:storage_blocks/atm_star", "#allthetweaks:atm_star"}
dropped_by_out = defaultdict(list)   # out node -> recipes dropped because they need an existing ATM Star (circular)
recipes = []          # list of dict
by_out = defaultdict(list)
consumers = defaultdict(list)
seen_rids = set()
for out_key, entries in INDEX.items():
    for e in entries:
        if e.get("removed_by_kubejs") and not e["src"].startswith("kubejs"):
            continue
        if e.get("disabled_by_condition"):
            continue
        key = (e["recipe_id"], out_key)
        if key in seen_rids:
            continue
        seen_rids.add(key)
        outnode = out_key
        if out_key.startswith("#"):
            continue
        outnode = out_key + variant_of(out_key, e.get("result_comp"))
        ins = []
        for r in e["ingredients"]:
            opts = [n for n in [node_of(r)] + [node_of(a) for a in r.get("alt", [])] if n]
            if opts:
                ins.append({"opts": opts, "n": unit(r), "count": r.get("count") or 1})
        # self-referential (upgrade) recipe -> variant node
        if outnode == out_key and any(outnode in i["opts"] for i in ins):
            outnode = outnode + "[" + TREE_VARIANT.get(outnode, "upgraded") + "]"
        chance = 1.0
        for o in (e.get("outputs") or []):
            if node_of(o) == out_key and o.get("chance") is not None:
                chance = float(o["chance"])
        if any(all(o in BANNED for o in i["opts"]) for i in ins):
            dropped_by_out[outnode].append(e["recipe_id"])
            continue
        method, pen, turtle = type_info(e["type"], e["recipe_id"], e["src"])
        fl = list(e.get("flags") or [])
        if not ins:
            pen += 20
            fl.append("no-ingredients-parsed")
        if "conditional" in fl:
            pen += 0.5
        rec = {"rid": e["recipe_id"], "type": e["type"], "out": outnode, "yield": max(e["result_count"] * chance, 1e-6),
               "ins": ins, "method": method, "pen": pen, "turtle": turtle, "flags": fl, "extra": e.get("extra"), "src": e["src"],
               "removed": bool(e.get("removed_by_kubejs"))}
        i = len(recipes)
        recipes.append(rec)
        by_out[outnode].append(i)
        for ing in ins:
            for o in ing["opts"]:
                consumers[o].append(i)

# Hostile Neural Networks loot fabricator: model.fabricator_drops are synthetic recipes (prediction[model] -> drop).
# ASSUMPTION: one random entry of fabricator_drops per prediction, uniform -> yield = count / n_drops. Not verified from files.
HNN_PRED = {}
for mid, mv in loot.get("hostilenetworks_data_models", {}).items():
    m = mv.get("kubejs") or mv.get("jar")
    if not isinstance(m, dict) or not m.get("fabricator_drops"):
        continue
    mname = mid.split(":", 1)[1].split("/")[-1]
    pred = "hostilenetworks:prediction{" + mname + "}"
    HNN_PRED[pred] = m.get("entity", mname)
    drops = [d for d in m["fabricator_drops"] if isinstance(d, dict) and d.get("id")]
    for d in drops:
        i = len(recipes)
        recipes.append({"rid": "hnn_fabricator:" + mname + "/" + d["id"], "type": "hostilenetworks:loot_fabricator",
                        "out": d["id"], "yield": max(d.get("count", 1) / float(len(drops)), 1e-6),
                        "ins": [{"opts": [pred], "n": 1.0, "count": 1}], "method": "machine:hostilenetworks:loot_fabricator",
                        "pen": 3.0, "turtle": "machine", "flags": ["synthetic-from-data-model", "drop-chance-assumed-uniform"],
                        "extra": {"model": mid, "n_drops": len(drops)}, "src": "kubejs/data" if mv.get("kubejs") else "jar:HostileNeuralNetworks",
                        "removed": False})
        by_out[d["id"]].append(i)
        consumers[pred].append(i)

# tag -> member reverse map (only tags that are used as ingredients)
tag_nodes = {n for n in consumers if n.startswith("#") and not n.startswith("#fluid:")}
tag_nodes |= {n for n in consumers if n.startswith("#fluid:")}
member_of = defaultdict(list)
for tn in tag_nodes:
    for m in tag_nodes_members(tn):
        member_of[m].append(tn)


# ----------------------------------------------------------------------------- base sources
GEAR_RE = re.compile(r"_(sword|axe|pickaxe|shovel|hoe|helmet|chestplate|leggings|boots|block|arrow|bow|crossbow|shield)$")


def entity_sources(item):
    out = []
    if GEAR_RE.search(item) or "spawn_egg" in item:
        return out
    for t in LOOT.get(item, []):
        ns, _, p = t.partition(":")
        if p.startswith("entities/"):
            out.append(t)
    return out


def block_sources(item):
    out = []
    for t in LOOT.get(item, []):
        ns, _, p = t.partition(":")
        if p.startswith("blocks/") and p[len("blocks/"):] != item.split(":")[1] and ("ore" in p or "cluster" in p or "geode" in p):
            out.append(t)
    return out


def tag_families(item):
    fam = []
    for tn in member_of.get(item, []):
        fam.append(tn[1:])
    return fam


_tagsets_by_item = None


def item_tags(item):
    global _tagsets_by_item
    if _tagsets_by_item is None:
        _tagsets_by_item = defaultdict(set)
        for t in TAGS:
            if t.startswith("c:ores/") or t.startswith("c:raw_materials/") or t.startswith("c:ingots/") or t.startswith("c:gems/") or t.startswith("c:dusts/"):
                for m in members(t):
                    _tagsets_by_item[m].add(t)
    return _tagsets_by_item.get(item, ())


def base_source(node):
    """-> (kind, cost, info) or None.  kind in raw|dimension|mob_drop|boss_drop|farming|unknown"""
    if node.startswith("#") or node.startswith("fluid:") or node.startswith("chem:"):
        if node in ("fluid:minecraft:water", "fluid:minecraft:lava"):
            return ("raw", 1.0, "world fluid")
        return None
    if node in HNN_PRED:
        ent = HNN_PRED[node].split(":")[-1]
        boss = ent in BOSS_NAMES
        return ("boss_drop" if boss else "mob_drop", 200.0 if boss else 12.0,
                {"basis": "HNN: data model for %s must be levelled by kills (Deep Learner) then Sim Chamber makes predictions" % HNN_PRED[node]})
    best = None

    def offer(k, c, info):
        nonlocal best
        if best is None or c < best[1]:
            best = (k, c, info)

    if node in VANILLA_BOSS:
        offer("boss_drop", 200.0, {"mob": VANILLA_BOSS[node], "basis": "vanilla knowledge (guess); vanilla loot tables not in pack files"})
    if node in VANILLA_RAW:
        if node in MOB_DROP_GUESS:
            offer("mob_drop", 8.0, {"basis": "vanilla knowledge (guess)"})
        else:
            offer("raw", 1.0, {"basis": "vanilla raw/world resource (guess)"})
    for t in entity_sources(node):
        low = t.lower()
        ename = low.split(":", 1)[1][len("entities/"):]
        boss = (ename in BOSS_NAMES or low.split(":", 1)[1].startswith("bosses/") or "/bosses/" in low) and "mob_grinding" not in low
        if low.startswith("occultism:battlefield"):
            continue  # occultism ritual loot, not a world mob drop
        offer("boss_drop" if boss else "mob_drop", 200.0 if boss else 12.0, {"loot_table": t, "basis": "loot table in jar"})
    for tg in item_tags(node):
        mat = tg.split("/", 1)[1] if "/" in tg else ""
        base_mat = mat in BASE_MATERIALS
        if base_mat:
            fam = tg.split("/")[0].split(":")[1]
            if mat in DIM_MATERIALS:
                offer("dimension", 4.0, {"tag": tg, "basis": "allthemodium family; mined in Mining/Other/Beyond dimensions (not verified from files)"})
            elif fam in ("ores", "raw_materials", "ingots", "gems", "dusts"):
                offer("raw", 1.5 if fam != "dusts" else 2.0, {"tag": tg, "basis": "base material tag"})
    bs = block_sources(node)
    if bs and node.split(":")[0] != "minecraft":
        ns, p = node.split(":")
        if node.startswith("allthemodium:") and any(m in p for m in DIM_MATERIALS):
            offer("dimension", 4.0, {"loot_table": bs[0], "basis": "ore loot table"})
        else:
            offer("raw", 2.0, {"loot_table": bs[0], "basis": "block loot table (mined)"})
    ns, _, p = node.partition(":")
    if ns in ("mysticalagriculture", "mysticalagradditions") and p.endswith("_essence"):
        offer("farming", 6.0, {"basis": "Mystical Agriculture crop essence (no recipe; assumed crop harvest)"})
    return best


# ----------------------------------------------------------------------------- cost fixpoint
cost = {}
RAW_LOCK = set()     # nodes whose base source is raw/dimension/vanilla-raw: never replaced by a recipe ("stop at raw")
best_src = {}   # node -> ("source", kind, cost, info) | ("recipe", idx)
universe = set(by_out) | set(consumers)
for i in recipes:
    pass
for n in list(universe):
    if n.startswith("#"):
        continue
    bs = base_source(n)
    if bs:
        cost[n] = bs[1]
        best_src[n] = ("source",) + bs
        if bs[0] in ("raw", "dimension") or n in VANILLA_RAW:
            RAW_LOCK.add(n)
# leaves: nodes consumed but with no producing recipe and no source
for n in list(consumers):
    if n.startswith("#") or n in cost:
        continue
    if n not in by_out:
        if n.startswith("fluid:") or n.startswith("chem:"):
            cost[n] = 50.0
            best_src[n] = ("source", "unknown", 50.0, {"basis": "no recipe found (fluid/chemical)"})
        elif n.startswith("minecraft:"):
            cost[n] = 3.0
            best_src[n] = ("source", "vanilla_assumed", 3.0, {"basis": "vanilla item, vanilla recipes are not in the pack files; assumed craftable/obtainable (GUESS)"})
        else:
            cost[n] = UNKNOWN_LEAF
            best_src[n] = ("source", "unknown", UNKNOWN_LEAF, {"basis": "no recipe in files and no known source"})
# tag nodes initial; a tag with no known members becomes an unresolved leaf (cost 1000)
for tn in tag_nodes:
    if not tag_nodes_members(tn):
        cost[tn] = UNKNOWN_LEAF
        best_src[tn] = ("source", "unknown", UNKNOWN_LEAF, {"basis": "tag has no members in pack files (vanilla/NeoForge/unknown tag)"})
        continue
    c = min((cost.get(m, INF) for m in tag_nodes_members(tn)), default=INF)
    if c < INF:
        cost[tn] = c


UNREACH = 5000.0   # cost assumed for an ingredient with no reachable acquisition path (cycle-only or unknown tag)


def recipe_cost(ri, relaxed=False):
    """strict: INF if any ingredient has no grounded source (least fixpoint, no spurious cycles).
    relaxed: used only to choose a recipe for a node that has no grounded cost (so its subtree is still shown)."""
    r = recipes[ri]
    tot = r["pen"]
    for ing in r["ins"]:
        c = min((cost.get(o, INF) for o in ing["opts"]), default=INF)
        if c == INF:
            if not relaxed:
                return INF
            c = UNREACH
        tot += ing["n"] * c
    return tot / r["yield"]


pq = [(c, n) for n, c in cost.items() if not n.startswith("#")]
heapq.heapify(pq)
# worklist relaxation (costs may drop when yield>1, so use SPFA style with a queue)
queue = deque(cost.keys())
inq = set(queue)
steps = 0
while queue:
    n = queue.popleft()
    inq.discard(n)
    steps += 1
    # tag parents
    for tn in member_of.get(n, ()):
        if cost.get(n, INF) < cost.get(tn, INF):
            cost[tn] = cost[n]
            if tn not in inq:
                queue.append(tn)
                inq.add(tn)
    for ri in consumers.get(n, ()):
        c = recipe_cost(ri)
        o = recipes[ri]["out"]
        if o in RAW_LOCK:
            continue
        if c < cost.get(o, INF) - 1e-9:
            cost[o] = c
            best_src[o] = ("recipe", ri)
            if o not in inq:
                queue.append(o)
                inq.add(o)
    if steps > 20_000_000:
        break
print("fixpoint steps", steps, "nodes with cost", len(cost))


def cands(node):
    """all candidate recipes sorted by cost, each (cost, ri)"""
    out = []
    grounded = cost.get(node, INF) < INF
    for ri in by_out.get(node, ()):
        c = recipe_cost(ri, relaxed=not grounded)
        if c < INF:
            out.append((c, ri))
    out.sort()
    return out


def best_option(opts):
    """cheapest (node, cost) among ingredient options (tag -> member)"""
    bestn, bc = None, INF
    for o in opts:
        if o.startswith("#"):
            ms = tag_nodes_members(o)
            if not ms:
                if cost.get(o, INF) < bc:
                    bestn, bc = o, cost[o]
                continue
            for m in sorted(ms, key=lambda m: (cost.get(m, INF), ns_rank(m), m)):
                c = cost.get(m, INF)
                if c < bc - 1e-9 or (abs(c - bc) < 1e-9 and bestn and ns_rank(m) < ns_rank(bestn)):
                    bestn, bc = m, c
                break
        else:
            c = cost.get(o, INF)
            if c < bc - 1e-9:
                bestn, bc = o, c
    if bestn is None and opts:   # nothing grounded: pick the first non-tag option (shown as unresolved)
        bestn = next((o for o in opts if not o.startswith("#")), opts[0])
        bc = UNREACH
    return bestn, bc


# ----------------------------------------------------------------------------- expansion
class Node:
    __slots__ = ("id", "info")


def parse_route_item(txt):
    m = re.match(r"^([a-z0-9_.\-]+:[a-z0-9_./\-]+)", txt)
    base = m.group(1)
    variant = None
    if "(Awakened)" in txt or "awakened" in txt.lower():
        variant = "awakened"
    if "(Infused)" in txt or "Infused" in txt:
        variant = "infused"
    return base, variant


def source_node(n, bsrc, depth, flags=()):
    kind, c, info = bsrc[1], bsrc[2], bsrc[3]
    method = {"raw": "raw", "dimension": "dimension", "mob_drop": "mob_drop", "boss_drop": "boss_drop",
              "farming": "farming", "unknown": "unresolved", "vanilla_assumed": "grid"}[kind]
    turtle = {"raw": "ok", "dimension": "hard", "mob_drop": "hard", "boss_drop": "blocked", "farming": "machine",
              "unknown": "unknown", "vanilla_assumed": "ok"}[kind]
    if n in ("minecraft:dragon_egg",):
        turtle = "blocked"
    return {"id": n, "recipe": None, "type": None, "method": method, "turtle": turtle, "inputs": [], "depth": depth,
            "source": info, "base_cost": c, "flags": list(flags) + (["vanilla-recipe-not-in-files(assumed)"] if kind == "vanilla_assumed" else [])}


def expand_route(root_inputs, label):
    nodes = {}
    order = []
    state = {}

    def resolve(n, depth, stack):
        if n in nodes:
            nodes[n]["depth"] = min(nodes[n]["depth"], depth)
            return
        if depth > MAX_DEPTH:
            nodes[n] = {"id": n, "recipe": None, "type": None, "method": "unresolved", "turtle": "unknown", "inputs": [],
                        "depth": depth, "flags": ["depth-limit-12"]}
            return
        if n in BANNED:
            nodes[n] = {"id": n, "recipe": None, "type": None, "method": "unresolved", "turtle": "blocked", "inputs": [],
                        "depth": depth, "flags": ["circular: needs an already-crafted ATM Star / ATM Star Block"]}
            return
        bs = best_src.get(n)
        cl = cands(n)
        pick = None
        # choose recipe unless a base source is cheaper
        if bs and bs[0] == "source" and (not cl or bs[2] <= cl[0][0]):
            nodes[n] = source_node(n, bs, depth)
            if dropped_by_out.get(n):
                nodes[n]["circular_recipes_dropped"] = dropped_by_out[n]
            if cl:
                nodes[n]["alternatives"] = alt_list(cl[:3])
            return
        for c, ri in cl:
            r = recipes[ri]
            chosen = []
            ok = True
            for ing in r["ins"]:
                cn, cc = best_option(ing["opts"])
                if cn is None or cn in stack or cn == n:
                    ok = False
                    break
                chosen.append((cn, ing, ing["opts"]))
            if ok:
                pick = (c, ri, chosen)
                break
        if not pick:
            nodes[n] = {"id": n, "recipe": None, "type": None, "method": "unresolved", "turtle": "unknown", "inputs": [],
                        "depth": depth, "flags": ["no-recipe-found" if not cl else "only-cyclic-recipes"],
                        "source": (bs[3] if bs and bs[0] == "source" else None)}
            if dropped_by_out.get(n):
                nodes[n]["circular_recipes_dropped"] = dropped_by_out[n]
            return
        c, ri, chosen = pick
        r = recipes[ri]
        node = {"id": n, "recipe": r["rid"], "type": r["type"], "method": r["method"], "turtle": r["turtle"],
                "yield": r["yield"], "inputs": [], "depth": depth, "cost_estimate": round(c, 3),
                "flags": r["flags"], "src": r["src"]}
        if r["extra"]:
            node["extra"] = r["extra"]
        if r["method"] == "multiblock":
            node["method"] = "multiblock"
        if n == "minecraft:dragon_egg":
            node["turtle"] = "hard"
            node["flags"] = node["flags"] + ["dragon egg: only renewable through the listed machine recipes (antimatter / Theurgy / Mystical Agriculture); vanilla source is the Ender Dragon fight"]
        nodes[n] = node
        for cn, ing, opts in chosen:
            entry = {"id": cn, "count": ing["count"]}
            if len(opts) > 1 or opts[0].startswith("#"):
                entry["from"] = opts if len(opts) <= 4 else opts[:4] + ["..."]
            node["inputs"].append(entry)
        if len(cl) > 1:
            node["alternatives"] = alt_list([x for x in cl if x[1] != ri][:3])
        for cn, ing, opts in chosen:
            resolve(cn, depth + 1, stack | {n})

    def alt_list(cl):
        return [{"recipe": recipes[ri]["rid"], "type": recipes[ri]["type"], "cost": round(c, 2)} for c, ri in cl]

    # BFS-ish depth: run resolve then recompute depth by BFS over chosen inputs
    root = {"id": "allthetweaks:atm_star", "recipe": label, "type": "modern_industrialization:star_altar", "method": "multiblock",
            "turtle": "machine", "inputs": [{"id": i, "count": c} for i, c in root_inputs], "depth": 0, "yield": 1}
    for i, c in root_inputs:
        resolve(i, 1, frozenset())
    # BFS depth recompute
    depth = {}
    dq = deque([(i, 1) for i, c in root_inputs])
    while dq:
        n, d = dq.popleft()
        if n in depth and depth[n] <= d:
            continue
        depth[n] = d
        for inp in nodes.get(n, {}).get("inputs", []):
            dq.append((inp["id"], d + 1))
    for n, node in nodes.items():
        node["depth"] = depth.get(n, node["depth"])
    return root, nodes


def totals(root, nodes):
    # topological order via DFS postorder
    visiting, done, order = set(), set(), []

    def dfs(n):
        if n in done:
            return
        if n in visiting:
            return
        visiting.add(n)
        for inp in nodes[n]["inputs"]:
            if inp["id"] in nodes:
                dfs(inp["id"])
        visiting.discard(n)
        done.add(n)
        order.append(n)

    demand = defaultdict(float)
    for inp in root["inputs"]:
        demand[inp["id"]] += inp["count"]
        dfs(inp["id"])
    crafts = {}
    for n in reversed(order):
        node = nodes[n]
        d = demand[n]
        if node["inputs"]:
            y = node.get("yield") or 1
            k = math.ceil(d / y - 1e-9)
            crafts[n] = k
            for inp in node["inputs"]:
                u = inp["count"]
                nm = inp["id"]
                if nm.startswith("fluid:") or nm.startswith("chem:"):
                    pass
                demand[nm] += k * u
    return demand, crafts


def main():
    routes = {}
    alts = tree["recipes"]["allthetweaks:atm_star"]["alt"]
    parsed = {}
    for a, key in zip(alts, ("A", "B")):
        items = []
        for inp in a["inputs"]:
            base, var = parse_route_item(inp["id"])
            n = base + ("[%s]" % var if var else "")
            items.append((n, inp["count"]))
        parsed[key] = (a["label"], items)
    # sanity vs. recipe index
    check = {}
    for e in INDEX.get("allthetweaks:atm_star", []):
        if e["type"].endswith("star_altar"):
            check[e["recipe_id"]] = [(i["item"], i.get("count", 1)) for i in e["ingredients"] if "item" in i]
    all_nodes = {}
    raw_totals = {}
    closure = {"_meta": {
        "generated_by": "tools/close_tree.py", "max_depth": MAX_DEPTH,
        "method_values": ["grid", "machine:<type>", "multiblock", "ritual", "boss_drop", "mob_drop", "dimension", "farming", "raw", "unresolved"],
        "turtle_values": ["ok", "machine", "hard", "blocked", "unknown"],
        "recipe_selection": "cheapest by cost fixpoint (type penalty + sum count*cost / yield); tag -> cheapest member; "
                            "KubeJS-removed jar recipes excluded; conditional (neoforge:conditions) recipes kept with a small penalty and NOT evaluated",
        "guesses": ["VANILLA_RAW / MOB_DROP_GUESS / VANILLA_BOSS sets (vanilla recipes+loot are not in pack files)",
                    "base-material tags treated as raw (ingot/gem/ore level) for BASE_MATERIALS",
                    "allthemodium/vibranium/unobtainium sources labelled 'dimension' (location not verified)",
                    "Mystical Agriculture essences without a recipe labelled 'farming'",
                    "loot drop chances/rolls are not modelled; each mob/boss drop counted as 1 item per kill"],
        "recipe_index_route_check": check,
        "guessed_tags_note": "tags empty in pack files (defined by vanilla/NeoForge) replaced by guessed members",
    }, "routes": {}}
    for key in ("A", "B"):
        label, items = parsed[key]
        root, nodes = expand_route(items, label)
        demand, crafts = totals(root, nodes)
        leaves = {}
        for n, node in nodes.items():
            if not node["inputs"]:
                leaves[n] = {"amount": demand[n] if not (n.startswith("fluid:") or n.startswith("chem:")) else demand[n],
                             "method": node["method"], "turtle": node["turtle"], "source": node.get("source"),
                             "unit": "mB" if n.startswith(("fluid:", "chem:")) else "items"}
        bymethod = defaultdict(lambda: defaultdict(float))
        for n, l in leaves.items():
            bymethod[l["method"]][n] = l["amount"]
        # worst turtle rating in subtree
        rank = {"ok": 0, "machine": 1, "hard": 2, "unknown": 3, "blocked": 4}
        sub = {}

        def worst(n, seen=()):
            if n in sub:
                return sub[n]
            node = nodes[n]
            w = node["turtle"]
            for inp in node["inputs"]:
                if inp["id"] in nodes and inp["id"] not in seen:
                    cw = worst(inp["id"], seen + (n,))
                    if rank[cw] > rank[w]:
                        w = cw
            sub[n] = w
            return w

        for n in nodes:
            nodes[n]["turtle_subtree_worst"] = worst(n)
            nodes[n]["crafts_needed"] = crafts.get(n)
            nodes[n]["total_demand"] = round(demand[n], 3)
        root["turtle_subtree_worst"] = max((sub[i["id"]] for i in root["inputs"]), key=lambda t: rank[t])
        closure["routes"][key] = {"label": label, "root": root, "nodes": nodes,
                                  "n_nodes": len(nodes),
                                  "max_depth_seen": max(n["depth"] for n in nodes.values())}
        raw_totals[key] = {"label": label,
                           "leaf_totals": {m: {k: round(v, 3) for k, v in sorted(d.items(), key=lambda kv: -kv[1])} for m, d in bymethod.items()},
                           "n_crafts_by_recipe_type": dict(sorted(
                               defaultdict(int, {}).items())),
                           }
        ct = defaultdict(int)
        for n, k in crafts.items():
            ct[nodes[n]["type"] or "?"] += k
        raw_totals[key]["n_crafts_by_recipe_type"] = dict(sorted(ct.items(), key=lambda kv: -kv[1])[:40])
        raw_totals[key]["blocked_or_hard_leaves"] = {n: l for n, l in leaves.items() if l["turtle"] in ("blocked", "hard", "unknown")}
    # compression ratio check from recipes
    comp = {}
    for lvl in (1, 2, 3):
        n = "allthecompressed:nether_star_block_%dx" % lvl
        for ri in by_out.get(n, []):
            r = recipes[ri]
            if r["rid"].startswith("allthecompressed:compress/"):
                comp[n] = {"recipe": r["rid"], "inputs": [(i["opts"][0], i["count"]) for i in r["ins"]]}
    base = 1
    for lvl in (1, 2, 3):
        base *= 9
    comp["allthetweaks:nether_star_block"] = {"recipe": "allthetweaks:nether_star_block", "inputs": [("#c:nether_stars", 9)]}
    raw_totals["_assumptions"] = {
        "nether_star_block_3x": {
            "per_recipe": "allthecompressed:compress/nether_star_block_{1,2,3}x each = 9 of the previous tier; 1x = 9 allthetweaks:nether_star_block; "
                          "allthetweaks:nether_star_block = 9 #c:nether_stars (recipe allthetweaks:nether_star_block)",
            "ratio_blocks_per_3x": 9 ** 3, "nether_stars_per_3x": 9 ** 3 * 9,
            "route_A_total_nether_stars_for_15x_3x_blocks": 15 * 9 ** 3 * 9,
            "evidence": comp,
        },
        "yields": "each node crafted ceil(total demand / recipe yield) times, aggregated over the whole route DAG; byproducts ignored",
        "chance_outputs": "recipe yield multiplied by output chance (expected value)",
        "fluids": "fluid/chemical amounts in mB (Mekanism chemicals mB)",
        "boss_mob_drops": "1 item per kill assumed; real loot rolls/chances not modelled",
        "tag_choice": "cheapest member by cost fixpoint, tie by namespace preference",
        "conditions": "neoforge:conditions are NOT evaluated (flag 'conditional'); a chosen conditional recipe may be disabled in-game",
        "route_B_shards": "atm_star_shard has NO crafting recipe in the jars; see data answers. Raw totals for B treat shard via cheapest listed source.",
    }
    closure["_meta"]["guessed_tags"] = GUESSED_TAGS
    json.dump(closure, open(os.path.join(DATA, "atm_star_closure.json"), "w"), indent=1)
    json.dump(raw_totals, open(os.path.join(DATA, "atm_star_raw_totals.json"), "w"), indent=1)
    # extend the partial tree with a pointer (nothing deleted)
    tree["closure"] = {"file": "data/atm_star_closure.json", "raw_totals": "data/atm_star_raw_totals.json",
                       "note": "generated by tools/close_tree.py; see docs/TREE_ANALYSIS.md"}
    json.dump(tree, open(os.path.join(DATA, "atm_star_tree.json"), "w"), indent=2)
    for key in ("A", "B"):
        c = closure["routes"][key]
        print(key, c["n_nodes"], "nodes, max depth", c["max_depth_seen"])
        for m, d in raw_totals[key]["leaf_totals"].items():
            print("  ", m, len(d), "leaves; top:", list(d.items())[:6])


if __name__ == "__main__":
    main()
