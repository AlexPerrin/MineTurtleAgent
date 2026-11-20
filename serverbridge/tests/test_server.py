"""End-to-end through the MCP protocol with the SDK's in-memory client, plus HTTP auth,
CLI behaviour, and a proof that no tool opens anything for writing."""

import builtins
import io
import json
import os
import shutil

import anyio
import pytest
from mcp import Client
from starlette.testclient import TestClient

from turtlebridge.server import build_http_app, build_server, main

EXPECTED_TOOLS = {
    "recipe_lookup", "recipe_tree", "item_sources", "item_tags", "star_status", "server_config",
    "server_snapshot", "bridge_info", "world_info", "block_at", "block_entity_at", "surface_map",
    "find_blocks", "claims_in_area", "plan_path",
}
OW = "minecraft:overworld"

# One call per tool, with arguments that exercise the file-reading paths.
ALL_CALLS = [
    ("recipe_lookup", {"item": "mod:gear"}),
    ("recipe_tree", {"item": "mod:gear", "depth": 3}),
    ("item_sources", {"item": "mod:heart"}),
    ("item_tags", {"item_or_tag": "#c:ingots"}),
    ("star_status", {}),
    ("server_config", {}),
    ("server_config", {"name": "computercraft-server.toml"}),
    ("server_snapshot", {}),
    ("server_snapshot", {"watch_name": "fuel_chest"}),
    ("bridge_info", {}),
    ("world_info", {}),
    ("block_at", {"dimension": OW, "x": 3, "y": 60, "z": 3}),
    ("block_entity_at", {"dimension": OW, "x": 2, "y": 61, "z": 2}),
    ("surface_map", {"dimension": OW, "x0": 0, "z0": 0, "x1": 31, "z1": 15}),
    ("find_blocks", {"dimension": OW, "corner1": [0, 0, 0], "corner2": [31, 63, 15], "block_id": "minecraft:dirt"}),
    ("claims_in_area", {"dimension": OW, "x0": -50, "z0": -50, "x1": 50, "z1": 50}),
    ("plan_path", {"dimension": OW, "start": [2, 61, 0], "goal": [12, 61, 0]}),
]


def call(server, name, args=None):
    async def run():
        async with Client(server) as c:
            return await c.call_tool(name, args or {})
    return anyio.run(run)


@pytest.fixture
def full_server(data_dir, config_dir, snapshot_dir, world_dir):
    return build_server(data_dir, config_dir, snapshot_dir, world_dir, "team-own")


def test_tools_listed_and_all_read_only(data_dir):
    async def run():
        async with Client(build_server(data_dir)) as c:
            return await c.list_tools()
    tools = anyio.run(run).tools
    assert {t.name for t in tools} == EXPECTED_TOOLS
    assert {name for name, _ in ALL_CALLS} == EXPECTED_TOOLS
    for t in tools:
        assert t.annotations.read_only_hint is True and t.annotations.destructive_hint is False, t.name


def test_every_tool_works(full_server):
    for name, args in ALL_CALLS:
        r = call(full_server, name, args)
        assert not r.is_error, (name, r.content)
    r = call(full_server, "recipe_lookup", {"item": "mod:gear"})
    assert r.structured_content["recipes"][0]["loaded_in_game"] is True
    r = call(full_server, "server_config", {})
    assert r.structured_content["available"] == ["computercraft-server.toml", "Advancedperipherals/world.toml"]
    r = call(full_server, "block_at", {"dimension": OW, "x": 5, "y": 10, "z": 5})
    assert r.structured_content["id"] == "hidden:ore"


WRITE_FLAGS = os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC | os.O_APPEND


