#!/usr/bin/env python3
"""M3e on the dev server: the coordinator orders births by itself until the colony reaches the cap.

Starts from 2 miners (5, 9) and a stocked hub: the M3d world (scenarios/m3d.py) plus the real fabricator
nook at the live coordinates (deploy/fabricator.cfg, docs/M3_DESIGN.md "M3c birth as built"):
  fabricator turtle 16 (crafting table + modem) at (639,19,442) facing north, on its ME bridge (639,18,442);
  buffer chest (639,19,441); furnace (639,21,441); birth cell (639,20,440) with chests above/below and the
  disk drive (640,20,440) holding floppy 500 = the bootstrapper (written straight to disk/500/startup.lua).
The ME network is built under the hub floor (drive right under the fabricator's bridge) and stocked with
finished parts (--stock parts, default) or raw materials only (--stock raw: the fabricator smelts and crafts).

  python3 devserver/scenarios/m3e.py run [--cap 6] [--rate 100] [--minutes 30] [--stock parts|raw]
  python3 devserver/scenarios/m3e.py watch [...]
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
from harness import World, wait_until, PICKAXE, MODEM, DATA  # noqa: E402

FAB_ID, FAB_POS = 16, (639, 19, 442)
DISK_ID = 500
START = (5, 9)
PARTS = [("computercraft:turtle_normal", 8), (PICKAXE, 8, 1), (MODEM, 8), ("minecraft:coal", 512)]
# raw route per birth (docs: 7 raw iron, 15 cobble->stone, 6 sand->glass, redstone, 3 logs, 3 diamonds,
# 1 ender pearl, ~24 coal); stocked for 4 births with margin
RAW = [("minecraft:raw_iron", 40), ("minecraft:cobblestone", 80), ("minecraft:sand", 30),
       ("minecraft:redstone", 8), ("minecraft:oak_log", 16), ("minecraft:diamond", 16),
       ("minecraft:ender_pearl", 8, 16), ("minecraft:coal", 512)]


def fabricator_nook(w):
    # ME grid under the hub floor (y<=17 is solid rock below the room); drive touches the fabricator's bridge
    w.me_network(cells=8, drive=(639, 17, 442), controller=(640, 17, 442), energy=(641, 17, 442),
                 loader_bridge=(640, 16, 442), loader_dir="down", loader_computer=(641, 16, 442))
    w.setblock((639, 18, 442), "advancedperipherals:me_bridge")  # the fabricator's home marker + ME access
    w.chest((639, 19, 441))                                      # buffer chest, in front of the fabricator
    w.setblock((639, 21, 441), "minecraft:furnace[facing=north]")
    # floppy 500 with the bootstrapper, as colony/mkfloppy writes it (coordinator 15)
    body = open(os.path.join(m3d.REPO, "colony", "bootstrap.lua")).read()
    disk = os.path.join(DATA, "world", "computercraft", "disk", str(DISK_ID))
    os.makedirs(disk, exist_ok=True)
    with open(os.path.join(disk, "startup.lua"), "w") as f:
        f.write(f"local COORDINATOR = {m3d.COORD_ID}\n" + body)
    w.setblock((640, 20, 440), "computercraft:disk_drive[facing=west]",
               {"Item": {"id": "computercraft:disk", "count": 1, "components": {"computercraft:disk_id": DISK_ID}}})
    # the fabricator itself (off until the coordinator is up)
    m3d.install_colony(w, FAB_ID, open(os.path.join(m3d.REPO, "deploy", "fabricator.cfg")).read())
    w.turtle(FAB_POS, FAB_ID, facing="north", fuel=2000, left=MODEM, right="minecraft:crafting_table",
             on=False, label="fabricator")


def build(w, cap, stock, backoff):
    no_me = "false"
    births = f'["births"]={{["cap"]={cap},["no_me"]={no_me},["backoff_s"]={backoff},}},'
    m3d.build(w, hub="room", turtles=START, coord_extra=births, fabricator=fabricator_nook,
              extra_ids=(w.ME_LOADER_ID,))
    print("stocking the ME:", stock)
    w.me_stock(PARTS if stock == "parts" else RAW)
    print("ME holds:", w.me_items())
    w.turn_on(FAB_ID)
    print("fabricator on")


def status(w):
    return w.read_file(m3d.COORD_ID, "colony/status.txt") or ""


def watch(w, cap, minutes, rate):
    if rate != 20:
        print(w.tick_rate(rate))
    t0, last = time.time(), None
    seen = {}
    drain = m3d.DepositDrain()
    try:
        while time.time() - t0 < minutes * 60:
            st = status(w)
            drain.tick(w, st)
            keep = [l for l in st.splitlines() if re.search(r"autonomy:|docks:|boxes:|turtle \d+ ->|HALT", l)]
            summary = "\n".join(keep)
            if summary != last:
                print(f"[{time.time() - t0:5.0f}s] " + summary.replace("\n", "\n         "))
                last = summary
            log = w.read_file(FAB_ID, "colony/log.txt") or ""
            new = log.splitlines()[seen.get(FAB_ID, 0):]
            seen[FAB_ID] = seen.get(FAB_ID, 0) + len(new)
            for l in new:
                if re.search(r"job|birth|fail|HALT|error|waiting", l, re.I):
                    print("   fab: " + l)
            m = re.search(r"docks: (.*)", st)
            docked = len(re.findall(r"=turtle", m.group(1))) if m else 0
            if docked >= cap:
                print(f"cap reached: {docked} turtles on docks after {time.time() - t0:.0f}s")
                return True
            time.sleep(5)
        print("time is up")
        return False
    finally:
        if rate != 20:
            w.tick_rate(20)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["build", "watch", "run"])
    ap.add_argument("--cap", type=int, default=6)
    ap.add_argument("--stock", choices=["parts", "raw"], default="parts")
    ap.add_argument("--backoff", type=int, default=60)
    ap.add_argument("--minutes", type=float, default=30)
    ap.add_argument("--rate", type=float, default=20)
    a = ap.parse_args()
    w = World()
    if a.op in ("build", "run"):
        build(w, a.cap, a.stock, a.backoff)
    if a.op in ("watch", "run"):
        sys.exit(0 if watch(w, a.cap, a.minutes, a.rate) else 1)


if __name__ == "__main__":
    main()
