#!/usr/bin/env python3
"""M4a probes on the dev server: the AE2 facts M4 rests on, each checked by a turtle or computer.

Scenes (on a platform at y100, x695..715 z495..525, far from the M3 scene):
  A  ad-hoc grid, no controller, no cables: vibration chamber | drive (1k cell) | interface | me_bridge, in a row.
     Turtle A1 feeds coal into the chamber from above; turtle A2 drops cobblestone into the interface from
     above; computer CA reads the bridge (online, energy, items).
     Questions: does it form a grid without a controller? Does the chamber power it? Does an item dropped
     into an unconfigured interface end up in the drive?
  B  Actually Additions coal generator, charger on top of it, inscriber east of it.
     B1 feeds coal (south side); B2 above the inscriber inserts the silicon press; B3 east of it inserts
     silicon; B4 below sucks the output; B5 above the charger inserts certus and sucks it back.
     Questions: does the generator push FE into both? Which inscriber slot does each face fill by default?
     Can a turtle get printed silicon and charged certus out?
  C  Fluix in water: turtle C1 drops charged certus + redstone + nether quartz into a water source in
     front, then sucks.

  python3 devserver/scenarios/m4_probe.py run [--seconds 120]
Results: devserver probe logs are printed (each machine writes /probe.log).
"""
import argparse
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from harness import World, wait_until  # noqa: E402

LO, HI = (695, 99, 495), (715, 106, 545)

PRELUDE = r'''
local T0 = os.clock()
local function log(...)
  local parts = {}
  for _, v in ipairs({...}) do
    parts[#parts + 1] = type(v) == "table" and textutils.serialize(v, { compact = true }) or tostring(v)
  end
  local f = fs.open("probe.log", "a"); f.writeLine(string.format("[%5.1f] %s", os.clock() - T0, table.concat(parts, " "))); f.close()
end
local function at(t) local d = t - (os.clock() - T0); if d > 0 then sleep(d) end end
local function inv(side)
  local p = peripheral.wrap(side)
  if not p then return "no peripheral on " .. side end
  local out = { types = { peripheral.getType(side) } }
  if p.size then out.size = p.size() end
  if p.list then out.list = p.list() end
  if p.getEnergy then out.fe = p.getEnergy(); out.fe_cap = p.getEnergyCapacity() end
  return out
end
local function mine()
  local s = {}
  for i = 1, 16 do local d = turtle.getItemDetail(i); if d then s[#s + 1] = i .. ":" .. d.name .. "x" .. d.count end end
  return table.concat(s, " ")
end
if fs.exists("probe.log") then fs.delete("probe.log") end
'''

PROBES = {}
PROBES = {
    # ---- scene A -----------------------------------------------------------------------------
    "A1": r'''
log("chamber before", inv("bottom"))
log("dropDown coal", turtle.dropDown(16))
for _, t in ipairs({5, 20, 60}) do at(t); log("chamber t" .. t, inv("bottom")) end
''',
    "A2": r'''
at(10)
log("interface", inv("bottom"))
log("dropDown cobble", turtle.dropDown(64), "left:", mine())
at(15); log("interface after", inv("bottom"))
''',
    "CA": r'''
local b = peripheral.find("me_bridge")
for _, t in ipairs({2, 8, 14, 20, 40, 80}) do
  at(t)
  local ok, err = pcall(function()
    local items = {}
    for _, it in ipairs(b.getItems() or {}) do items[#items + 1] = it.name .. "x" .. it.count end
    log("bridge t" .. t, "online", b.isOnline(), "energy", b.getStoredEnergy(), "/", b.getEnergyCapacity(),
        "usage", b.getEnergyUsage(), "items", table.concat(items, " "), "cells", #(b.getCells() or {}))
  end)
  if not ok then log("bridge error t" .. t, err) end
end
''',
    # ---- scene B -----------------------------------------------------------------------------
    "B1": r'''
log("generator", inv("front"))
log("drop coal", turtle.drop(16))
for _, t in ipairs({5, 20, 40, 80}) do at(t); log("generator t" .. t, inv("front")) end
''',
    "B2": r'''
at(3)
log("inscriber before", inv("bottom"))
log("dropDown press (top face)", turtle.dropDown(1), mine())
log("inscriber after press", inv("bottom"))
for _, t in ipairs({10, 25, 45, 70, 100}) do at(t); log("inscriber t" .. t, inv("bottom")) end
''',
    "B3": r'''
at(6)
log("drop silicon (east face)", turtle.drop(4), mine())
log("inscriber after silicon", inv("front"))
''',
    "B4": r'''
at(8)
log("dropUp redstone (bottom face)", turtle.dropUp(1), mine())
for _, t in ipairs({40, 70, 100}) do
  at(t)
  local n = 0
  while turtle.suckUp() do n = n + 1 end
  log("suckUp t" .. t, n, mine())
end
''',
    "B5": r'''
at(3)
log("charger before", inv("bottom"))
log("dropDown certus", turtle.dropDown(2), mine())
for _, t in ipairs({15, 40, 70, 100}) do
  at(t)
  log("charger t" .. t, inv("bottom"))
  while turtle.suckDown() do end
  log("after suckDown t" .. t, mine())
end
''',
    # ---- scene C -----------------------------------------------------------------------------
    "C1": r'''
at(2)
for s = 1, 3 do turtle.select(s); log("drop slot " .. s, turtle.drop()) end
turtle.select(1)
for _, t in ipairs({10, 20, 40}) do
  at(t)
  local n = 0
  while turtle.suck() do n = n + 1 end
  log("suck t" .. t, n, mine())
end
''',
}

