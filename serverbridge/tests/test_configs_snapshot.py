import json
import os

from turtlebridge import configs
from turtlebridge.snapshot import SnapshotStore, SNAPSHOT_FILE


def test_list_and_read_configs(config_dir):
    # allowlist only: other mods' configs (and server.properties) are never exposed
    assert configs.list_configs(config_dir) == ["computercraft-server.toml", "Advancedperipherals/world.toml"]
    assert "error" in configs.read_config(config_dir, "othermod-server.toml")
    assert "error" in configs.read_config(config_dir, "Othermod/x.toml")
    cc = configs.read_config(config_dir, "computercraft-server.toml")
    s = cc["summary"]
    assert s["private_addresses_denied"] is True
    assert s["turtle_fuel_limit"] == 20000 and s["max_websockets"] == 4
    ap = configs.read_config(config_dir, "Advancedperipherals/world.toml")
    assert ap["values"]["World"]["givePlayerBookOnJoin"] is False


def test_config_names_cannot_escape(config_dir):
    for name in ("../config/computercraft-server.toml", "/etc/passwd", "notes.txt", "Advancedperipherals/../x.toml"):
        assert "error" in configs.read_config(config_dir, name)
    assert configs.list_configs(None) == []
    assert configs.list_configs("/nonexistent/dir") == []


def test_snapshot_fresh_and_stale(snapshot_dir):
    t0 = 1795200000.0
    store = SnapshotStore(snapshot_dir, clock=lambda: t0 + 30)
    snap = store.snapshot()
    assert snap["available"] and not snap["stale"] and snap["age_seconds"] == 30
    assert snap["snapshot"]["server"]["tps"] == 20
    store.clock = lambda: t0 + 1000
    assert store.snapshot()["stale"] is True
    entry = store.watch_entry("main_cell")
    assert entry["entry"]["energy"]["stored"] == 250000
    assert store.watch_entry("nope")["available"] is False
    assert store.recipe_ids() == {"mod:gear", "mod:plate"}


def test_snapshot_keeps_last_good_copy(snapshot_dir):
    store = SnapshotStore(snapshot_dir, clock=lambda: 1795200000.0)
    assert store.snapshot()["available"]
    path = os.path.join(snapshot_dir, SNAPSHOT_FILE)
    with open(path, "w") as fh:
        fh.write('{"schema": "turtlebridge.snapsh')  # half-written by JsonIO.write
    snap = store.snapshot()
    assert snap["available"] and "read_error_using_cached" in snap
    os.remove(path)
    assert store.snapshot()["available"]


def test_snapshot_rejects_bad_schema(tmp_path):
    (tmp_path / SNAPSHOT_FILE).write_text(json.dumps({"schema": "other", "generated_at_ms": 1, "server": {}}))
    snap = SnapshotStore(str(tmp_path)).snapshot()
    assert snap["available"] is False and "schema" in snap["reason"]
    assert SnapshotStore(None).snapshot()["available"] is False
    assert SnapshotStore(str(tmp_path)).recipe_ids() is None
