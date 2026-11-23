#!/usr/bin/env python3
"""M6a on the dev server: the M5 run (grid, machine column stages 1 and 2, standing orders) plus machine
stage 3: the fabricator crafts Iron Furnaces kits and Mekanism basic tier installers from plain
materials and upgrades its furnace (diamond furnace, from E with placeDown) and both Mekanism machines
(basic infusing / enriching factories) in place. Machine waits are in game time, so --rate 100 speeds
the whole run up.

Success: stage 3 built (furnace, infuser and chamber blocks upgraded) and every standing order delivered.
It prints the fabricator's step timing (live-equivalent: game seconds) for the steel chain, to compare
with the M5 baseline in docs/M6_DESIGN.md section 1.

  python3 -u devserver/scenarios/m6a.py run [--rate 100] [--minutes 30]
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
import m5  # noqa: E402
from harness import World  # noqa: E402

FURNACE = (639, 21, 441)
# kits: 9 iron (made), 17 gold, 6 diamonds, 2 glass; installers: planks, circuits (osmium + redstone)
EXTRA_ME = [("minecraft:gold_ingot", 32), ("minecraft:oak_planks", 8)]
UPGRADED = {"infuser": "mekanism:basic_infusing_factory", "chamber": "mekanism:basic_enriching_factory"}


def build(w, cap):
    m5.build(w, cap, upgrades=True)
    print("stocking the user's ME: stage 3 extras (gold, planks)")
    w.me_stock(EXTRA_ME)


def blocks(w):
    st = {k: v for k, v in m5.machine_state(w).items()}
    st["furnace"] = re.sub(r"^.*?id: \"([^\"]+)\".*$", r"\1", w.block_data(FURNACE).replace("\n", " "))
    return st


STEP = re.compile(r"\[(\d+)\] I step \d+/\d+ (\S+) (\d+) x (\S+): (\d+) s \(work (\d+), wait (\d+)\)")


def watch(w, minutes, rate, measure=False):
    if rate != 20:
        print(w.tick_rate(rate))
    t0, last, seen = time.time(), None, 0
    drain = m3d.DepositDrain()
    done, delivered, steps = {}, {}, []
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
                m = STEP.search(l)
                if m:
                    steps.append((int(m.group(1)), m.group(2), int(m.group(3)), m.group(4), int(m.group(5))))
            el = time.time() - t0
            for n in (1, 2, 3):
                if f"machines: stage {n}/3" in st and f"stage{n}" not in done:
                    done[f"stage{n}"] = el
                    print(f"== stage {n} after {el:.0f}s: {blocks(w)}")
            for item in m5.STOCK:
                for n in re.findall(r"stock-\d+ done \d+ x " + re.escape(item) + r" owner \d+ got (\d+)", st):
                    delivered[item] = max(delivered.get(item, 0), int(n))
            if "stage3" in done and all(delivered.get(i, 0) > 0 for i in m5.STOCK) and "stock" not in done:
                done["stock"] = el
                b = blocks(w)
                ok = (b["furnace"] == "ironfurnaces:diamond_furnace" and b["infuser"] == UPGRADED["infuser"]
                      and b["chamber"] == UPGRADED["chamber"])
                items = m5.colony_items(w)
                print(f"== every standing order delivered after {el:.0f}s: "
                      + ", ".join(f"{i} {items.get(i, 0)}" for i in m5.STOCK))
                print("blocks:", b, "upgraded" if ok else "NOT UPGRADED")
                print("step timing (game s) after stage 3:")
                for t, op, n, item, secs in steps:
                    if op in ("smelt", "mek") or op.startswith("grid"):
                        print(f"   [{t}] {op:5} {n:3} x {item}: {secs} s")
                print("M6a acceptance met:" if ok else "M6a FAILED:", done)
                if ok and measure:
                    measure_steel(w, seen)
                return ok
            time.sleep(5)
        print("time is up:", done)
        return False
    finally:
        if rate != 20:
            w.tick_rate(20)


def measure_steel(w, seen, timeout=900):
    """After acceptance: raise the steel target from 8 to 16 (coordinator config + reboot) and time the
    next steel top-up, which now runs through the diamond furnace and the factories."""
    cfg = w.read_file(m3d.COORD_ID, "colony/config.cfg")
    new = cfg.replace('["alltheores:steel_ingot"]=8,', '["alltheores:steel_ingot"]=16,')
    if new == cfg:
        print("measure: steel target not found in the coordinator config")
        return
    w.write_file(m3d.COORD_ID, "colony/config.cfg", new)
    w.reboot(m3d.COORD_ID)
    print("measure: steel target 16, coordinator rebooted; waiting for the next steel top-up")
    t0, lines = time.time(), []
    while time.time() - t0 < timeout:
        log = w.read_file(m3e.FAB_ID, "colony/log.txt") or ""
        new_lines = log.splitlines()[seen:]
        seen += len(new_lines)
        lines += new_lines
        if any(re.search(r"job stock-\d+ done: got 8", l) for l in lines) and any("steel_ingot" in l for l in lines):
            break
        time.sleep(5)
    print("measure: 8 steel after the upgrades (game s):")
    total = 0
    for l in lines:
        m = STEP.search(l)
        if m and m.group(2) in ("grid", "smelt", "mek", "deliver"):
            print(f"   {m.group(2):5} {m.group(3):>3} x {m.group(4)}: {m.group(5)} s (work {m.group(6)}, wait {m.group(7)})")
            total += int(m.group(5))
    print(f"measure: total {total} game s for the steel top-up (M5 baseline: about 390 s live)")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["build", "watch", "run"])
    ap.add_argument("--cap", type=int, default=2)
    ap.add_argument("--minutes", type=float, default=30)
    ap.add_argument("--rate", type=float, default=20)
    ap.add_argument("--measure", action="store_true", help="after acceptance, time an 8-steel top-up")
    a = ap.parse_args()
    w = World()
    if a.op in ("build", "run"):
        build(w, a.cap)
    if a.op in ("watch", "run"):
        sys.exit(0 if watch(w, a.minutes, a.rate, a.measure) else 1)


if __name__ == "__main__":
    main()