IDS = {"G1": 3061, "E1": 3041, "E2": 3042, "E3": 3043, "E4": 3044, "F1": 3051, "D2": 3031, "DA": 3032, "A1": 3001, "A2": 3002, "CA": 3003, "B1": 3011, "B2": 3012, "B3": 3013, "B4": 3014, "B5": 3015, "C1": 3021}


PROBES.update({
    # ---- scene E: a logic processor through the three inscriber faces --------------------------
    "E1": 'log("drop coal", turtle.drop(16))',
    "E2": r'''
at(3); log("top: printed logic", turtle.dropDown(1), mine())
for _, t in ipairs({20, 45, 80}) do at(t); log("inscriber t" .. t, inv("bottom")) end
''',
    "E3": r'''
at(4); log("side: redstone", turtle.drop(1), mine())
''',
    "E4": r'''
at(5); log("bottom: printed silicon", turtle.dropUp(1), mine())
for _, t in ipairs({45, 80}) do at(t); while turtle.suckUp() do end; log("suckUp t" .. t, mine()) end
''',
    # ---- scene F: a turtle builds the grid row and deposits into it -------------------------
    "F1": r'''
local function sel(name) for i = 1, 16 do local d = turtle.getItemDetail(i); if d and d.name == name then turtle.select(i); return true end end end
local function put(name) sel(name); log("placeDown " .. name, turtle.placeDown()) end
put("ae2:creative_energy_cell"); log("fwd", turtle.forward())
put("ae2:drive"); sel("ae2:item_storage_cell_1k"); log("dropDown cell into drive", turtle.dropDown()); log("drive", inv("bottom"))
log("fwd", turtle.forward()); put("ae2:interface")
log("fwd", turtle.forward()); put("advancedperipherals:me_bridge")
sleep(3)
local b = peripheral.wrap("bottom")
log("bridge type", peripheral.getType("bottom"), "online", b and b.isOnline())
log("back", turtle.back()); sel("minecraft:cobblestone"); log("dropDown cobble", turtle.dropDown())
log("fwd", turtle.forward()); sleep(3)
local items = {}
for _, it in ipairs(b.getItems() or {}) do items[#items + 1] = it.name .. "x" .. it.count end
log("bridge items", table.concat(items, " "))
''',
})
PROBES["G1"] = r'''
-- the bridge is behind this turtle (south): the turtle is "@north" as seen from the bridge
sleep(3)
local b = peripheral.wrap("back")
log("bridge", peripheral.getType("back"), "online", b.isOnline())
log("importItem from turtle", b.importItem("@north", { name = "minecraft:cobblestone", count = 10 }), mine())
log("exportItem to turtle", b.exportItem("@north", { name = "minecraft:cobblestone", count = 3 }), mine())
'''
PROBES["D2"] = PROBES["A2"]
PROBES["DA"] = PROBES["CA"]


def build_g(w):
    w.fill((695, 100, 537), (715, 106, 545), "minecraft:air")
    w.wipe_computer(IDS["G1"])
    w.write_file(IDS["G1"], "startup.lua", PRELUDE + PROBES["G1"])
    w.setblock((710, 101, 544), "ae2:creative_energy_cell")
    w.setblock((711, 101, 544), "ae2:drive", {"inv": {"item0": {"id": "ae2:item_storage_cell_1k", "count": 1}}})
    w.setblock((712, 101, 544), "advancedperipherals:me_bridge")
    w.turtle((712, 101, 543), IDS["G1"], facing="north", left=None, right=None, fuel=0,
             items=[("minecraft:cobblestone", 16)])


def build_ef(w):
    """Scenes E and F only (z 525..535)."""
    w.fill((695, 100, 526), (715, 106, 536), "minecraft:air")
    for name in ("E1", "E2", "E3", "E4", "F1"):
        w.wipe_computer(IDS[name])
        w.write_file(IDS[name], "startup.lua", PRELUDE + PROBES[name])
    w.setblock((700, 101, 530), "actuallyadditions:coal_generator")
    w.setblock((701, 101, 530), "ae2:inscriber")
    w.turtle((700, 101, 531), IDS["E1"], facing="north", left=None, right=None, fuel=0, items=[("minecraft:coal", 16)])
    w.turtle((701, 102, 530), IDS["E2"], left=None, right=None, fuel=0,
             items=[("ae2:printed_logic_processor", 1)])
    w.turtle((702, 101, 530), IDS["E3"], facing="west", left=None, right=None, fuel=0,
             items=[("minecraft:redstone", 1)])
    w.turtle((701, 100, 530), IDS["E4"], left=None, right=None, fuel=0, items=[("ae2:printed_silicon", 1)])
    w.turtle((706, 102, 530), IDS["F1"], facing="east", left=None, right=None, fuel=100,
             items=[("ae2:creative_energy_cell", 1), ("ae2:drive", 1), ("ae2:item_storage_cell_1k", 1),
                    ("ae2:interface", 1), ("advancedperipherals:me_bridge", 1), ("minecraft:cobblestone", 32)])


