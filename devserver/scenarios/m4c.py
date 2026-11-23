#!/usr/bin/env python3
"""M4c on the dev server: the fabricator builds the colony's AE2 grid column behind itself, the
coordinator moves the miners' service cell onto it, miners deposit straight into the colony grid,
and a request job delivers crafted items into it.

Starts from the M3e world (live hub layout, fabricator nook, user's ME under the floor stocked with
parts) plus the grid parts in the user's ME (the M4 stopgap: the user's ME supplies them):
  coordinator: births cap (default 4), grid = { service = (639,19,443) }, a request job
  fabricator:  deploy/fabricator.cfg (grid = 4 x 4k cells, fuel chest from the user's ME)

  python3 devserver/scenarios/m4c.py run [--cap 4] [--rate 100] [--minutes 30]
"""
import argparse
import os
import re
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)
import m3d  # noqa: E402
import m3e  # noqa: E402
from harness import World  # noqa: E402

GRID_PARTS = [("minecraft:chest", 4), ("ae2:interface", 2), ("advancedperipherals:me_bridge", 2), ("ae2:chest", 2),
              ("ae2:item_storage_cell_64k", 2, 1), ("ae2:crystal_resonance_generator", 2, 64),
              ("minecraft:coal", 1024), ("minecraft:stone", 64)]
SERVICE = (639, 19, 443)
FURNACE_REQ = '{["id"]="m4d-furnace-1",["item"]="minecraft:furnace",["n"]=1,["kind"]="request",["why"]="M4d: crafted from the colony grid",},'
COLUMN = {"fuel chest": (639, 18, 443), "interface": (639, 20, 443), "bridge": (639, 21, 443),
          "me chest": (639, 22, 443), "generator": (639, 23, 443)}
REQUEST = '["jobs"]={{["id"]="m4-req-1",["item"]="minecraft:stone",["n"]=32,["kind"]="request",["why"]="M4 acceptance: a request for N of an item",},},'


def build(w, cap):
    extra = (f'["births"]={{["cap"]={cap},["no_me"]=false,["backoff_s"]=60,}},'
             f'["grid"]={{["service"]={{["x"]={SERVICE[0]},["y"]={SERVICE[1]},["z"]={SERVICE[2]},}},}},' + REQUEST)
    m3d.build(w, hub="room", turtles=m3e.START, coord_extra=extra, fabricator=m3e.fabricator_nook,
              extra_ids=(w.ME_LOADER_ID,))
    print("stocking the user's ME: turtle parts + grid parts")
    w.me_stock(m3e.PARTS + GRID_PARTS)
    print("ME holds:", w.me_items())
    w.turn_on(m3e.FAB_ID)
    print("fabricator on")


def drive_items(w):
    out = w.block_data(COLUMN["me chest"])
    items = {}
    for n, iid in re.findall(r'"#": (\d+)L, id: "([^"]+)"', out):
        items[iid] = items.get(iid, 0) + int(n)
    return items


def column_state(w):
    return {k: w.block_data(p).split(" has the following")[0] != "" and not w.is_air(p) for k, p in COLUMN.items()}


def watch(w, minutes, rate):
    if rate != 20:
        print(w.tick_rate(rate))
    t0, last, seen = time.time(), None, 0
    drain = m3d.DepositDrain()
    done = {"built": None, "switched": None, "deposit": None, "request": None}
    try:
        while time.time() - t0 < minutes * 60:
            st = m3e.status(w)
            drain.tick(w, st)
            keep = [l for l in st.splitlines() if re.search(r"grid:|autonomy:|docks:|HALT|m4-req|grid-build", l)]
            summary = "\n".join(keep)
            if summary != last:
                print(f"[{time.time() - t0:5.0f}s] " + summary.replace("\n", "\n         "))
                last = summary
            log = w.read_file(m3e.FAB_ID, "colony/log.txt") or ""
            new = log.splitlines()[seen:]
            seen += len(new)
            for l in new:
                if re.search(r"job|grid|fail|HALT|error|waiting", l, re.I):
                    print("   fab: " + l)
            el = time.time() - t0
            if not done["built"] and "grid: built" in st:
                done["built"] = el
                print(f"== grid built after {el:.0f}s; column: {column_state(w)}")
            if done["built"] and not done["deposit"]:
                items = drive_items(w)
                if any(k != "minecraft:stone" for k in items):
                    done["deposit"] = el
                    print(f"== miners deposit into the colony grid after {el:.0f}s: {items}")
            if not done["request"]:
                m = re.search(r"m4-req-1\S* (\w+)", st)
                if drive_items(w).get("minecraft:stone", 0) >= 32 or (m and m.group(1) == "done"):
                    done["request"] = el
                    print(f"== request delivered after {el:.0f}s: drive {drive_items(w)}")
            if done["built"] and done["deposit"] and done["request"] and not done.get("m4d_added"):
                print("M4c acceptance met:", done)
                # M4d: a request only the colony's own (mined) stock can satisfy: the user's ME has no
                # cobblestone or furnace. Added the way a user would: config + coordinator reboot.
                cfg = w.read_file(m3d.COORD_ID, "colony/config.cfg")
                cfg = cfg.replace(REQUEST, REQUEST[:-2] + FURNACE_REQ + "},")
                w.write_file(m3d.COORD_ID, "colony/config.cfg", cfg)
                w.reboot(m3d.COORD_ID)
                done["m4d_added"] = el
                print(f"== M4d: furnace request added at {el:.0f}s")
            if done.get("m4d_added") and not done.get("m4d"):
                m = re.search(r"m4d-furnace-1\S* (\w+)", st)
                if m and m.group(1) in ("done", "failed"):
                    done["m4d"] = el
                    items = drive_items(w)
                    print(f"== M4d furnace request {m.group(1)} after {el:.0f}s; colony: furnace "
                          f"{items.get('minecraft:furnace', 0)}, cobblestone {items.get('minecraft:cobblestone', 0)}")
                    print([l for l in st.splitlines() if "m4d-furnace" in l or "cobblestone" in l])
                    return m.group(1) == "done" and items.get("minecraft:furnace", 0) >= 1
            time.sleep(5)
        print("time is up:", done)
        return False
    finally:
        if rate != 20:
            w.tick_rate(20)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["build", "watch", "run"])
    ap.add_argument("--cap", type=int, default=4)
    ap.add_argument("--minutes", type=float, default=30)
    ap.add_argument("--rate", type=float, default=20)
    a = ap.parse_args()
    w = World()
    if a.op in ("build", "run"):
        build(w, a.cap)
    if a.op in ("watch", "run"):
        sys.exit(0 if watch(w, a.minutes, a.rate) else 1)


if __name__ == "__main__":
    main()