def test_no_tool_opens_anything_for_writing(full_server, data_dir, config_dir, snapshot_dir, world_dir, monkeypatch):
    """Decision (6): never write to the world. Every file open during every tool call is
    recorded; any write/append/create mode, or any call that deletes/renames/creates a path,
    fails the test. The protected dirs are also byte-for-byte unchanged afterwards."""
    opened, violations = [], []
    real_open, real_io_open, real_os_open = builtins.open, io.open, os.open

    def check_mode(path, mode):
        opened.append((str(path), mode))
        if any(c in str(mode) for c in "wax+"):
            violations.append(("open", str(path), mode))

    def guarded_open(file, mode="r", *a, **k):
        check_mode(file, mode)
        return real_open(file, mode, *a, **k)

    def guarded_io_open(file, mode="r", *a, **k):
        check_mode(file, mode)
        return real_io_open(file, mode, *a, **k)

    def guarded_os_open(path, flags, *a, **k):
        opened.append((str(path), flags))
        if flags & WRITE_FLAGS:
            violations.append(("os.open", str(path), flags))
        return real_os_open(path, flags, *a, **k)

    def forbid(name):
        def f(*a, **k):
            violations.append((name, a))
            raise PermissionError(f"{name} is forbidden in tools")
        return f

    snapshot = {}
    for d in (world_dir, config_dir, snapshot_dir, data_dir):
        for root, _, files in os.walk(d):
            for f in files:
                p = os.path.join(root, f)
                snapshot[p] = (real_open(p, "rb").read(), os.stat(p).st_mtime_ns)

    monkeypatch.setattr(builtins, "open", guarded_open)
    monkeypatch.setattr(io, "open", guarded_io_open)
    monkeypatch.setattr(os, "open", guarded_os_open)
    for name in ("remove", "unlink", "rename", "replace", "mkdir", "makedirs", "rmdir", "truncate",
                 "chmod", "utime", "symlink", "link"):
        monkeypatch.setattr(os, name, forbid(f"os.{name}"))
    for name in ("rmtree", "move", "copy", "copyfile", "copy2"):
        monkeypatch.setattr(shutil, name, forbid(f"shutil.{name}"))

    for name, args in ALL_CALLS:
        r = call(full_server, name, args)
        assert not r.is_error, (name, r.content)
    monkeypatch.undo()

    assert violations == []
    assert any("r.0.0.mca" in p for p, _ in opened), "world files were not actually read"
    assert any("computercraft-server.toml" in p for p, _ in opened)
    for p, (data, mtime) in snapshot.items():
        with open(p, "rb") as fh:
            assert fh.read() == data, p
        assert os.stat(p).st_mtime_ns == mtime, p


def test_expected_errors_are_readable(data_dir, world_dir):
    server = build_server(data_dir, world_dir=world_dir)
    r = call(server, "find_blocks", {"dimension": OW, "corner1": [0, 0, 0], "corner2": [15, 15, 15],
                                     "block_id": "minecraft:diamond_ore"})
    assert r.is_error and "fair play" in r.content[0].text
    r = call(server, "recipe_lookup", {"item": "has space"})
    assert r.is_error and "not a resource id" in r.content[0].text
    r = call(build_server(data_dir), "world_info")
    assert r.is_error and "--server-dir" in r.content[0].text


def test_http_requires_bearer_token(data_dir):
    token = "t" * 40
    app = build_http_app(build_server(data_dir), token, ["testserver"])
    init = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                       "clientInfo": {"name": "test", "version": "1"}}}
    headers = {"Accept": "application/json, text/event-stream", "Content-Type": "application/json"}
    with TestClient(app) as client:
        assert client.post("/mcp", json=init, headers=headers).status_code == 401
        bad = dict(headers, Authorization="Bearer wrong")
        assert client.post("/mcp", json=init, headers=bad).status_code == 401
        good = dict(headers, Authorization=f"Bearer {token}")
        resp = client.post("/mcp", json=init, headers=good)
        assert resp.status_code == 200, resp.text
        assert resp.json()["result"]["serverInfo"]["name"] == "turtlebridge"


def test_main_cli(data_dir, tmp_path, world_dir, config_dir, monkeypatch, capsys):
    monkeypatch.delenv("TURTLEBRIDGE_TOKEN", raising=False)
    assert main(["--data-dir", data_dir, "--transport", "http"]) == 2
    assert main(["--data-dir", "/nonexistent"]) == 2
    # --server-dir derives world/, config/ and kubejs/exported/turtlebridge/
    server = tmp_path / "server"
    server.mkdir()
    os.symlink(world_dir, server / "world")
    os.symlink(config_dir, server / "config")
    assert main(["--data-dir", data_dir, "--server-dir", str(server), "--own-team", "team-own", "--self-check"]) == 0
    report = json.loads(capsys.readouterr().out)
    assert report["world_readable"] and report["overworld_region_files"] == 1
    assert report["configs_visible"] == ["computercraft-server.toml", "Advancedperipherals/world.toml"]
    assert report["snapshot_dir"].endswith(os.path.join("kubejs", "exported", "turtlebridge"))
    assert report["claimed_chunks_total"] == 2 and report["teams_with_names"] == ["Neighbours"]


@pytest.fixture(autouse=True)
def _no_network(monkeypatch):
    import socket

    def guard(*a, **k):
        raise AssertionError("tests must not open network connections")
    monkeypatch.setattr(socket.socket, "connect", guard)
