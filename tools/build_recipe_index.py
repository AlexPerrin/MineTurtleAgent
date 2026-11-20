#!/usr/bin/env python3
"""Build a recipe index from an ATM10 server pack (read/extract only, nothing is executed).

Run:  python3 -I /home/alex/MineTurtleAgent/tools/build_recipe_index.py [serverfiles] [out_dir]

Sources, later ones override earlier ones with the same recipe id:
  1. mods/*.jar (+ nested META-INF/jarjar/*.jar): data/<ns>/recipe(s)/**.json, tags, loot tables (json only, via zipfile)
  2. datapacks/ (zips or dirs)
  3. kubejs/data/** (acts as a datapack)
  4. kubejs/server_scripts/**.js parsed AS TEXT (never run) -> added recipes / removals / tag additions

Outputs (out_dir):
  recipe_index.json : {_meta, index{output_id:[entry]}, tags{tag:[values]}, removals[], overridden{recipe_id:[why]}, ...}
  loot_index.json   : {item_id:[loot_table_id]}  (+ hostilenetworks data models)
"""
import io
import json
import os
import re
import sys
import tomllib
import zipfile
from collections import defaultdict

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import kubejs_text as kt  # noqa: E402

SERVER = sys.argv[1] if len(sys.argv) > 1 else "/home/alex/atm10-data/serverfiles"
OUT = sys.argv[2] if len(sys.argv) > 2 else "/home/alex/MineTurtleAgent/data"

RECIPE_RE = re.compile(r"^data/([^/]+)/recipes?/(.+)\.json$")
TAG_RE = re.compile(r"^data/([^/]+)/tags/(items?|fluids?)/(.+)\.json$")
LOOT_RE = re.compile(r"^data/([^/]+)/loot_tables?/(.+)\.json$")
LOOTMOD_RE = re.compile(r"^data/([^/]+)/loot_modifiers/(.+)\.json$")
MODEL_RE = re.compile(r"^data/(hostilenetworks)/data_models/(.+)\.json$")
RITUAL_RE = re.compile(r"^data/([^/]+)/forbidden_arcanus/hephaestus_forge/ritual/(.+)\.json$")

COUNT_KEYS = ("count", "amount", "Count", "quantity")
SKIP_KEYS = {"neoforge:conditions", "fabric:load_conditions", "conditions", "type", "category", "group",
             "show_notification", "components", "icon", "id_prefix"}
ALT_KEYS = {"ingredient", "base", "addition", "template", "input", "reagent", "children", "key_value", "material"}
BARE_KEYS = {"ingredient", "input", "base", "addition", "template", "reagent", "result", "output", "catalyst",
             "ingredients", "inputs", "results", "outputs", "pedestalItems"}
OUT_RE = re.compile(r"result|output|product", re.I)
NUM_EXTRA = ("energy", "time", "duration", "eu", "processingtime", "processing_time", "cookingtime",
             "sourcecost", "experience", "power", "temperature", "ticks", "energy_cost", "energycost")
IDRE = re.compile(r"^#?[a-z0-9_.\-]+:[a-z0-9_./\-]+$")


# ----------------------------------------------------------------------------- JSON recipe extraction
def ref_from_dict(d, role, inherit, pathkeys):
    """Return list of ref dicts found directly in d (item/tag/fluid), or None if d is not a ref."""
    cnt = None
    for k in COUNT_KEYS:
        if isinstance(d.get(k), (int, float)):
            cnt = d[k]
            break
    if cnt is None:
        cnt = inherit
    chance = d.get("chance") if isinstance(d.get("chance"), (int, float)) else None
    fluidctx = any("fluid" in p.lower() or "gas" in p.lower() or "chemical" in p.lower() for p in pathkeys)
    refs = []
    for key, kind in (("item", "item"), ("tag", "tag"), ("fluid", "fluid"), ("fluid_tag", "fluid_tag"),
                      ("items", "item"), ("fluids", "fluid"), ("chemical", "chemical"), ("gas", "chemical"),
                      ("slurry", "chemical"), ("infuse_type", "chemical"), ("pigment", "chemical"),
                      ("block", "block")):
        v = d.get(key)
        if isinstance(v, str) and IDRE.match(v):
            if v.startswith("#"):
                kind2, v2 = ("tag" if kind in ("item", "tag") else "fluid_tag"), v[1:]
            else:
                kind2, v2 = kind, v
            if kind2 == "item" and fluidctx and key != "item":
                kind2 = "fluid"
            refs.append((kind2, v2))
        elif isinstance(v, list) and key in ("items", "fluids") and all(isinstance(x, str) for x in v) and v:
            for x in v:
                if IDRE.match(x):
                    refs.append(("tag" if x.startswith("#") else kind, x.lstrip("#")))
    if not refs and CUR_TYPE[0].startswith("mekanism:") and isinstance(d.get("id"), str) and IDRE.match(d["id"]) \
            and "amount" in d and "count" not in d and not fluidctx:
        refs.append(("chemical", d["id"]))  # Mekanism 1.21 chemical stacks: {"amount": mB, "id": chemical}
    if not refs and fluidctx and isinstance(d.get("name"), str) and IDRE.match(d["name"]):
        refs.append(("fluid", d["name"]))
    if not refs and isinstance(d.get("id"), str) and IDRE.match(d["id"]) and ("count" in d or OUT_RE.search("/".join(pathkeys)) or "components" in d or len(d) <= 3):
        kind = "fluid" if fluidctx else "item"
        refs.append((kind, d["id"].lstrip("#")))
    if not refs:
        return None
    out = []
    comp = d.get("components") if isinstance(d.get("components"), dict) else None
    for kind, v in refs:
        r = {kind: v}
        if cnt is not None:
            r["count"] = cnt
        if chance is not None:
            r["chance"] = chance
        if comp:
            r["comp"] = json.dumps(comp, separators=(",", ":"))[:160]
        out.append(r)
    return out


