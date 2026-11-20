"""Queries over the static data in MineTurtleAgent/data/.

All functions are pure reads of JSON produced by tools/build_recipe_index.py and
tools/close_tree.py. Files are loaded lazily, once, and never written.
"""

from __future__ import annotations

import json
import math
import os
from functools import cached_property
from typing import Any

CRAFTING_TYPES = ("minecraft:crafting_shaped", "minecraft:crafting_shapeless")
MAX_LIST = 50          # hard cap on list lengths in any answer
MAX_TREE_NODES = 200   # hard cap on nodes in a recipe tree
MAX_TREE_DEPTH = 8


def normalize_id(raw: str) -> str:
    """'iron_ingot' -> 'minecraft:iron_ingot'; '#c:ingots/iron' kept as a tag."""
    s = (raw or "").strip().lower()
    if not s:
        raise ValueError("empty id")
    if len(s) > 200 or any(c.isspace() for c in s):
        raise ValueError(f"not a resource id: {raw!r}")
    tag = s.startswith("#")
    body = s[1:] if tag else s
    if ":" not in body:
        body = "minecraft:" + body
    return ("#" if tag else "") + body


def _parse_conditions(extra: dict | None) -> Any:
    raw = (extra or {}).get("conditions")
    if raw is None:
        return None
    try:
        return json.loads(raw)
    except (TypeError, ValueError):
        return raw  # the index truncates long condition strings to 300 chars


def recipe_status(rec: dict) -> str:
    if rec.get("removed_by_kubejs"):
        return "removed_by_kubejs"
    if rec.get("disabled_by_condition"):
        return "disabled_by_condition"
    if "condition_unevaluated" in (rec.get("flags") or []):
        return "conditional_unevaluated"
    return "active"


_STATUS_RANK = {"active": 0, "conditional_unevaluated": 1, "disabled_by_condition": 2, "removed_by_kubejs": 3}


def _rank(rec: dict) -> tuple:
    return (
        _STATUS_RANK[recipe_status(rec)],
        0 if rec.get("type") in CRAFTING_TYPES else 1,
        len(rec.get("ingredients") or []),
        rec.get("recipe_id", ""),
    )


class DataStore:
    """Lazy loader for the data directory. One instance per server process."""

    def __init__(self, data_dir: str):
        self.data_dir = os.path.abspath(data_dir)

    def _load(self, name: str) -> dict:
        path = os.path.join(self.data_dir, name)
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)

    @cached_property
    def recipes(self) -> dict:
        return self._load("recipe_index.json")

    @cached_property
    def loot(self) -> dict:
        return self._load("loot_index.json")

    @cached_property
    def closure(self) -> dict:
        return self._load("atm_star_closure.json")

    @cached_property
    def raw_totals(self) -> dict:
        try:
            return self._load("atm_star_raw_totals.json")
        except FileNotFoundError:
            return {}

    # ------------------------------------------------------------------ tags
    def tag_members(self, tag: str, _seen: set | None = None) -> list[str]:
        """Expand a tag (with or without '#') to item ids, following nested tags."""
        tag = tag.lstrip("#")
        seen = _seen if _seen is not None else set()
        if tag in seen:
            return []
        seen.add(tag)
        out: list[str] = []
        for m in self.recipes["tags"].get(tag, []):
            if m.startswith("#"):
                out.extend(self.tag_members(m, seen))
            elif m not in out:
                out.append(m)
        return out

    def tags_of(self, item: str) -> list[str]:
        return sorted(t for t, members in self.recipes["tags"].items() if item in members)

    # --------------------------------------------------------------- recipes
    def recipes_for(self, item: str) -> list[dict]:
        return sorted(self.recipes["index"].get(item, []), key=_rank)

    def closure_node(self, item: str) -> dict:
        """Where the item sits in the Star closure, per route (empty if absent)."""
        out = {}
        for route, data in self.closure["routes"].items():
            node = data["nodes"].get(item)
            if node:
                out[route] = {
                    k: node.get(k)
                    for k in ("method", "turtle", "recipe", "type", "depth", "total_demand", "source")
                    if node.get(k) is not None
                }
        return out


def _recipe_view(rec: dict, loaded_ids: set[str] | None) -> dict:
    view = {
        "recipe_id": rec["recipe_id"],
        "machine": rec["type"],
        "turtle_craft": rec["type"] in CRAFTING_TYPES,
        "status": recipe_status(rec),
        "ingredients": rec.get("ingredients", []),
        "result_count": rec.get("result_count", 1),
        "source": rec.get("src"),
    }
    if rec.get("outputs"):
        view["outputs"] = rec["outputs"]
    extra = {k: v for k, v in (rec.get("extra") or {}).items() if k != "conditions"}
    if extra:
        view["machine_params"] = extra
    cond = _parse_conditions(rec.get("extra"))
    if cond is not None:
        view["conditions"] = cond
    if loaded_ids is not None and ":" in rec["recipe_id"] and "#" not in rec["recipe_id"]:
        # Synthetic ids like 'kubejs:file.js#4' never match the live recipe manager.
        view["loaded_in_game"] = rec["recipe_id"] in loaded_ids
    return view


