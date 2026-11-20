"""MCP server exposing the read-only bridge tools. Runs ON THE GAME SERVER HOST.

It reads the live server directory (world save, CC/AP config, KubeJS exports)
read-only. Clients connect to it; nothing is copied to the client.

Stdio (Claude Code on the PC launches it over ssh, see deploy/):
    python -I -m turtlebridge.server --data-dir DATA --server-dir /opt/minecraft/atm10/data

Streamable HTTP (later, behind swag/HTTPS for the Messages API MCP connector):
    TURTLEBRIDGE_TOKEN=... python -I -m turtlebridge.server --transport http \
        --data-dir DATA --server-dir /opt/minecraft/atm10/data --allowed-host bridge.example.org

Every tool here is READ-ONLY. World-affecting tools are deliberately absent;
see docs/SERVER_BRIDGE.md, section "World-affecting tools".
"""

from __future__ import annotations

import argparse
import functools
import hmac
import json
import os
import sys
from typing import Any

from mcp.server.mcpserver import MCPServer
from mcp.server.mcpserver.exceptions import ToolError
from mcp.types import ToolAnnotations

from . import __version__, configs, data
from .snapshot import SnapshotStore
from .world.service import WorldService

READ_ONLY = ToolAnnotations(read_only_hint=True, destructive_hint=False,
                            idempotent_hint=True, open_world_hint=False)

INSTRUCTIONS = (
    "Read-only lookups for an ATM10 (MC 1.21.1) turtle colony: recipes from the pack files, "
    "loot/mob sources, the ATM Star dependency closure, CC/AP server config, KubeJS snapshots, "
    "and world navigation over the server's saved world (last autosave). Ore positions are hidden "
    "and there are no 'find the nearest ore/spawner/loot' searches by design (fair play). "
    "'conditional_unevaluated' recipes may be disabled in game; check loaded_in_game when present."
)