def build(w, energy_cell=False):
    w.forceload(LO, HI)
    w.fill(LO, HI, "minecraft:air")
    w.fill((LO[0], 99, LO[2]), (HI[0], 99, HI[2]), "minecraft:stone")
    for name, cid in IDS.items():
        w.wipe_computer(cid)
        w.write_file(cid, "startup.lua", PRELUDE + PROBES[name])

    # A: chamber | drive | interface | bridge along +x at y101 z500
    w.setblock((700, 101, 500), "ae2:vibration_chamber")
    w.setblock((701, 101, 500), "ae2:drive", {"inv": {"item0": {"id": "ae2:item_storage_cell_1k", "count": 1}}})
    w.setblock((702, 101, 500), "ae2:interface")
    w.setblock((703, 101, 500), "advancedperipherals:me_bridge")
    w.turtle((700, 102, 500), IDS["A1"], left=None, right=None, fuel=0, items=[("minecraft:coal", 16)])
    w.turtle((702, 102, 500), IDS["A2"], left=None, right=None, fuel=0, items=[("minecraft:cobblestone", 64)])
    w.computer((703, 101, 501), IDS["CA"])
    if energy_cell:
        w.setblock((701, 100, 500), "ae2:energy_cell")

    # D: same row on a creative energy cell (isolates the interface question from power)
    w.setblock((700, 101, 540), "ae2:creative_energy_cell")
    w.setblock((701, 101, 540), "ae2:drive", {"inv": {"item0": {"id": "ae2:item_storage_cell_1k", "count": 1}}})
    w.setblock((702, 101, 540), "ae2:interface")
    w.setblock((703, 101, 540), "advancedperipherals:me_bridge")
    w.turtle((702, 102, 540), IDS["D2"], left=None, right=None, fuel=0, items=[("minecraft:cobblestone", 64)])
    w.computer((703, 101, 541), IDS["DA"])

    # B: generator, charger on top, inscriber east
    w.setblock((700, 101, 510), "actuallyadditions:coal_generator")
    w.setblock((700, 102, 510), "ae2:charger")
    w.setblock((701, 101, 510), "ae2:inscriber")
    w.turtle((700, 101, 511), IDS["B1"], facing="north", left=None, right=None, fuel=0,
             items=[("minecraft:coal", 16)])
    w.turtle((701, 102, 510), IDS["B2"], left=None, right=None, fuel=0, items=[("ae2:silicon_press", 1)])
    w.turtle((702, 101, 510), IDS["B3"], facing="west", left=None, right=None, fuel=0, items=[("ae2:silicon", 4)])
    w.turtle((701, 100, 510), IDS["B4"], left=None, right=None, fuel=0, items=[("minecraft:redstone", 1)])
    w.turtle((700, 103, 510), IDS["B5"], left=None, right=None, fuel=0,
             items=[("ae2:certus_quartz_crystal", 2)])

    # C: water source in a stone cup, turtle facing it from the west
    w.fill((705, 100, 519), (707, 102, 521), "minecraft:stone")
    w.setblock((706, 101, 520), "minecraft:water")
    w.setblock((706, 102, 520), "minecraft:air")
    w.turtle((705, 101, 520), IDS["C1"], facing="east", left=None, right=None, fuel=0,
             items=[("ae2:charged_certus_quartz_crystal", 1), ("minecraft:redstone", 1), ("minecraft:quartz", 1)])


def report(w):
    for name, cid in IDS.items():
        print(f"===== {name} (#{cid}) =====")
        print(w.read_file(cid, "probe.log", "(no log)").rstrip())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["run", "run-ef", "run-g", "report"])
    ap.add_argument("--seconds", type=float, default=110)
    ap.add_argument("--energy-cell", action="store_true", help="scene A: AE2 energy cell under the drive")
    a = ap.parse_args()
    w = World()
    if a.op == "run":
        w.tick_rate(20)
        build(w, energy_cell=a.energy_cell)
        time.sleep(a.seconds)
    if a.op == "run-g":
        w.forceload(LO, HI)
        build_g(w)
        time.sleep(a.seconds)
    if a.op == "run-ef":
        w.tick_rate(20)
        w.forceload(LO, HI)
        build_ef(w)
        time.sleep(a.seconds)
    report(w)


if __name__ == "__main__":
    main()