def walk(node, pathkeys, ins, outs, inherit=None, alt_ctx=False):
    role_out = any(OUT_RE.search(p) for p in pathkeys if isinstance(p, str))
    sink = outs if role_out else ins
    if isinstance(node, dict):
        refs = ref_from_dict(node, role_out, inherit, pathkeys)
        if refs is not None:
            if len(refs) > 1:
                sink.append({**refs[0], "alt": refs[1:]})
            else:
                sink.append(refs[0])
            # nested "item": {...} etc not needed
            return
        c = None
        for k in COUNT_KEYS:
            if isinstance(node.get(k), (int, float)):
                c = node[k]
        n_in, n_out = len(ins), len(outs)
        for k, v in node.items():
            if k in SKIP_KEYS or k == "pattern":
                continue
            if k == "key" and isinstance(v, dict) and "pattern" in node:
                continue
            walk(v, pathkeys + [k], ins, outs, c if c is not None else inherit)
        ch = node.get("chance")
        if isinstance(ch, (int, float)) and not isinstance(ch, bool):
            for r in ins[n_in:] + outs[n_out:]:
                r.setdefault("chance", ch)
    elif isinstance(node, list):
        last = pathkeys[-1] if pathkeys else ""
        if last in ALT_KEYS and node and all(isinstance(x, (dict, str)) for x in node):
            tmp_in, tmp_out = [], []
            for x in node:
                walk(x, pathkeys, tmp_in, tmp_out, inherit)
            tmp = tmp_out if role_out else tmp_in
            if len(tmp) > 1:
                sink.append({**tmp[0], "alt": tmp[1:]})
            else:
                sink.extend(tmp)
            return
        for x in node:
            walk(x, pathkeys, ins, outs, inherit)
    elif isinstance(node, str):
        last = pathkeys[-1] if pathkeys else ""
        if last in BARE_KEYS and IDRE.match(node):
            r = {"tag": node[1:]} if node.startswith("#") else {"item": node}
            if inherit is not None:
                r["count"] = inherit
            sink.append(r)


def merge(refs):
    out = []
    idx = {}
    for r in refs:
        key = None
        if "alt" not in r and "chance" not in r:
            kind = [k for k in ("item", "tag", "fluid", "fluid_tag", "chemical", "block") if k in r]
            if kind:
                key = (kind[0], r[kind[0]])
        if key and key in idx:
            o = out[idx[key]]
            o["count"] = (o.get("count") or 1) + (r.get("count") or 1)
        else:
            if key:
                idx[key] = len(out)
            out.append(dict(r))
    return out


CUR_TYPE = [""]


def extract_json(j):
    ins, outs = [], []
    CUR_TYPE[0] = j.get("type", "") if isinstance(j, dict) and isinstance(j.get("type"), str) else ""
    if not isinstance(j, dict):
        return ins, outs, {}
    shaped = isinstance(j.get("pattern"), list) and isinstance(j.get("key"), dict)
    if shaped:
        cnt = defaultdict(int)
        for row in j["pattern"]:
            if isinstance(row, str):
                for ch in row:
                    cnt[ch] += 1
        for sym, v in j["key"].items():
            tmp_in, tmp_out = [], []
            walk(v, ["ingredient"], tmp_in, tmp_out)
            if tmp_in:
                first = dict(tmp_in[0])
                first["count"] = cnt.get(sym, 1)
                if len(tmp_in) > 1 and "alt" not in first:
                    first["alt"] = tmp_in[1:]
                ins.append(first)
    for k, v in j.items():
        if k in SKIP_KEYS or (shaped and k in ("key", "pattern")):
            continue
        walk(v, [k], ins, outs)
    extra = {}
    for k, v in j.items():
        if isinstance(v, (int, float)) and not isinstance(v, bool) and k.lower() in NUM_EXTRA:
            extra[k] = v
        elif k in ("essences",) and isinstance(v, dict):
            extra[k] = v
        elif k in ("enhancers", "forge_tier", "magic_circle") and v is not None:
            extra[k] = v
    return merge(ins), merge(outs), extra


def ref_id(r):
    for k in ("item", "tag", "fluid", "fluid_tag", "chemical", "block"):
        if k in r:
            return r[k]
    return None


def out_key(r):
    if "item" in r:
        return r["item"]
    if "tag" in r:
        return "#" + r["tag"]
    if "fluid" in r:
        return "fluid:" + r["fluid"]
    if "chemical" in r:
        return "chem:" + r["chemical"]
    return None


# ----------------------------------------------------------------------------- sources
class Store:
    def __init__(self):
        self.recipes = {}      # id -> dict(type, ins, outs, extra, src, flags)
        self.tags = defaultdict(lambda: {"values": [], "replace": False, "src": set()})
        self.loot = defaultdict(set)
        self.models = {}
        self.lootmods = []
        self.mods = {"minecraft", "neoforge", "kubejs", "c"}
        self.removals = []
        self.replacements = []
        self.errors = []
        self.stats = defaultdict(int)

    def add_recipe(self, rid, rtype, ins, outs, extra, src, flags=(), cond=None):
        prev = self.recipes.get(rid)
        e = {"type": rtype, "ins": ins, "outs": outs, "extra": extra, "src": src, "flags": list(flags), "cond": cond}
        if prev:
            e["flags"].append("overrides:" + prev["src"])
        self.recipes[rid] = e

    def add_tag(self, tid, values, replace, src):
        t = self.tags[tid]
        if replace:
            t["values"] = []
        for v in values:
            if isinstance(v, dict):
                v = v.get("id")
            if isinstance(v, str) and v not in t["values"]:
                t["values"].append(v)
        t["src"].add(src)


def load_json(b):
    try:
        return json.loads(b.decode("utf-8-sig"))
    except Exception:
        try:
            txt = b.decode("utf-8-sig", "replace")
            txt = re.sub(r"^\s*//.*$", "", txt, flags=re.M)
            txt = re.sub(r",(\s*[}\]])", r"\1", txt)
            return json.loads(txt)
        except Exception:
            return None