def recipe_lookup(store: DataStore, item: str, include_inactive: bool = False,
                  limit: int = 10, loaded_ids: set[str] | None = None) -> dict:
    item = normalize_id(item)
    if item.startswith("#"):
        members = store.tag_members(item)
        return {"tag": item, "members": members[:MAX_LIST], "n_members": len(members),
                "hint": "call recipe_lookup on one of the members"}
    limit = max(1, min(int(limit), MAX_LIST))
    recs = store.recipes_for(item)
    shown = [r for r in recs if include_inactive or recipe_status(r) in ("active", "conditional_unevaluated")]
    out = {
        "item": item,
        "n_recipes_total": len(recs),
        "n_shown": min(len(shown), limit),
        "n_hidden_inactive": 0 if include_inactive else len(recs) - len(shown),
        "recipes": [_recipe_view(r, loaded_ids) for r in shown[:limit]],
    }
    if not recs:
        out["note"] = "no recipe produces this item in the pack files; try item_sources"
    if item.startswith("minecraft:"):
        out["vanilla_caveat"] = ("vanilla recipes/tags are not in the pack files; only modded "
                                 "recipes for this item are listed")
    if loaded_ids is None:
        out["loaded_in_game_check"] = "unavailable (no recipe_ids export from the server)"
    return out


def _pick_member(store: DataStore, tag: str) -> str | None:
    members = store.tag_members(tag)
    if not members:
        return None
    for prefix in ("minecraft:", "alltheores:", "allthemodium:"):
        for m in members:
            if m.startswith(prefix):
                return m
    return members[0]


def _choose_recipe(store: DataStore, item: str) -> dict | None:
    recs = [r for r in store.recipes_for(item) if recipe_status(r) in ("active", "conditional_unevaluated")]
    if not recs:
        return None
    # Prefer the recipe the closure analysis picked (cheapest by cost), if any.
    for route in ("A", "B"):
        node = store.closure["routes"].get(route, {}).get("nodes", {}).get(item)
        if node and node.get("recipe"):
            for r in recs:
                if r["recipe_id"] == node["recipe"]:
                    return r
    # Otherwise prefer the item's own recipe id, then its own mod, then the general rank.
    ns = item.split(":", 1)[0]
    recs.sort(key=lambda r: (r["recipe_id"] != item, not r["recipe_id"].startswith(ns + ":"), _rank(r)))
    return recs[0]


def recipe_tree(store: DataStore, item: str, depth: int = 3, count: int = 1) -> dict:
    """Expand one recipe per node, depth-first, with crafted-count arithmetic."""
    depth = max(0, min(int(depth), MAX_TREE_DEPTH))
    count = max(1, int(count))
    budget = {"nodes": 0, "truncated": False}

    def expand(node_id: str, need: float, level: int, path: tuple) -> dict:
        budget["nodes"] += 1
        node: dict[str, Any] = {"id": node_id, "count": need}
        if budget["nodes"] > MAX_TREE_NODES:
            budget["truncated"] = True
            node["stop"] = "node_limit"
            return node
        if node_id in path:
            node["stop"] = "cycle"
            return node
        rec = _choose_recipe(store, node_id)
        if rec is None:
            node["stop"] = "no_recipe"
            return node
        node["recipe_id"] = rec["recipe_id"]
        node["machine"] = rec["type"]
        node["status"] = recipe_status(rec)
        crafts = math.ceil(need / max(1, rec.get("result_count") or 1))
        node["crafts"] = crafts
        if level >= depth:
            node["stop"] = "depth_limit"
            return node
        children = []
        for ing in rec.get("ingredients") or []:
            n = (ing.get("count") or 1) * crafts
            if "item" in ing:
                children.append(expand(ing["item"], n, level + 1, path + (node_id,)))
            elif "tag" in ing:
                member = _pick_member(store, ing["tag"])
                if member is None:
                    children.append({"id": "#" + ing["tag"], "count": n, "stop": "empty_tag"})
                else:
                    child = expand(member, n, level + 1, path + (node_id,))
                    child["via_tag"] = ing["tag"]
                    children.append(child)
            else:
                kind = next((k for k in ("fluid", "fluid_tag", "chemical", "block") if k in ing), "other")
                children.append({"id": ing.get(kind), "kind": kind, "count": n, "stop": "not_item"})
        node["inputs"] = children
        return node

    root = normalize_id(item)
    if root.startswith("#"):
        member = _pick_member(store, root)
        if member is None:
            return {"item": root, "error": "empty or unknown tag"}
        root = member
    tree = expand(root, count, 0, ())
    return {"item": root, "depth": depth, "nodes": budget["nodes"],
            "truncated": budget["truncated"], "tree": tree,
            "note": "one recipe per node (closure choice, else active crafting-table first); see recipe_lookup for alternatives"}