def build_server(data_dir: str, config_dir: str | None = None, snapshot_dir: str | None = None,
                 world_dir: str | None = None, own_team: str | None = None) -> MCPServer:
    store = data.DataStore(data_dir)
    snaps = SnapshotStore(snapshot_dir)
    mcp = MCPServer("turtlebridge", instructions=INSTRUCTIONS, version=__version__)

    def tool(fn):
        """Register a read-only tool; expected failures (bad ids, policy refusals,
        missing inputs) reach the model as a readable error instead of a generic crash."""
        @functools.wraps(fn)
        def guarded(*args, **kwargs):
            try:
                return fn(*args, **kwargs)
            except (ValueError, KeyError, OSError) as exc:
                raise ToolError(str(exc)) from exc
        return mcp.tool(annotations=READ_ONLY)(guarded)

    @tool
    def recipe_lookup(item: str, include_inactive: bool = False, limit: int = 10) -> dict[str, Any]:
        """Recipes that produce an item (like JEI's 'recipes' view).

        item: resource id such as 'minecraft:iron_ingot' (namespace defaults to minecraft),
        or '#tag' to list tag members. Each recipe gives its machine (recipe type), whether
        turtle.craft can do it, ingredients, machine params (energy/time), NeoForge
        conditions and status (active / conditional_unevaluated / disabled / removed by KubeJS).
        """
        return data.recipe_lookup(store, item, include_inactive, limit, snaps.recipe_ids())

    @tool
    def recipe_tree(item: str, depth: int = 3, count: int = 1) -> dict[str, Any]:
        """Expand an item into an ingredient tree, one chosen recipe per node.

        depth: 0-8 levels. count: how many of the item you want (crafts are rounded up).
        Leaves say why they stop: no_recipe, depth_limit, cycle, not_item, node_limit.
        """
        return data.recipe_tree(store, item, depth, count)

    @tool
    def item_sources(item: str) -> dict[str, Any]:
        """Non-crafting sources of an item: loot tables (mob/block/chest), loot modifiers,
        Hostile Neural Networks fabricator drops, and where it sits in the ATM Star closure."""
        return data.item_sources(store, item)

    @tool
    def item_tags(item_or_tag: str) -> dict[str, Any]:
        """Tags an item belongs to, or (for '#namespace:path') the items in a tag."""
        ident = data.normalize_id(item_or_tag)
        if ident.startswith("#"):
            members = store.tag_members(ident)
            return {"tag": ident, "n_members": len(members), "members": members[: data.MAX_LIST]}
        tags = store.tags_of(ident)
        return {"item": ident, "n_tags": len(tags), "tags": tags[: data.MAX_LIST]}

    @tool
    def star_status(route: str | None = None, limit: int = 25) -> dict[str, Any]:
        """Summary of the ATM Star dependency closure: route A (components) and/or B (shards),
        node counts by method and turtle feasibility, blocked/hard items, top raw materials."""
        return data.star_status(store, route, limit)

    @tool
    def server_config(name: str | None = None) -> dict[str, Any]:
        """Read a server config file (CC:Tweaked, Advanced Peripherals only).

        Without a name, lists the available files. computercraft-server.toml also gets a
        summary (HTTP rules incl. whether $private is denied, fuel limits).
        """
        if name is None:
            return {"config_dir_set": bool(config_dir), "available": configs.list_configs(config_dir)}
        return configs.read_config(config_dir, name)

    @tool
    def server_snapshot(watch_name: str | None = None) -> dict[str, Any]:
        """Latest live-server snapshot exported by the KubeJS script: TPS/MSPT, player count,
        loaded recipe count, and the colony's watched blocks (block id, inventory, energy).

        watch_name: return only that watched position. Snapshots older than 180 s are
        flagged stale. Unloaded chunks are reported as loaded=false, never force-loaded.
        """
        if watch_name:
            return snaps.watch_entry(watch_name)
        return snaps.snapshot()

    # ------------------------------------------------------------ world navigation
    world_box: dict[str, WorldService] = {}

    def world() -> WorldService:
        if not world_dir:
            raise ValueError("bridge started without --server-dir/--world-dir; world tools are unavailable")
        if "w" not in world_box:
            world_box["w"] = WorldService(world_dir, own_team, set(store.tag_members("c:ores")))
        return world_box["w"]

    @tool
    def world_info() -> dict[str, Any]:
        """World directory, the colony's FTB team, fair-play rules and query size limits."""
        return world().describe()

    @tool
    def block_at(dimension: str, x: int, y: int, z: int) -> dict[str, Any]:
        """Block id/properties at a position (last autosave), plus the chunk's FTB claim.
        Any dimension, e.g. 'minecraft:overworld', 'allthemodium:mining'. Ores show as hidden:ore."""
        return world().block_at(dimension, x, y, z)

    @tool
    def block_entity_at(dimension: str, x: int, y: int, z: int) -> dict[str, Any]:
        """Saved block-entity data at a position: inventory slots and energy-like numbers
        (e.g. the colony's own chests and machines). Contents are hidden for other teams'
        claims and for unopened loot containers."""
        return world().block_entity(dimension, x, y, z)

    @tool
    def surface_map(dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict[str, Any]:
        """Height and top block for each column of an area up to 64x64."""
        return world().surface(dimension, x0, z0, x1, z1)

    @tool
    def find_blocks(dimension: str, corner1: list[int], corner2: list[int], block_id: str,
                    limit: int = 50) -> dict[str, Any]:
        """Positions of a block id inside a box (max 64x64x64). Refuses ores, spawners, loot
        containers and structure markers (no oracle searches); skips other teams' claims and
        unopened loot. For finding the colony's own blocks (chests, machines, water...)."""
        return world().find_blocks(dimension, corner1, corner2, data.normalize_id(block_id), limit)

    @tool
    def claims_in_area(dimension: str, x0: int, z0: int, x1: int, z1: int) -> dict[str, Any]:
        """FTB Chunks claims and force-loads in an area (max 1024 blocks per side), marking
        which belong to the colony's own team. Other teams' chunks are no-go for turtles."""
        return world().claims_in(dimension, x0, z0, x1, z1)

    @tool
    def plan_path(dimension: str, start: list[int], goal: list[int], allow_dig: bool = True,
                  avoid_fluids: bool = False) -> dict[str, Any]:
        """Plan a turtle route (6-direction moves, run-length encoded) between two positions at
        most 256 blocks apart per axis, digging only ordinary blocks: never block entities,
        bedrock-like blocks or other teams' claims. Planned on the last autosave; verify with
        turtle.inspect before digging."""
        return world().plan_path(dimension, start, goal, allow_dig, avoid_fluids)

    @tool
    def bridge_info() -> dict[str, Any]:
        """Bridge version, what the static data was built from, and which live inputs exist."""
        meta = store.recipes.get("_meta", {})
        return {
            "bridge_version": __version__,
            "recipe_index": {k: meta.get(k) for k in ("n_recipes", "n_outputs_indexed", "n_tags",
                                                      "n_disabled_by_condition", "n_mods_loaded")},
            "config_dir_set": bool(config_dir),
            "snapshot_dir_set": bool(snapshot_dir),
            "recipe_ids_exported": snaps.recipe_ids() is not None,
            "world_dir_set": bool(world_dir),
            "world_affecting_tools": "none (by design; see docs/SERVER_BRIDGE.md)",
        }

    return mcp


class BearerAuth:
    """Tiny ASGI middleware: every HTTP request must carry 'Authorization: Bearer <token>'."""

    def __init__(self, app, token: str):
        self.app = app
        self.token = token.encode()

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http":
            header = dict(scope.get("headers") or []).get(b"authorization", b"")
            if not (header.startswith(b"Bearer ") and hmac.compare_digest(header[7:], self.token)):
                await send({"type": "http.response.start", "status": 401,
                            "headers": [(b"content-type", b"text/plain"), (b"www-authenticate", b"Bearer")]})
                await send({"type": "http.response.body", "body": b"unauthorized"})
                return
        await self.app(scope, receive, send)


def build_http_app(mcp: MCPServer, token: str, allowed_hosts: list[str]):
    from mcp.server.transport_security import TransportSecuritySettings

    hosts = []
    for h in allowed_hosts:
        hosts += [h, f"{h}:*"]
    security = TransportSecuritySettings(enable_dns_rebinding_protection=True, allowed_hosts=hosts)
    # stateless + JSON responses: each tools/call is one short POST, easiest behind a proxy.
    app = mcp.streamable_http_app(stateless_http=True, json_response=True, transport_security=security)
    return BearerAuth(app, token)


def self_check(args) -> dict[str, Any]:
    """Read-only report of what the bridge can see. Prints to stdout; never writes."""
    def readable(path):
        return bool(path) and os.path.isdir(path) and os.access(path, os.R_OK)
    world_dir = args.world_dir
    out: dict[str, Any] = {
        "data_dir": args.data_dir,
        "world_dir": world_dir, "world_readable": readable(world_dir),
        "overworld_region_files": (len([f for f in os.listdir(os.path.join(world_dir, "region"))
                                        if f.endswith(".mca")])
                                   if readable(world_dir and os.path.join(world_dir, "region")) else 0),
        "config_dir": args.config_dir, "configs_visible": configs.list_configs(args.config_dir),
        "snapshot_dir": args.snapshot_dir, "snapshot": SnapshotStore(args.snapshot_dir).snapshot().get("available"),
        "own_team": args.own_team,
    }
    if readable(world_dir):
        from .world.claims import Claims
        claims = Claims(world_dir, args.own_team)
        out["claimed_chunks_total"] = len(claims.by_chunk)
        out["claim_file_errors"] = claims.errors[:5]
        out["teams_with_names"] = sorted(claims.team_names.values())[:20]
    return out


def main(argv: list[str] | None = None) -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    default_data = os.path.normpath(os.path.join(here, "..", "..", "data"))
    p = argparse.ArgumentParser(prog="turtlebridge", description=__doc__.splitlines()[0])
    p.add_argument("--data-dir", default=os.environ.get("TURTLEBRIDGE_DATA_DIR", default_data))
    p.add_argument("--server-dir", default=os.environ.get("TURTLEBRIDGE_SERVER_DIR"),
                   help="Minecraft server dir (read-only); sets world/, config/ and "
                        "kubejs/exported/turtlebridge/ unless given separately")
    p.add_argument("--world-dir", default=os.environ.get("TURTLEBRIDGE_WORLD_DIR"))
    p.add_argument("--config-dir", default=os.environ.get("TURTLEBRIDGE_CONFIG_DIR"))
    p.add_argument("--snapshot-dir", default=os.environ.get("TURTLEBRIDGE_SNAPSHOT_DIR"))
    p.add_argument("--own-team", default=os.environ.get("TURTLEBRIDGE_OWN_TEAM"),
                   help="FTB team UUID of the colony")
    p.add_argument("--self-check", action="store_true",
                   help="print what the bridge can read, as JSON, and exit (no server started)")
    p.add_argument("--transport", choices=("stdio", "http"), default="stdio")
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=8765)
    p.add_argument("--allowed-host", action="append", default=[],
                   help="public hostname the proxy forwards (repeatable); localhost is always allowed")
    args = p.parse_args(argv)

    if args.server_dir:
        args.world_dir = args.world_dir or os.path.join(args.server_dir, "world")
        args.config_dir = args.config_dir or os.path.join(args.server_dir, "config")
        args.snapshot_dir = args.snapshot_dir or os.path.join(args.server_dir, "kubejs", "exported", "turtlebridge")
    if not os.path.isfile(os.path.join(args.data_dir, "recipe_index.json")):
        print(f"recipe_index.json not found in {args.data_dir}", file=sys.stderr)
        return 2
    if args.self_check:
        print(json.dumps(self_check(args), indent=1))
        return 0
    mcp = build_server(args.data_dir, args.config_dir, args.snapshot_dir, args.world_dir, args.own_team)
    if args.transport == "stdio":
        mcp.run()
        return 0

    token = os.environ.get("TURTLEBRIDGE_TOKEN", "")
    if len(token) < 32:
        print("TURTLEBRIDGE_TOKEN must be set (>= 32 chars) for --transport http", file=sys.stderr)
        return 2
    import uvicorn

    hosts = ["127.0.0.1", "localhost"] + args.allowed_host
    uvicorn.run(build_http_app(mcp, token, hosts), host=args.host, port=args.port, log_level="info")
    return 0


if __name__ == "__main__":
    sys.exit(main())
