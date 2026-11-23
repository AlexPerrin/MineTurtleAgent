#!/usr/bin/env python3
"""M5 on the dev server: after the M4 grid column, the fabricator builds the machine column in front
of its shaft (639,23..25,441): metallurgic infuser + Galore diamond generator (stage 1), then the
enrichment chamber from the infuser's own steel and circuits (stage 2). Then the coordinator's
standing orders keep the colony grid stocked (steel, circuits, infused alloy, iron via the ore hammer).

The user's ME (stopgap) holds plain materials only: copper/gold ingots, diamonds, redstone, osmium,
sand, cobblestone, raw iron, sticks, coal. No iron ingots: iron comes through the ore hammer (raw iron
+ hammer -> 2 dust -> furnace). A reader computer north of the generator (639,24,440) logs its FE
and coal (dev only: the cell is free air on live too, but nothing is placed there live).

  python3 devserver/scenarios/m5.py run [--rate 100] [--minutes 40]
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
import m4c  # noqa: E402
from harness import World  # noqa: E402
from m4_probe import PRELUDE  # noqa: E402

MACHINES = {"infuser": (639, 23, 441), "generator": (639, 24, 441), "chamber": (639, 25, 441)}
READER_ID, READER_POS = 3200, (639, 24, 440)
M5_ME = [("minecraft:copper_ingot", 48), ("minecraft:gold_ingot", 16), ("minecraft:diamond", 16),
         ("minecraft:redstone", 192), ("minecraft:cobblestone", 64), ("alltheores:osmium_ingot", 24),
         ("minecraft:sand", 16), ("minecraft:raw_iron", 128), ("minecraft:stick", 16)]
STOCK = {"alltheores:steel_ingot": 8, "mekanism:basic_control_circuit": 4, "mekanism:alloy_infused": 4,
         "minecraft:iron_ingot": 16}

READER = r'''
local p
while true do
  p = peripheral.wrap("back")
  if p and p.getEnergy then
    local coal = 0
    for _, s in pairs(p.list() or {}) do coal = coal + s.count end
    log("fe", p.getEnergy(), "/", p.getEnergyCapacity(), "fuel items", coal)
  end
  sleep(10)
end
'''


def lua_table(d):
    return "{" + "".join(f'["{k}"]={v},' for k, v in d.items()) + "}"


def build(w, cap, upgrades=False):
    extra = (f'["births"]={{["cap"]={cap},["no_me"]=false,["backoff_s"]=60,}},'
             f'["grid"]={{["service"]={{["x"]={m4c.SERVICE[0]},["y"]={m4c.SERVICE[1]},["z"]={m4c.SERVICE[2]},}},}},'
             f'["machines"]={{["backoff_s"]=60,["upgrades"]={"true" if upgrades else "false"},}},'
             f'["stock"]={{["every_s"]=60,["backoff_s"]=120,["items"]={lua_table(STOCK)},}},')
    m3d.build(w, hub="room", turtles=m3e.START, coord_extra=extra, fabricator=m3e.fabricator_nook,
              extra_ids=(w.ME_LOADER_ID,))
    for p in MACHINES.values():
        w.setblock(p, "minecraft:air")
    print("stocking the user's ME: turtle parts + grid parts + M5 materials")
    w.me_stock(m3e.PARTS + m4c.GRID_PARTS + M5_ME)
    print("ME holds:", w.me_items())
    w.wipe_computer(READER_ID)
    w.write_file(READER_ID, "startup.lua", PRELUDE + READER)
    w.computer(READER_POS, READER_ID, facing="north")  # its back (south) touches the generator cell
    w.turn_on(m3e.FAB_ID)
    print("fabricator on")


def machine_state(w):
    return {k: re.sub(r"^.*?id: \"([^\"]+)\".*$", r"\1", w.block_data(p).replace("\n", " ")) if not w.is_air(p) else "air"
            for k, p in MACHINES.items()}


def colony_items(w):
    return m4c.drive_items(w)


def watch(w, minutes, rate):
    if rate != 20:
        print(w.tick_rate(rate))
    t0, last, seen = time.time(), None, 0
    drain = m3d.DepositDrain()
    done, delivered = {}, {}
    try:
        while time.time() - t0 < minutes * 60:
            st = m3e.status(w)
            drain.tick(w, st)
            keep = [l for l in st.splitlines()
                    if re.search(r"grid:|machines|stock|last got|HALT|machines-|stock-\d+ (active|failed)", l)]
            summary = "\n".join(keep)
            if summary != last:
                print(f"[{time.time() - t0:5.0f}s] " + summary.replace("\n", "\n         "))
                last = summary
            log = w.read_file(m3e.FAB_ID, "colony/log.txt") or ""
            new = log.splitlines()[seen:]
            seen += len(new)
            for l in new:
                if re.search(r"job|machine|generator|fail|HALT|error|step \d", l, re.I):
                    print("   fab: " + l)
            el = time.time() - t0
            if "grid: built" in st and "grid" not in done:
                done["grid"] = el
                print(f"== grid built after {el:.0f}s")
            if "machines: stage 1/" in st and "stage1" not in done:
                done["stage1"] = el
                print(f"== stage 1 (infuser + generator) after {el:.0f}s: {machine_state(w)}")
            if "machines: stage 2/" in st and "stage2" not in done:
                done["stage2"] = el
                print(f"== stage 2 (chamber) after {el:.0f}s: {machine_state(w)}")
            # a later top-up of an item already at its target gets 0: count deliveries ever made
            for item in STOCK:
                for n in re.findall(r"stock-\d+ done \d+ x " + re.escape(item) + r" owner \d+ got (\d+)", st):
                    delivered[item] = max(delivered.get(item, 0), int(n))
            if "stage2" in done and all(delivered.get(i, 0) > 0 for i in STOCK) and "stock" not in done:
                done["stock"] = el
                items = colony_items(w)
                print(f"== every standing order delivered after {el:.0f}s: "
                      + ", ".join(f"{i} {items.get(i, 0)}" for i in STOCK))
                print("generator reader:\n" + (w.read_file(READER_ID, "probe.log") or "")[-1500:])
                print("M5 acceptance met:", done)
                return True
            time.sleep(5)
        print("time is up:", done)
        print("generator reader:\n" + (w.read_file(READER_ID, "probe.log") or "")[-1500:])
        return False
    finally:
        if rate != 20:
            w.tick_rate(20)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["build", "watch", "run"])
    ap.add_argument("--cap", type=int, default=2)
    ap.add_argument("--minutes", type=float, default=40)
    ap.add_argument("--rate", type=float, default=20)
    a = ap.parse_args()
    w = World()
    if a.op in ("build", "run"):
        build(w, a.cap)
    if a.op in ("watch", "run"):
        sys.exit(0 if watch(w, a.minutes, a.rate) else 1)


if __name__ == "__main__":
    main()
