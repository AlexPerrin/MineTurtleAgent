"""End-to-end through the MCP protocol with the SDK's in-memory client, plus HTTP auth."""

import anyio
import pytest
from mcp import Client
from starlette.testclient import TestClient

from turtlebridge.server import build_http_app, build_server

EXPECTED_TOOLS = {
    "recipe_lookup", "recipe_tree", "item_sources", "item_tags", "star_status", "server_config",
    "server_snapshot", "bridge_info", "world_info", "block_at", "block_entity_at", "surface_map",
    "find_blocks", "claims_in_area", "plan_path",
}


def call(server, name, args=None):
    async def run():
        async with Client(server) as c:
            return await c.call_tool(name, args or {})
    return anyio.run(run)


def test_tools_listed_and_all_read_only(data_dir):
    server = build_server(data_dir)

    async def run():
        async with Client(server) as c:
            return await c.list_tools()
    tools = anyio.run(run).tools
    assert {t.name for t in tools} == EXPECTED_TOOLS
    for t in tools:
        assert t.annotations.read_only_hint is True and t.annotations.destructive_hint is False, t.name


def test_calls_through_protocol(data_dir, config_dir, snapshot_dir, policy_file):
    server = build_server(data_dir, config_dir, snapshot_dir, policy_file)
    r = call(server, "recipe_lookup", {"item": "mod:gear"})
    assert not r.is_error and r.structured_content["recipes"][0]["loaded_in_game"] is True
    r = call(server, "server_config", {})
    assert "computercraft-server.toml" in r.structured_content["available"]
    r = call(server, "server_snapshot", {"watch_name": "fuel_chest"})
    assert r.structured_content["entry"]["inventory"]["items"][0]["id"] == "minecraft:coal"
    r = call(server, "item_tags", {"item_or_tag": "minecraft:iron_ingot"})
    assert r.structured_content["tags"] == ["c:ingots/iron"]
    r = call(server, "block_at", {"dimension": "minecraft:overworld", "x": 3, "y": 60, "z": 3})
    assert r.structured_content["id"] == "minecraft:dirt"


def test_expected_errors_are_readable(data_dir, policy_file):
    server = build_server(data_dir, world_policy=policy_file)
    r = call(server, "block_at", {"dimension": "minecraft:overworld", "x": 999, "y": 60, "z": 3})
    assert r.is_error and "approved regions" in r.content[0].text
    r = call(server, "recipe_lookup", {"item": "has space"})
    assert r.is_error and "not a resource id" in r.content[0].text
    no_world = build_server(data_dir)
    r = call(no_world, "world_info")
    assert r.is_error and "--world-policy" in r.content[0].text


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


def test_main_refuses_http_without_token(data_dir, monkeypatch):
    from turtlebridge.server import main
    monkeypatch.delenv("TURTLEBRIDGE_TOKEN", raising=False)
    assert main(["--data-dir", data_dir, "--transport", "http"]) == 2
    assert main(["--data-dir", "/nonexistent"]) == 2


@pytest.fixture(autouse=True)
def _no_network(monkeypatch):
    import socket

    def guard(*a, **k):
        raise AssertionError("tests must not open network connections")
    monkeypatch.setattr(socket.socket, "connect", guard)