def loot_items(j):
    out = set()

    def rec(n):
        if isinstance(n, dict):
            if n.get("type") in ("minecraft:item", "item") and isinstance(n.get("name"), str):
                out.add(n["name"])
            for v in n.values():
                rec(v)
        elif isinstance(n, list):
            for v in n:
                rec(v)
    rec(j)
    return out


def handle_entry(store, name, data_fn, src):
    m = RECIPE_RE.match(name)
    if m:
        j = load_json(data_fn())
        if j is None:
            store.errors.append("bad json " + src + "!" + name)
            return
        rid = m.group(1) + ":" + m.group(2)
        if isinstance(j, dict):
            ins, outs, extra = extract_json(j)
            fl = []
            if j.get("neoforge:conditions"):
                fl.append("conditional")
            if fl:
                extra["conditions"] = json.dumps(j["neoforge:conditions"])[:300]
            rt = j.get("type", "?")
            if isinstance(rt, str) and ":" not in rt:
                rt = "minecraft:" + rt
            store.add_recipe(rid, rt, ins, outs, extra, src, fl, j.get("neoforge:conditions") or None)
            store.stats["recipes"] += 1
        return
    m = RITUAL_RE.match(name)
    if m:
        j = load_json(data_fn())
        if isinstance(j, dict):
            ins, outs, extra = extract_json(j)
            rid = m.group(1) + ":forbidden_arcanus/hephaestus_forge/ritual/" + m.group(2)
            store.add_recipe(rid, "forbidden_arcanus:hephaestus_forge_ritual", ins, outs, extra, src, ["ritual-data"])
        return
    m = TAG_RE.match(name)
    if m:
        j = load_json(data_fn())
        if isinstance(j, dict):
            kind = "fluid:" if m.group(2).startswith("fluid") else ""
            store.add_tag(kind + m.group(1) + ":" + m.group(3), j.get("values", []), j.get("replace", False), src)
        return
    m = LOOT_RE.match(name)
    if m:
        j = load_json(data_fn())
        if j is not None:
            tid = m.group(1) + ":" + m.group(2)
            for it in loot_items(j):
                store.loot[it].add(tid)
        return
    m = LOOTMOD_RE.match(name)
    if m:  # e.g. deeperdarker:add {item, conditions:[{condition: neoforge:loot_table_id, loot_table_id}]}
        j = load_json(data_fn())
        if isinstance(j, dict):
            tables, items = [], []

            def rec(n):
                if isinstance(n, dict):
                    if isinstance(n.get("loot_table_id"), str):
                        tables.append(n["loot_table_id"])
                    if isinstance(n.get("item"), str) and ":" in n["item"]:
                        items.append(n["item"])
                    for v in n.values():
                        rec(v)
                elif isinstance(n, list):
                    for v in n:
                        rec(v)
            rec(j)
            for it in items:
                for t in tables:
                    store.loot[it].add(t)
                    store.lootmods.append({"file": src + "!" + name, "item": it, "table": t})
        return
    m = MODEL_RE.match(name)
    if m:
        j = load_json(data_fn())
        if j is not None:
            store.models.setdefault(m.group(1) + ":" + m.group(2), {})["kubejs" if src.startswith("kubejs") else "jar"] = j


INTEREST = re.compile(r"^data/[^/]+/(recipes?/|loot_modifiers/|tags/(items?|fluids?)/|loot_tables?/|data_models/|forbidden_arcanus/hephaestus_forge/ritual/)")


def scan_zip(store, zf, src, depth=0):
    for info in zf.infolist():
        n = info.filename
        if n == "META-INF/neoforge.mods.toml":
            try:
                t = tomllib.loads(zf.read(n).decode("utf-8", "replace"))
                for m in t.get("mods", []):
                    if isinstance(m, dict) and m.get("modId"):
                        store.mods.add(m["modId"])
            except Exception as ex:
                store.errors.append("mods.toml %s: %s" % (src, ex))
        if n.endswith(".json") and INTEREST.match(n):
            handle_entry(store, n, lambda n=n: zf.read(n), src)
        elif n.startswith("META-INF/jarjar/") and n.endswith(".jar") and depth < 3:
            try:
                inner = zipfile.ZipFile(io.BytesIO(zf.read(n)))
                scan_zip(store, inner, src + "!" + os.path.basename(n), depth + 1)
            except Exception as ex:
                store.errors.append("nested jar %s: %s" % (n, ex))