def _classify_table(table: str) -> str:
    path = table.split(":", 1)[-1]
    for prefix, kind in (("entities/", "mob_drop"), ("blocks/", "block_drop"), ("chests/", "chest_loot"),
                         ("gameplay/", "gameplay"), ("archaeology/", "archaeology"),
                         ("loot_bag", "loot_bag"), ("shearing/", "shearing")):
        if path.startswith(prefix) or prefix in path:
            return kind
    return "other"


def item_sources(store: DataStore, item: str) -> dict:
    item = normalize_id(item)
    if item.startswith("#"):
        raise ValueError("item_sources needs an item id, not a tag")
    tables = store.loot["items"].get(item, [])
    by_kind: dict[str, list[str]] = {}
    for t in tables:
        by_kind.setdefault(_classify_table(t), []).append(t)
    mobs = sorted({t.split(":", 1)[0] + ":" + t.split("entities/", 1)[1]
                   for t in by_kind.get("mob_drop", []) if "entities/" in t})
    modifiers = [m for m in store.loot["loot_modifiers"] if m.get("item") == item]
    hnn = []
    for model_id, model in store.loot["hostilenetworks_data_models"].items():
        jar = model.get("jar") or model.get("kubejs") or {}
        drops = [d for d in jar.get("fabricator_drops", []) if d.get("id") == item]
        if drops:
            hnn.append({"data_model": model_id, "entity": jar.get("entity"),
                        "drop_count": drops[0].get("count", 1)})
    return {
        "item": item,
        "loot_tables": {k: v[:MAX_LIST] for k, v in by_kind.items()},
        "dropped_by_mobs": mobs[:MAX_LIST],
        "loot_modifiers": [{"table": m.get("table"), "file": m.get("file")} for m in modifiers][:MAX_LIST],
        "hostile_networks": hnn[:MAX_LIST],
        "n_recipes": len(store.recipes["index"].get(item, [])),
        "star_closure": store.closure_node(item),
        "caveat": "drop chances, rolls and conditions are not modelled; vanilla loot tables are absent from the pack files",
    }


def star_status(store: DataStore, route: str | None = None, limit: int = 25) -> dict:
    limit = max(1, min(int(limit), MAX_LIST))
    routes = store.closure["routes"]
    wanted = [route.upper()] if route else sorted(routes)
    out: dict[str, Any] = {"routes": {}, "assumptions": store.closure["_meta"].get("guesses", [])}
    for r in wanted:
        if r not in routes:
            raise ValueError(f"unknown route {r!r}; have {sorted(routes)}")
        data = routes[r]
        nodes = data["nodes"]
        method: dict[str, int] = {}
        turtle: dict[str, int] = {}
        problems = []
        for nid, n in nodes.items():
            m = (n.get("method") or "?").split(":")[0]
            method[m] = method.get(m, 0) + 1
            t = n.get("turtle") or "?"
            turtle[t] = turtle.get(t, 0) + 1
            if t in ("blocked", "hard"):
                problems.append({"id": nid, "turtle": t, "method": n.get("method"),
                                 "demand": n.get("total_demand"),
                                 "basis": (n.get("source") or {}).get("basis")})
        order = {"blocked": 0, "hard": 1}
        problems.sort(key=lambda p: (order[p["turtle"]], p["id"]))
        root = data.get("root") or {}
        totals = (store.raw_totals.get(r) or {}).get("leaf_totals", {}).get("raw", {})
        top_raw = sorted(totals.items(), key=lambda kv: -kv[1])[:limit]
        out["routes"][r] = {
            "label": data.get("label"),
            "final_recipe": root.get("recipe"),
            "final_inputs": root.get("inputs"),
            "n_nodes": data.get("n_nodes"),
            "nodes_by_method": method,
            "nodes_by_turtle_class": turtle,
            "n_unresolved": method.get("unresolved", 0),
            "blocked_or_hard": problems[:limit],
            "n_blocked_or_hard": len(problems),
            "top_raw_materials": [{"id": k, "amount": v} for k, v in top_raw],
        }
    return out
