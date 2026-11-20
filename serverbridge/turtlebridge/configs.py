"""Read CC:Tweaked / Advanced Peripherals config files from the server's config dir.

The bridge runs on the server host and reads <server>/config directly, read-only.
Only an allowlist is exposed (that directory also holds every other mod's config,
and server.properties next to it holds the RCON password): computercraft-server.toml
and Advancedperipherals/*.toml. A tool argument can only name a file returned by
list_configs(), so it cannot escape the directory.
"""

from __future__ import annotations

import os
import tomllib
from typing import Any

MAX_FILE_BYTES = 512 * 1024
ALLOWED_FILES = ("computercraft-server.toml",)
ALLOWED_DIRS = ("Advancedperipherals",)


def list_configs(config_dir: str | None) -> list[str]:
    if not config_dir or not os.path.isdir(config_dir):
        return []
    names = []
    for top in ALLOWED_FILES:
        if os.path.isfile(os.path.join(config_dir, top)):
            names.append(top)
    for sub in ALLOWED_DIRS:
        full = os.path.join(config_dir, sub)
        if os.path.isdir(full) and not os.path.islink(full):
            for name in sorted(os.listdir(full)):
                path = os.path.join(full, name)
                if name.endswith(".toml") and os.path.isfile(path) and not os.path.islink(path):
                    names.append(f"{sub}/{name}")
    return names


def read_config(config_dir: str | None, name: str) -> dict[str, Any]:
    available = list_configs(config_dir)
    if name not in available:
        return {"error": f"unknown config {name!r}", "available": available}
    path = os.path.join(config_dir, *name.split("/"))
    if os.path.getsize(path) > MAX_FILE_BYTES:
        return {"error": "file too large", "name": name}
    with open(path, "rb") as fh:
        try:
            data = tomllib.load(fh)
        except tomllib.TOMLDecodeError as exc:
            return {"error": f"TOML parse error: {exc}", "name": name}
    out: dict[str, Any] = {"name": name, "values": data}
    if name.startswith("computercraft-server"):
        out["summary"] = summarize_cc(data)
    return out


def summarize_cc(data: dict) -> dict:
    """The CC:Tweaked settings the colony actually depends on."""
    http = data.get("http", {})
    turtle = data.get("turtle", {})
    rules = http.get("rules", [])
    private_denied = any(r.get("host") == "$private" and r.get("action") == "deny" for r in rules)
    return {
        "http_enabled": http.get("enabled"),
        "websocket_enabled": http.get("websocket_enabled"),
        "max_websockets": http.get("max_websockets"),
        "max_requests": http.get("max_requests"),
        "private_addresses_denied": private_denied,
        "http_rules": rules,
        "turtle_need_fuel": turtle.get("need_fuel"),
        "turtle_fuel_limit": turtle.get("normal_fuel_limit"),
        "advanced_turtle_fuel_limit": turtle.get("advanced_fuel_limit"),
        "turtles_can_push": turtle.get("can_push"),
    }