def scan_dir(store, root, src):
    for dp, _, fns in os.walk(root):
        for fn in fns:
            full = os.path.join(dp, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if rel.endswith(".json") and INTEREST.match(rel):
                handle_entry(store, rel, lambda full=full: open(full, "rb").read(), src)


# ----------------------------------------------------------------------------- KubeJS text scan
BUILTIN_RECIPES = {"shaped", "shapeless", "custom", "smelting", "blasting", "smoking", "campfireCooking",
                   "stonecutting", "smithing", "shapelessKubejs"}
HELPERS = {  # imperative helper functions we cannot statically follow: name -> handler
    "energizing": "powah:energizing",
    "enchanting_apparatus": "ars_nouveau:enchanting_apparatus",
}


def tok_close(toks, i, o, c):
    d = 0
    while i < len(toks):
        t = toks[i]
        if t[0] == "p":
            if t[1] == o:
                d += 1
            elif t[1] == c:
                d -= 1
                if d == 0:
                    return i
        i += 1
    return len(toks) - 1


class KScan:
    def __init__(self, store, fname, toks):
        self.store = store
        self.f = fname
        self.toks = toks
        self.n = 0
        self.fnenv = {}

    def synth_id(self):
        self.n += 1
        return "kubejs:%s#%d" % (os.path.splitext(self.f)[0].replace(" ", "_"), self.n)

    # ---- helpers
    def ing_list(self, v):
        """Evaluated value -> list of ref dicts (each is one ingredient; alt kept)"""
        out = []
        if isinstance(v, list):
            # list given as ingredient list (shapeless) -> each element one ingredient
            for x in v:
                if isinstance(x, list):  # alt group
                    alts = kt.flatten_alts(x)
                    if alts:
                        out.append({**alts[0], "alt": alts[1:]} if len(alts) > 1 else alts[0])
                else:
                    r = kt.item_ref(x) if not isinstance(x, dict) else x
                    if r and not isinstance(r, kt.Unknown):
                        out.append(r)
        else:
            r = kt.item_ref(v) if not isinstance(v, dict) else v
            if r:
                out.append(r)
        return out

    def one_ing(self, v):
        alts = kt.flatten_alts(v)
        if not alts:
            return None
        return {**alts[0], "alt": alts[1:]} if len(alts) > 1 else dict(alts[0])

    def run(self, a, b, env, roots, mode, depth=0):
        toks = self.toks
        i = a
        env = dict(env)
        while i < b:
            t = toks[i]
            # --- for loops
            if t == ("id", "for") and i + 1 < b and toks[i + 1] == ("p", "("):
                close = tok_close(toks, i + 1, "(", ")")
                hdr = toks[i + 2:close]
                body_a, body_b, nxt = self.body_range(close + 1)
                handled = False
                try:
                    if len(hdr) >= 4 and hdr[0][1] in ("let", "const", "var") and hdr[2] == ("id", "of"):
                        var = hdr[1][1]
                        it = kt.eval_node(kt.Parser(hdr, 3).expr(), env)
                        if isinstance(it, list) and len(it) < 5000:
                            for el in it:
                                e2 = dict(env)
                                e2[var] = el
                                self.run(body_a, body_b, e2, roots, mode, depth)
                            handled = True
                        else:
                            e2 = dict(env)
                            e2[var] = kt.U
                            self.run(body_a, body_b, e2, roots, mode, depth)
                            handled = True
                    elif len(hdr) > 6 and hdr[0][1] in ("let", "const", "var") and hdr[2] == ("p", "="):
                        var = hdr[1][1]
                        p = kt.Parser(hdr, 3)
                        start = kt.eval_node(p.expr(), env)
                        p.i += 1  # ;
                        cond = p.expr()
                        if cond[0] == "bin":
                            lim = kt.eval_node(cond[3], env)
                            op = cond[1]
                            if isinstance(start, (int, float)) and isinstance(lim, (int, float)):
                                end = int(lim) + (1 if op == "<=" else 0)
                                for k in range(int(start), min(end, int(start) + 2000)):
                                    e2 = dict(env)
                                    e2[var] = k
                                    self.run(body_a, body_b, e2, roots, mode, depth)
                                handled = True
                except kt.ParseError:
                    pass
                if not handled:
                    self.run(body_a, body_b, env, roots, mode, depth)
                i = nxt
                continue
            # --- function declarations
            if t == ("id", "function") and i + 2 < b and toks[i + 1][0] == "id" and toks[i + 2] == ("p", "("):
                name = toks[i + 1][1]
                c1 = tok_close(toks, i + 2, "(", ")")
                params = [x[1] for x in toks[i + 3:c1] if x[0] == "id"]
                c2 = tok_close(toks, c1 + 1, "{", "}")
                env[name] = ("fn", params, (c1 + 2, c2))
                i = c2 + 1
                continue
            # --- declarations
            if t[0] == "id" and t[1] in ("let", "const", "var") and i + 2 < b and toks[i + 1][0] == "id" and toks[i + 2] == ("p", "="):
                name = toks[i + 1][1]
                try:
                    p = kt.Parser(toks, i + 3)
                    node = p.expr()
                    segs = kt.flatten_chain(node)
                    if segs and segs[0][0] == "name" and (segs[0][1] in roots or segs[0][1] in env and isinstance(env.get(segs[0][1]), tuple) and env[segs[0][1]][0] == "alias") and not any(s[0] == "call" for s in segs):
                        base = segs
                        if segs[0][1] in env and isinstance(env[segs[0][1]], tuple) and env[segs[0][1]][0] == "alias":
                            base = list(env[segs[0][1]][1]) + segs[1:]
                        env[name] = ("alias", base)
                    elif node[0] == "fn":
                        env[name] = ("fn", node[1], node[2])
                    else:
                        env[name] = kt.eval_node(node, env)
                except kt.ParseError:
                    env[name] = kt.U
                i += 3
                continue
            # --- chains
            if t[0] == "id" and not (i > a and toks[i - 1] == ("p", ".")):
                try:
                    p = kt.Parser(toks, i)
                    node = p.postfix()
                    end = p.i
                except kt.ParseError:
                    i += 1
                    continue
                if node[0] in ("call", "member"):
                    consumed = self.handle_chain(node, env, roots, mode, depth)
                    if consumed:
                        i = end
                        continue
            i += 1

    def body_range(self, i):
        toks = self.toks
        if i < len(toks) and toks[i] == ("p", "{"):
            c = tok_close(toks, i, "{", "}")
            return i + 1, c, c + 1
        j = i
        d = 0
        while j < len(toks):
            if toks[j][0] == "p":
                if toks[j][1] in "([{":
                    d += 1
                elif toks[j][1] in ")]}":
                    d -= 1
                elif toks[j][1] == ";" and d <= 0:
                    break
            j += 1
        return i, j, j + 1

    # ---- chain handling; returns True if the chain was consumed (don't descend)
    def handle_chain(self, node, env, roots, mode, depth):
        segs = kt.flatten_chain(node)
        if not segs or (segs[0][0] != "name" and len(segs) != 1):
            # e.g. [..].forEach(...) chains
            return self.handle_foreach_literal(node, env, roots, mode, depth)
        head = segs[0][1]
        # ServerEvents.recipes(cb) / tags / generateData
        if head == "ServerEvents" and len(segs) == 2 and segs[1][0] == "call":
            kind, args = segs[1][1], segs[1][2]
            fn = args[-1] if args else None
            if fn and fn[0] == "fn" and fn[2][0] != "expr":
                a = kt.eval_node(args[0], env) if args else None
                roots2 = {fn[1][0]} if fn[1] else set()
                if kind == "recipes":
                    self.run(fn[2][0], fn[2][1], env, roots2, "recipes", depth)
                elif kind == "tags" and isinstance(a, str) and a in ("item", "fluid"):
                    self.run(fn[2][0], fn[2][1], env, roots2, "tags:" + a, depth)
                elif kind == "generateData":
                    self.run(fn[2][0], fn[2][1], env, roots2, "gen", depth)
                return True
            return False
        # alias expansion
        if head in env and isinstance(env[head], tuple) and env[head][0] == "alias":
            al = list(env[head][1])
            if segs[0][0] == "call":
                segs = al[:-1] + [("call", al[-1][1], segs[0][2])] + segs[1:]
            else:
                segs = al + segs[1:]
            head = segs[0][1]
        # user function call
        if len(segs) == 1 and segs[0][0] == "call" and isinstance(env.get(head), tuple) and env[head][0] == "fn":
            return self.call_user(head, env[head], segs[0][2], env, roots, mode, depth)
        # LIST.push(x) on a statically known array
        if len(segs) == 2 and segs[0][0] == "name" and segs[1][0] == "call" and segs[1][1] == "push" and isinstance(env.get(head), list):
            for a in segs[1][2]:
                env[head].append(kt.eval_node(a, env))
            return True
        # forEach on variable
        if segs[-1][0] == "call" and segs[-1][1] == "forEach":
            return self.foreach(node, env, roots, mode, depth)
        if head not in roots:
            return False
        if mode.startswith("tags:"):
            return self.tag_call(segs, env, mode)
        if mode == "gen":
            return self.gen_call(segs, env)
        # recipes mode
        if len(segs) >= 2 and segs[1][0] == "call":
            m = segs[1][1]
            args = segs[1][2]
            if m in BUILTIN_RECIPES:
                return self.builtin_recipe(m, args, segs[2:], env, depth)
            if m == "remove":
                self.record_removal(args, env)
                return True
            if m in ("replaceInput", "replaceOutput"):
                self.store.replacements.append({"file": self.f, "method": m,
                                                "args": [self.jsonable(kt.eval_node(a, env)) for a in args[:3]]})
                return True
            if m in ("forEachRecipe", "custom"):
                return False
        if len(segs) >= 4 and segs[1] == ("name", "recipes") and segs[3][0] == "call":
            self.builder_recipe(segs[2][1], segs[3][1], segs[3][2], segs[4:], env)
            return True
        if len(segs) >= 3 and segs[1] == ("name", "recipes") and segs[2][0] == "call" and segs[2][1] in BUILTIN_RECIPES:
            return self.builtin_recipe(segs[2][1], segs[2][2], segs[3:], env, depth)
        return False

    def jsonable(self, v):
        if isinstance(v, kt.Unknown):
            return "?"
        if isinstance(v, tuple):
            return {"regex": v[1]} if v and v[0] == "regex" else "?"
        if isinstance(v, list):
            return [self.jsonable(x) for x in v]
        if isinstance(v, dict):
            return {k: self.jsonable(x) for k, x in v.items()}
        return v

    def handle_foreach_literal(self, node, env, roots, mode, depth):
        if node[0] == "call" and node[1][0] == "member" and node[1][2] == "forEach":
            return self.foreach(node, env, roots, mode, depth)
        return False

    def foreach(self, node, env, roots, mode, depth):
        if not (node[0] == "call" and node[1][0] == "member" and node[1][2] == "forEach" and node[2]):
            return False
        fn = node[2][0]
        if fn[0] != "fn" or fn[2][0] == "expr" and False:
            return False
        lst = kt.eval_node(node[1][1], env)
        params = fn[1]
        items = lst if isinstance(lst, list) else [kt.U]
        if fn[2][0] == "expr":
            return False
        for idx, el in enumerate(items[:3000]):
            e2 = dict(env)
            if params:
                e2[params[0]] = el
            if len(params) > 1:
                e2[params[1]] = idx
            self.run(fn[2][0], fn[2][1], e2, roots, mode, depth)
        return True

    def call_user(self, name, fn, argnodes, env, roots, mode, depth):
        if depth > 4:
            return True
        if name in HELPERS:
            return self.helper(name, argnodes, env)
        args = [kt.eval_node(a, env) for a in argnodes]
        e2 = dict(env)
        for k, p in enumerate(fn[1]):
            e2[p] = args[k] if k < len(args) else None
        if fn[2][0] == "expr":
            return True
        self.run(fn[2][0], fn[2][1], e2, roots, mode, depth + 1)
        return True

    def helper(self, name, argnodes, env):
        a = [kt.eval_node(x, env) for x in argnodes]
        try:
            if name == "energizing":
                res, inputs, energy, rid = a[:4]
                ins = [self.one_ing(x) for x in inputs]
                ins = [x for x in ins if x]
                out = {"item": res["item"], "count": res.get("count", 1)}
                self.store.add_recipe("kubejs:energizing/" + str(rid), "powah:energizing", merge(ins), [out],
                                      {"energy": energy}, "kubejs:" + self.f, ["kubejs-helper"])
            elif name == "enchanting_apparatus":
                out, pedestal, reagent, nbt, cost, rid = a[:6]
                ins = [self.one_ing(x) for x in [reagent] + list(pedestal)]
                ins = [x for x in ins if x]
                self.store.add_recipe("kubejs:enchanting_apparatus/" + str(rid), "ars_nouveau:enchanting_apparatus",
                                      merge(ins), [{"item": out["item"], "count": out.get("count", 1)}],
                                      {"sourceCost": cost}, "kubejs:" + self.f, ["kubejs-helper"])
        except Exception as ex:
            self.store.errors.append("helper %s in %s: %s" % (name, self.f, ex))
        return True

    # ---- tags
    def tag_call(self, segs, env, mode):
        if segs[-1][0] != "call" or len(segs) != 2:
            return False
        m, args = segs[1][1], segs[1][2]
        if m in ("add", "remove") and len(args) >= 2:
            t = kt.eval_node(args[0], env)
            v = kt.eval_node(args[1:] and args[1], env)
            vals = []
            for x in (v if isinstance(v, list) else [v]):
                if isinstance(x, str):
                    vals.append(x.replace("#", "#"))
            if isinstance(t, str) and vals:
                prefix = "fluid:" if mode.endswith("fluid") else ""
                if m == "add":
                    self.store.add_tag(prefix + t.lstrip("#"), vals, False, "kubejs:" + self.f)
                else:
                    tg = self.store.tags.get(prefix + t.lstrip("#"))
                    if tg:
                        for x in vals:
                            if x in tg["values"]:
                                tg["values"].remove(x)
        return True

    # ---- generateData .json(path,obj)
    def gen_call(self, segs, env):
        if len(segs) == 2 and segs[1][0] == "call" and segs[1][1] == "json" and len(segs[1][2]) >= 2:
            p = kt.eval_node(segs[1][2][0], env)
            obj = kt.eval_node(segs[1][2][1], env)
            if isinstance(p, str) and isinstance(obj, dict):
                if "ritual" in p or "/recipe" in p:
                    ns, _, path = p.partition(":")
                    rid = ns + ":" + re.sub(r"\.json$", "", path.split("/", 1)[1] if "/" in path else path)
                    ins, outs, extra = extract_json(self.clean(obj))
                    rtype = obj.get("type") if isinstance(obj.get("type"), str) else (
                        "forbidden_arcanus:hephaestus_forge_ritual" if "ritual" in p else "?")
                    self.store.add_recipe(p.split(":")[0] + ":" + re.sub(r"\.json$", "", p.split(":", 1)[1]), rtype, ins, outs,
                                          extra, "kubejs:" + self.f, ["kubejs-datagen", "main_ingredient-included"])
                else:
                    self.store.stats["kubejs_json_other"] += 1
        return True

    def clean(self, v):
        """evaluated value -> JSON-ish (UNK dropped), item refs normalised"""
        if isinstance(v, kt.Unknown):
            return None
        if isinstance(v, list):
            return [self.clean(x) for x in v if not isinstance(x, kt.Unknown)]
        if isinstance(v, dict):
            return {k: self.clean(x) for k, x in v.items() if not isinstance(x, kt.Unknown)}
        if isinstance(v, str):
            return v.replace(kt.UNK, "?")
        return v

    # ---- recipe creation
    def apply_id_chain(self, chain, env):
        rid = None
        for s in chain:
            if s[0] == "call" and s[1] == "id" and s[2]:
                v = kt.eval_node(s[2][0], env)
                if isinstance(v, str):
                    rid = v
        return rid

    def builtin_recipe(self, m, args, chain, env, depth):
        ev = [kt.eval_node(a, env) for a in args]
        rid = self.apply_id_chain(chain, env)
        ins, outs, rtype, extra = [], [], "minecraft:" + m, {}
        try:
            if m == "custom":
                obj = ev[0] if ev else None
                if isinstance(obj, dict):
                    ins, outs, extra = extract_json(self.clean(obj))
                    rtype = obj.get("type", "?") if isinstance(obj.get("type"), str) else "?"
            elif m == "shaped":
                out = self.one_ing(ev[0])
                pattern, key = ev[1], ev[2] if len(ev) > 2 else {}
                cnt = defaultdict(int)
                if isinstance(pattern, list):
                    for row in pattern:
                        if isinstance(row, str):
                            for ch in row:
                                cnt[ch] += 1
                if isinstance(key, dict):
                    for sym, v in key.items():
                        r = self.one_ing(v)
                        if r:
                            r["count"] = cnt.get(sym, 1)
                            ins.append(r)
                outs = [out] if out else []
                rtype = "minecraft:crafting_shaped"
            elif m in ("shapeless", "shapelessKubejs"):
                out = self.one_ing(ev[0])
                outs = [out] if out else []
                src = ev[1] if len(ev) > 1 else []
                ins = self.ing_list(src if isinstance(src, list) else [src])
                rtype = "minecraft:crafting_shapeless"
            elif m == "smithing":
                outs = [self.one_ing(ev[0])]
                ins = [self.one_ing(x) for x in ev[1:4]]
                rtype = "minecraft:smithing_transform"
            else:  # smelting/blasting/smoking/campfireCooking/stonecutting
                outs = [self.one_ing(ev[0])]
                ins = [self.one_ing(ev[1])] if len(ev) > 1 else []
        except Exception as ex:
            self.store.errors.append("builtin %s in %s: %s" % (m, self.f, ex))
        ins = merge([x for x in ins if x])
        outs = [dict(x, count=x.get("count", 1)) for x in outs if x]
        if not outs:
            return True
        self.store.add_recipe(rid or self.synth_id(), rtype, ins, outs, extra, "kubejs:" + self.f,
                              ["kubejs-added"] + ([] if rid else ["no-explicit-id"]))
        return True

    CLASS_IN = re.compile(r"(^|[a-z])(in|input|inputs|ingredient|ingredients|catalyst|require\w*|consume\w*|needs?)$", re.I)
    CLASS_OUT = re.compile(r"(out|output|outputs|result|results|produce\w*|yield\w*)$", re.I)

    def builder_recipe(self, ns, rtype, args, chain, env):
        ins, outs, extra = [], [], {}
        rid = self.apply_id_chain(chain, env)
        eargs = [kt.eval_node(a, env) for a in args]
        extra["args"] = self.jsonable(eargs)[:6]
        methods = []
        if rtype == "dissolution_chamber" and len(eargs) >= 4:  # positional builder alias used in atm_alloys.js
            for x in (eargs[0] if isinstance(eargs[0], list) else []):
                r = self.one_ing(x)
                if r:
                    ins.append(r)
            fl = self.one_ing(eargs[1])
            if fl and "item" in fl:
                ins.append({"fluid": fl["item"], "count": fl.get("count", 1)})
            o = self.one_ing(eargs[3])
            if o:
                outs.append(o)
            extra["processing_time"] = eargs[2]
        for s in chain:
            if s[0] != "call" or s[1] == "id":
                continue
            name = s[1]
            vals = [kt.eval_node(a, env) for a in s[2]]
            low = name.lower()
            isfluid = any(w in low for w in ("fluid", "gas", "chemical"))
            first = vals[0] if vals else None
            if first is None or isinstance(first, kt.Unknown):
                methods.append(name)
                continue
            if low in ("duration", "time", "eu", "energy", "requireenergy", "sourcecost", "cost") or low.startswith("require") and low[7:] in ("energy", "source"):
                extra[name] = self.jsonable(vals)[:3]
                continue
            if self.CLASS_OUT.search(low) or low.startswith("produce"):
                role = outs
            elif self.CLASS_IN.search(low) or low.startswith("require"):
                role = ins
            else:
                methods.append(name)
                continue
            for c in [first]:
                r = self.one_ing(c)
                if not r:
                    continue
                if isfluid and "item" in r:
                    r = {"fluid": r["item"], "count": r.get("count", 1)}
                    # fluid amount in mB: 'Nx fluid'
                if isfluid and "tag" in r:
                    r = {"fluid_tag": r["tag"], "count": r.get("count", 1)}
                if len(vals) > 1 and isinstance(vals[1], (int, float)) and low in ("itemout", "itemin") and 0 <= vals[1] <= 1 and vals[1] != 1:
                    r["chance"] = vals[1]
                role.append(r)
        if methods:
            extra["other_methods"] = sorted(set(methods))
        if not outs and rtype not in ("machine_recipe",):
            pass
        self.store.add_recipe(rid or self.synth_id(), ns + ":" + rtype, merge(ins), merge(outs), extra,
                              "kubejs:" + self.f, ["kubejs-added"] + ([] if rid else ["no-explicit-id"]))

    def record_removal(self, args, env):
        if not args:
            return
        v = kt.eval_node(args[0], env)
        self.store.removals.append({"file": self.f, "filter": self.jsonable_filter(v)})

    def jsonable_filter(self, v):
        if isinstance(v, tuple) and v and v[0] == "regex":
            return {"regex": v[1]}
        if isinstance(v, kt.Unknown):
            return {"unresolved": True}
        if isinstance(v, list):
            return [self.jsonable_filter(x) for x in v]
        if isinstance(v, dict):
            return {k: self.jsonable_filter(x) for k, x in v.items()}
        if isinstance(v, str):
            return v
        return v


def scan_kubejs_scripts(store, root):
    n = 0
    for dp, _, fns in os.walk(root):
        for fn in sorted(fns):
            if not fn.endswith(".js"):
                continue
            full = os.path.join(dp, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            try:
                src = open(full, encoding="utf-8-sig", errors="replace").read()
                toks = kt.tokenize(src)
                sc = KScan(store, rel, toks)
                sc.run(0, len(toks), {}, set(), "top")
                n += 1
            except Exception as ex:
                store.errors.append("kubejs %s: %r" % (rel, ex))
    return n


# ----------------------------------------------------------------------------- neoforge:conditions
def cond_ok(c, mods):
    """True / False / None (unknown, e.g. mod-specific conditions)"""
    if isinstance(c, list):
        vals = [cond_ok(x, mods) for x in c]
        if any(v is False for v in vals):
            return False
        return None if any(v is None for v in vals) else True
    if not isinstance(c, dict):
        return None
    t = c.get("type")
    if t == "neoforge:mod_loaded":
        return c.get("modid") in mods
    if t == "neoforge:not":
        v = cond_ok(c.get("value"), mods)
        return None if v is None else (not v)
    if t == "neoforge:and":
        return cond_ok(c.get("values", []), mods)
    if t == "neoforge:or":
        vals = [cond_ok(x, mods) for x in c.get("values", [])]
        if any(v is True for v in vals):
            return True
        return None if any(v is None for v in vals) else False
    if t == "neoforge:true":
        return True
    if t == "neoforge:false":
        return False
    return None


# ----------------------------------------------------------------------------- removal matching
def tag_members(tags, tid, seen=None):
    seen = seen or set()
    if tid in seen:
        return set()
    seen.add(tid)
    out = set()
    t = tags.get(tid)
    if not t:
        return out
    for v in t["values"]:
        if v.startswith("#"):
            out |= tag_members(tags, v[1:], seen)
        else:
            out.add(v)
    return out


def to_re(p):
    if isinstance(p, dict) and "regex" in p:
        try:
            return re.compile(p["regex"])
        except re.error:
            return None
    if isinstance(p, str):
        if kt.UNK in p:
            return re.compile("^" + ".*".join(re.escape(x) for x in p.split(kt.UNK)) + "$")
        return re.compile("^" + re.escape(p) + "$")
    return None


def match_filter(f, rid, rec, tags):
    if isinstance(f, list):
        return any(match_filter(x, rid, rec, tags) for x in f)
    if not isinstance(f, dict):
        return False
    if f.get("unresolved"):
        return False
    ok = True
    seen_key = False
    for k, v in f.items():
        if k == "or":
            seen_key = True
            ok = ok and match_filter(v, rid, rec, tags)
        elif k == "not":
            seen_key = True
            ok = ok and not match_filter(v, rid, rec, tags)
        elif k == "and":
            seen_key = True
            ok = ok and match_filter(v, rid, rec, tags)
        elif k == "id":
            seen_key = True
            r = to_re(v)
            ok = ok and bool(r and r.search(rid) and (r.pattern.startswith("^") or True))
        elif k == "mod":
            seen_key = True
            ok = ok and isinstance(v, str) and rid.startswith(v + ":")
        elif k == "type":
            seen_key = True
            ok = ok and isinstance(v, str) and rec["type"] == v
        elif k in ("output", "input"):
            seen_key = True
            lst = rec["outs"] if k == "output" else rec["ins"]
            ids = set()
            for r in lst:
                for x in [r] + r.get("alt", []):
                    if "item" in x:
                        ids.add(x["item"])
                    if "tag" in x:
                        ids.add("#" + x["tag"])
                        ids |= tag_members(tags, x["tag"])
            if isinstance(v, str):
                if v.startswith("#"):
                    mem = tag_members(tags, v[1:])
                    ok = ok and bool(ids & mem or v in ids)
                else:
                    ok = ok and v in ids
            elif isinstance(v, dict) and "regex" in v:
                rr = to_re(v)
                ok = ok and any(rr.search(x) for x in ids)
            else:
                ok = False
        elif k in ("group", "name"):
            seen_key = True
            ok = False
        else:
            ok = False
    return ok and seen_key


def apply_removals(store, jar_ids):
    """jar_ids: set of recipe ids that existed from data sources before KubeJS added anything."""
    tags = store.tags
    flagged = {}
    for rem in store.removals:
        f = rem["filter"]
        for rid in jar_ids:
            rec = store.recipes[rid]
            try:
                if match_filter(f, rid, rec, tags):
                    flagged.setdefault(rid, []).append("%s: %s" % (rem["file"], json.dumps(f)[:140]))
            except Exception:
                pass
    return flagged


# ----------------------------------------------------------------------------- main
def main():
    store = Store()
    mods = os.path.join(SERVER, "mods")
    jars = sorted(f for f in os.listdir(mods) if f.endswith(".jar"))
    for jn in jars:
        try:
            with zipfile.ZipFile(os.path.join(mods, jn)) as zf:
                scan_zip(store, zf, "jar:" + jn)
        except Exception as ex:
            store.errors.append("jar %s: %s" % (jn, ex))
    store.stats["jars"] = len(jars)
    dpd = os.path.join(SERVER, "datapacks")
    if os.path.isdir(dpd):
        for fn in sorted(os.listdir(dpd)):
            p = os.path.join(dpd, fn)
            if fn.endswith(".zip"):
                with zipfile.ZipFile(p) as zf:
                    scan_zip(store, zf, "datapack:" + fn)
            elif os.path.isdir(p):
                scan_dir(store, p, "datapack:" + fn)
    kd = os.path.join(SERVER, "kubejs", "data")
    if os.path.isdir(kd):
        scan_dir(store, os.path.join(SERVER, "kubejs"), "kubejs/data")
    data_ids = set(store.recipes)
    n_scripts = scan_kubejs_scripts(store, os.path.join(SERVER, "kubejs", "server_scripts"))
    flagged = apply_removals(store, data_ids)

    # overriding same-id recipes by kubejs
    overridden = {}
    for rid, rec in store.recipes.items():
        for fl in rec["flags"]:
            if fl.startswith("overrides:") and rec["src"].startswith("kubejs"):
                overridden.setdefault(rid, []).append("replaced " + fl[10:])
    for rid, why in flagged.items():
        overridden.setdefault(rid, []).extend(["kubejs remove match: " + w for w in why])

    disabled = {}
    for rid, rec in store.recipes.items():
        if rec.get("cond"):
            v = cond_ok(rec["cond"], store.mods)
            if v is False:
                disabled[rid] = True
                rec["flags"].append("disabled_by_condition")
            elif v is None:
                rec["flags"].append("condition_unevaluated")
    index = defaultdict(list)
    for rid, rec in sorted(store.recipes.items()):
        removed = rid in flagged
        for o in rec["outs"]:
            k = out_key(o)
            if not k:
                continue
            entry = {
                "recipe_id": rid,
                "type": rec["type"],
                "ingredients": rec["ins"],
                "result_count": o.get("count", 1),
                "result_comp": o.get("comp"),
                "outputs": rec["outs"] if len(rec["outs"]) > 1 else None,
                "extra": rec["extra"] or None,
                "src": rec["src"],
                "flags": rec["flags"] or None,
                "removed_by_kubejs": flagged[rid][:3] if removed else None,
                "disabled_by_condition": True if rid in disabled else None,
            }
            index[k].append({a: b for a, b in entry.items() if b is not None})

    os.makedirs(OUT, exist_ok=True)
    types = defaultdict(int)
    for rec in store.recipes.values():
        types[rec["type"]] += 1
    meta_disabled = len(disabled)
    meta = {
        "server": SERVER,
        "n_jars": len(jars),
        "n_scripts_parsed": n_scripts,
        "n_recipes": len(store.recipes),
        "n_outputs_indexed": len(index),
        "n_tags": len(store.tags),
        "n_kubejs_removals": len(store.removals),
        "n_data_recipes_flagged_removed": len(flagged),
        "n_disabled_by_condition": meta_disabled,
        "n_mods_loaded": len(store.mods),
        "n_kubejs_added": sum(1 for r in store.recipes.values() if r["src"].startswith("kubejs:")),
        "recipe_types": dict(sorted(types.items(), key=lambda kv: -kv[1])),
        "stats": dict(store.stats),
        "errors": store.errors[:50],
        "notes": [
            "KubeJS scripts parsed as text only (tokenizer + small expression parser); never executed.",
            "Imperative helper functions are handled for energizing/enchanting_apparatus only; other imperative builders may be missed.",
            "Removal matching is best-effort: id/mod/type/output/input filters incl. regex; unresolved variables not matched.",
            "A recipe flagged removed_by_kubejs may have been re-added by KubeJS under the same output; check src.",
        ],
    }
    with open(os.path.join(OUT, "recipe_index.json"), "w") as fh:
        json.dump({"_meta": meta,
                   "index": index,
                   "tags": {k: v["values"] for k, v in sorted(store.tags.items())},
                   "kubejs_removals": store.removals,
                   "kubejs_replacements": store.replacements,
                   "overridden": overridden}, fh, separators=(",", ":"))
    with open(os.path.join(OUT, "loot_index.json"), "w") as fh:
        json.dump({"items": {k: sorted(v) for k, v in sorted(store.loot.items())},
                   "hostilenetworks_data_models": store.models,
                   "loot_modifiers": store.lootmods}, fh, separators=(",", ":"))
    print(json.dumps({k: v for k, v in meta.items() if k not in ("recipe_types", "notes")}, indent=1))


if __name__ == "__main__":
    main()
