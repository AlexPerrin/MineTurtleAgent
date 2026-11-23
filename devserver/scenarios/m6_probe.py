#!/usr/bin/env python3
"""M6 probes on the dev server: faster smelting, Mekanism upgrades, Oritech machines without a GUI,
block facing for a builder, and grid access for a second turtle.

Platform at y100, x695..716 z588..635 (south of the M5 probes, which end at z585).

  F   furnaces, each worked like the fabricator's furnace route: a turtle on top drops the input,
      a turtle beside it drops coal, a turtle below sucks the output and logs each arrival (ticks per item).
      F1 vanilla furnace upgraded IN PLACE by a turtle with Iron Furnaces kits (iron, gold, diamond),
         then smelts 8 iron dust.   F2 vanilla blast furnace: 8 iron dust, then 4 steel dust.
      F3 vanilla furnace: 8 iron dust (baseline).
      F4 a diamond furnace next to a computer + chest: which inventory slots take the augments?
  M   M1 metallurgic infuser: speed upgrades installed by turtle.place? ticks per op before/after.
      M2 enrichment chamber + basic tier installer by turtle.place: does it become a factory?
      M3 energized smelter: modes, 4 iron dust through the top face, ticks per op.
  O   O1 Oritech pulverizer: facing, drop raw iron, power from a Galore generator, suck the output.
      O2 Oritech centrifuge: core placed by turtle.place with a core in hand, then assembled by
         turtle.place with a stick (the controller's use-without-item path), 4 redstone.
      O3 Oritech powered furnace: same assembly, 4 iron dust, ticks per item.
  P   facing of blocks placed forward by an east-facing turtle (builder rules).
  B   a turtle SOUTH of an AP ME bridge imports into the grid and exports back ("@south").

  python3 devserver/scenarios/m6_probe.py run [--seconds 240]
  python3 devserver/scenarios/m6_probe.py report
"""
import argparse
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from harness import World  # noqa: E402
from m4_probe import PRELUDE  # noqa: E402

LO, HI = (695, 99, 588), (716, 106, 635)

COMMON = r'''
local function sel(name) for i = 1, 16 do local d = turtle.getItemDetail(i); if d and d.name == name then turtle.select(i); return true end end return false end
local function try(label, f, ...) local r = { pcall(f, ...) }; log(label, table.unpack(r)); return r[1], r[2] end
local function look(dir)
  local f = ({ front = turtle.inspect, up = turtle.inspectUp, down = turtle.inspectDown })[dir or "front"]
  local ok, d = f()
  if not ok then return "air" end
  local st = {}
  for k, v in pairs(d.state or {}) do st[#st + 1] = k .. "=" .. tostring(v) end
  table.sort(st)
  return d.name .. " {" .. table.concat(st, ",") .. "}"
end
local function methods(side)
  local ms = {}
  for _, m in ipairs(peripheral.getMethods(side) or {}) do ms[#ms + 1] = m end
  table.sort(ms)
  return table.concat({ peripheral.getType(side) }, "/") .. ": " .. table.concat(ms, " ")
end
-- collect from `dir` every second until `want` items arrived or timeout; logs each arrival time
local function total() local n = 0; for i = 1, 16 do n = n + turtle.getItemCount(i) end; return n end
local function collect(dir, want, timeout)
  local suck = ({ front = turtle.suck, up = turtle.suckUp, down = turtle.suckDown })[dir]
  local t0, base = os.clock(), total()
  local last = base
  while total() - base < want and os.clock() - t0 < timeout do
    sleep(1)
    while suck() do end
    local n = total()
    if n > last then log(string.format("out t=%.1f +%d", os.clock() - t0, n - last), mine()); last = n end
  end
  log("collected", total() - base, "of", want, "in", os.clock() - t0)
end
'''

MEK = r'''
local function state(p, tag)
  local r = {}
  for _, k in ipairs({ "getInput", "getOutput", "getEnergy", "getRecipeProgress", "getTicksRequired", "getInstalledUpgrades" }) do
    if p[k] then local ok, v = pcall(p[k]); r[#r + 1] = k .. "=" .. (type(v) == "table" and textutils.serialize(v, { compact = true }) or tostring(v)) end
  end
  log(tag, table.concat(r, " "))
end
'''


def furnace_trio(top_input, wait_s=12, then=None):
    """Scripts for a furnace worked from three sides: top (input), side (fuel), bottom (collect)."""
    top = f'at({wait_s}); log("look down", look("down")); sel("{top_input[0]}"); log("dropDown input", turtle.dropDown({top_input[1]}), mine())'
    if then:
        top += f'; at({wait_s} + 120); sel("{then[0]}"); log("dropDown 2nd input", turtle.dropDown({then[1]}), mine())'
    side = f'at({wait_s} - 2); sel("minecraft:coal"); log("drop coal (side)", turtle.drop(4), mine())'
    want = top_input[1] + (then[1] if then else 0)
    bottom = f'at({wait_s}); collect("up", {want}, 230)'
    return COMMON + top, COMMON + side, COMMON + bottom


PROBES = {}
for key, inp, then, wait in (("F1", ("alltheores:iron_dust", 8), None, 20),
                             ("F2", ("alltheores:iron_dust", 8), ("alltheores:steel_dust", 4), 5),
                             ("F3", ("alltheores:iron_dust", 8), None, 5)):
    PROBES[key + "T"], PROBES[key + "S"], PROBES[key + "B"] = furnace_trio(inp, wait, then)

# F1's side turtle first upgrades the furnace in front of it, then fuels it
PROBES["F1S"] = COMMON + r'''
log("before", look())
for _, kit in ipairs({ "ironfurnaces:upgrade_iron", "ironfurnaces:upgrade_gold", "ironfurnaces:upgrade_diamond" }) do
  sleep(1)
  if sel(kit) then log("place " .. kit, turtle.place(), "->", look(), mine()) end
end
at(18); sel("minecraft:coal"); log("drop coal (side)", turtle.drop(4), mine())
'''

PROBES["F4"] = r'''
sleep(2)
local fn, cn
for _, n in ipairs(peripheral.getNames()) do
  local t = table.concat({ peripheral.getType(n) }, " ")
  if t:find("furnace") then fn = n elseif t:find("chest") then cn = n end
  log("peripheral", n, table.concat({ peripheral.getType(n) }, "/"))
end
local f, c = peripheral.wrap(fn), peripheral.wrap(cn)
log("furnace size", f.size(), "list", f.list())
for s = 1, f.size() do
  for cs, it in pairs(c.list()) do
    local ok, n = pcall(c.pushItems, fn, cs, 1, s)
    if ok and n and n > 0 then log("slot", s, "took", it.name) break end
  end
end
log("furnace after", f.list(), "size", f.size())
'''

PROBES["M1"] = COMMON + MEK + r'''
sel("mekanism:metallurgic_infuser"); log("placeDown infuser", turtle.placeDown())
sleep(2)
local p = peripheral.wrap("bottom")
log("methods", methods("bottom"))
try("getSupportedUpgrades", p.getSupportedUpgrades)
state(p, "before")
for i = 1, 4 do sel("mekanism:upgrade_speed"); log("placeDown speed upgrade " .. i, turtle.placeDown(), mine()) end
sel("mekanism:upgrade_speed"); log("drop speed upgrade into the machine", turtle.dropDown(1), mine())
sleep(1); state(p, "after")
'''

PROBES["M2"] = COMMON + MEK + r'''
sel("mekanism:enrichment_chamber"); log("placeDown chamber", turtle.placeDown())
sleep(2)
log("before", look("down"), methods("bottom"))
sel("mekanism:basic_tier_installer"); log("placeDown installer", turtle.placeDown(), mine())
sleep(2)
log("after", look("down"))
local p = peripheral.wrap("bottom")
if p then log("methods", methods("bottom")); state(p, "factory") end
'''

PROBES["M3"] = COMMON + MEK + r'''
sel("mekanism:energized_smelter"); log("placeDown smelter", turtle.placeDown())
sleep(2)
local p = peripheral.wrap("bottom")
log("methods", methods("bottom"))
for _, s in ipairs({ "FRONT", "BACK", "LEFT", "RIGHT", "TOP", "BOTTOM" }) do try("ITEM mode " .. s, p.getMode, "ITEM", s) end
try("setMode TOP INPUT_OUTPUT", p.setMode, "ITEM", "TOP", "INPUT_OUTPUT")
sleep(4); state(p, "powered?")
sel("alltheores:iron_dust"); log("dropDown 4 iron dust", turtle.dropDown(4), mine())
collect("down", 4, 120)
state(p, "end")
'''

ORI_ASSEMBLE = r'''
log("placed", look(), methods("front"))
sel("oritech:machine_core_1"); log("place core (use controller with a core in hand)", turtle.place(), mine())
sleep(1); log("controller", look())
sel("minecraft:stick"); log("place stick (use controller)", turtle.place(), mine())
sleep(1); log("controller after", look())
'''

PROBES["O1"] = COMMON + r'''
sel("oritech:pulverizer_block"); log("place pulverizer (turtle faces north)", turtle.place())
sleep(1); log("placed", look(), methods("front"))
at(8); local p = peripheral.wrap("front"); if p and p.getEnergy then log("fe", p.getEnergy()) end
sel("minecraft:raw_iron"); log("drop 4 raw iron (front)", turtle.drop(4), mine())
collect("front", 12, 150)
'''

PROBES["O2"] = COMMON + r'''
sel("oritech:centrifuge_block"); log("place centrifuge (turtle faces north)", turtle.place())
sleep(1)
''' + ORI_ASSEMBLE + r'''
at(10); sel("minecraft:redstone"); log("drop 4 redstone", turtle.drop(4), mine())
collect("front", 4, 150)
'''

PROBES["O3"] = COMMON + r'''
sel("oritech:powered_furnace_block"); log("place powered furnace (turtle faces north)", turtle.place())
sleep(1)
''' + ORI_ASSEMBLE + r'''
at(10); sel("alltheores:iron_dust"); log("drop 4 iron dust", turtle.drop(4), mine())
collect("front", 4, 150)
'''

FACING_BLOCKS = ["oritech:pulverizer_block", "oritech:centrifuge_block", "ironfurnaces:iron_furnace",
                 "minecraft:blast_furnace", "minecraft:furnace", "generatorgalore:diamond_generator",
                 "mekanism:energized_smelter", "oritech:machine_core_1"]
for i, b in enumerate(FACING_BLOCKS):
    PROBES[f"P{i}"] = COMMON + f'''
sel("{b}"); log("place forward, turtle faces east", turtle.place(), look())
sel("{b}"); log("placeUp", turtle.placeUp(), look("up"))
'''

PROBES["B1"] = COMMON + r'''
sleep(3)
local b = peripheral.wrap("front")
log("bridge", methods("front"))
try("importItem @south 16 cobble", b.importItem, "@south", { name = "minecraft:cobblestone", count = 16 })
log("turtle", mine())
try("getItem cobble", function() local it = b.getItem({ name = "minecraft:cobblestone" }); return it and it.count end)
try("exportItem @south 5 cobble", b.exportItem, "@south", { name = "minecraft:cobblestone", count = 5 })
log("turtle", mine())
'''

IDS = {name: 3300 + i for i, name in enumerate(PROBES)}
GEN = "generatorgalore:obsidian_generator"

ORI_PHYSICAL = r'''
log("placed", look())
log("up", turtle.up()); sel("oritech:machine_core_1"); log("place core forward (above the controller)", turtle.place(), look())
log("down", turtle.down())
sleep(1); log("controller", look())
sel("minecraft:stick"); log("use controller with a stick", turtle.place(), look())
sleep(1)
if not look():find("assembled=true") then sel("minecraft:paper"); log("use controller with paper", turtle.place(), look()) end
sleep(1)
if not look():find("assembled=true") then sel("oritech:machine_core_1"); log("use controller with a core", turtle.place(), look()) end
'''
PROBES2 = {
    "O2b": COMMON + r'''
sel("oritech:centrifuge_block"); turtle.place()
''' + ORI_PHYSICAL + r'''
at(12); sel("minecraft:redstone"); log("drop 4 redstone", turtle.drop(4), mine())
collect("front", 4, 100)
''',
    "O3b": COMMON + r'''
sel("oritech:powered_furnace_block"); turtle.place()
''' + ORI_PHYSICAL + r'''
at(12); sel("alltheores:iron_dust"); log("drop 4 iron dust", turtle.drop(4), mine())
collect("front", 4, 100)
''',
}
IDS2 = {"O2b": 3330, "O3b": 3331}


def build2(w):
    """Re-probe of Oritech multiblock assembly (z615, east of the facing turtles)."""
    for name, cid in IDS2.items():
        w.wipe_computer(cid)
        w.write_file(cid, "startup.lua", PRELUDE + PROBES2[name])
    for (name, items), x in zip((("O2b", [("oritech:centrifuge_block", 1), ("minecraft:redstone", 4)]),
                                 ("O3b", [("oritech:powered_furnace_block", 1), ("alltheores:iron_dust", 4)])), (705, 710)):
        for p in ((x, 101, 615), (x, 102, 615), (x, 101, 616), (x, 102, 616), (x + 1, 101, 615), (x + 1, 102, 615)):
            w.setblock(p, "minecraft:air")
        powered(w, (x + 1, 101, 615))
        w.turtle((x, 101, 616), IDS2[name], facing="north", left=None, right=None, fuel=50,
                 items=items + [("oritech:machine_core_1", 2), ("minecraft:stick", 1), ("minecraft:paper", 1)])

PROBES3 = {"O2c": COMMON + r'''
sel("oritech:centrifuge_block"); log("place centrifuge", turtle.place(), look())
log("up", turtle.up()); sel("oritech:machine_core_1"); log("place core", turtle.place(), look()); log("down", turtle.down())
local side
for _, sd in ipairs({ "left", "right" }) do if peripheral.getType(sd) then side = sd end end
log("automata", side, side and methods(side))
local a = peripheral.wrap(side)
turtle.select(16) -- empty hand
try("useOnBlock (empty hand)", a.useOnBlock)
sleep(1); log("controller", look())
if not look():find("assembled=true") then sel("minecraft:stick"); try("useOnBlock (stick)", a.useOnBlock); sleep(1); log("controller", look()) end
at(10); sel("minecraft:redstone"); log("drop 4 redstone", turtle.drop(4), mine())
collect("front", 4, 60)
'''}


def build3(w):
    x = 712
    for p in ((x, 101, 615), (x, 102, 615), (x, 101, 616), (x, 102, 616), (x + 1, 101, 615), (x + 1, 102, 615)):
        w.setblock(p, "minecraft:air")
    w.wipe_computer(3332)
    w.write_file(3332, "startup.lua", PRELUDE + PROBES3["O2c"])
    powered(w, (x + 1, 101, 615))
    w.turtle((x, 101, 616), 3332, facing="north", left="advancedperipherals:weak_automata", right=None, fuel=500,
             items=[("oritech:centrifuge_block", 1), ("minecraft:redstone", 4), ("oritech:machine_core_1", 1),
                    ("minecraft:stick", 1)])

PROBES4 = {
    # K1: kits applied from ABOVE (placeDown), as the fabricator would from E
    "K1": COMMON + r'''
log("before", look("down"))
for _, kit in ipairs({ "ironfurnaces:upgrade_iron", "ironfurnaces:upgrade_gold", "ironfurnaces:upgrade_diamond" }) do
  sleep(1); sel(kit); log("placeDown " .. kit, turtle.placeDown(), "->", look("down"))
end
''',
    # Q1: infuser -> basic infusing factory by a forward place (the fabricator faces the machine's BACK); loading
    "Q1": COMMON + MEK + r'''
sel("mekanism:metallurgic_infuser"); log("place infuser", turtle.place(), look())
sleep(1)
sel("mekanism:basic_tier_installer"); log("place installer", turtle.place(), look())
sleep(2)
local p = peripheral.wrap("front")
log("methods", methods("front"))
for _, s in ipairs({ "FRONT", "BACK", "LEFT", "RIGHT", "TOP", "BOTTOM" }) do try("ITEM mode " .. s, p.getMode, "ITEM", s) end
try("isAutoSortEnabled", p.isAutoSortEnabled)
try("setMode BACK EXTRA", p.setMode, "ITEM", "BACK", "EXTRA")
sel("minecraft:coal"); log("drop 4 coal", turtle.drop(4), mine())
try("setMode BACK INPUT_OUTPUT", p.setMode, "ITEM", "BACK", "INPUT_OUTPUT")
sel("minecraft:iron_ingot"); log("drop 6 iron (auto-sort as placed)", turtle.drop(6), mine())
sleep(1)
for i = 0, 3 do try("getInput " .. i, p.getInput, i) end
sleep(25)
for i = 0, 3 do try("getOutput " .. i, p.getOutput, i) end
while turtle.suck() do end
log("sucked", mine())
''',
    # Q2: chamber factory with auto-sort switched on before loading
    "Q2": COMMON + MEK + r'''
sel("mekanism:enrichment_chamber"); turtle.place()
sleep(1); sel("mekanism:basic_tier_installer"); log("place installer", turtle.place(), look())
sleep(2)
local p = peripheral.wrap("front")
try("isAutoSortEnabled", p.isAutoSortEnabled)
try("setAutoSort true", p.setAutoSort, true)
try("isAutoSortEnabled", p.isAutoSortEnabled)
try("setMode BACK INPUT_OUTPUT", p.setMode, "ITEM", "BACK", "INPUT_OUTPUT")
sel("minecraft:raw_iron"); log("drop 6 raw iron", turtle.drop(6), mine())
sleep(1)
for i = 0, 3 do try("getInput " .. i, p.getInput, i) end
local t0 = os.clock()
sleep(12)
for i = 0, 3 do try("getOutput " .. i, p.getOutput, i) end
while turtle.suck() do end
log("sucked at", os.clock() - t0, mine())
''',
}
IDS4 = {"K1": 3340, "Q1": 3341, "Q2": 3342}


def build4(w):
    base = 630
    w.fill((697, 100, base), (716, 104, base + 2), "minecraft:air")
    for name, cid in IDS4.items():
        w.wipe_computer(cid)
        w.write_file(cid, "startup.lua", PRELUDE + PROBES4[name])
    # K1: furnace (700,101,630), turtle above
    w.setblock((700, 101, base), "minecraft:furnace[facing=south]")
    w.turtle((700, 102, base), IDS4["K1"], left=None, right=None, fuel=0,
             items=[("ironfurnaces:upgrade_iron", 1), ("ironfurnaces:upgrade_gold", 1), ("ironfurnaces:upgrade_diamond", 1)])
    # Q1/Q2: machine at (x,101,630) placed forward by a turtle at (x,101,631) facing north; generator east
    for name, x, items in (("Q1", 705, [("mekanism:metallurgic_infuser", 1), ("mekanism:basic_tier_installer", 1),
                                        ("minecraft:coal", 8), ("minecraft:iron_ingot", 6)]),
                           ("Q2", 710, [("mekanism:enrichment_chamber", 1), ("mekanism:basic_tier_installer", 1),
                                        ("minecraft:raw_iron", 6)])):
        powered(w, (x + 1, 101, base))
        w.turtle((x, 101, base + 1), IDS4[name], facing="north", left=None, right=None, fuel=0, items=items)


def bare(w, pos, name, items, facing="north"):
    w.turtle(pos, IDS[name], facing=facing, left=None, right=None, fuel=0, items=items)


def powered(w, gen_pos):
    """A Galore obsidian generator with a feeder turtle on top dropping 8 coal."""
    w.setblock(gen_pos, GEN)
    x, y, z = gen_pos
    cid = IDS.setdefault(f"G{x}_{z}", 3390 + len([k for k in IDS if k.startswith("G")]))
    w.wipe_computer(cid)
    w.write_file(cid, "startup.lua", PRELUDE + 'at(1); log("dropDown coal", turtle.dropDown(8), mine())')
    w.turtle((x, y + 1, z), cid, left=None, right=None, fuel=0, items=[("minecraft:coal", 8)])


def build(w):
    w.forceload(LO, HI)
    w.fill(LO, HI, "minecraft:air")
    w.fill((LO[0], 99, LO[2]), (HI[0], 99, HI[2]), "minecraft:stone")
    w.cmd("time set day")
    for name, cid in IDS.items():
        w.wipe_computer(cid)
        w.write_file(cid, "startup.lua", PRELUDE + PROBES[name])
    coal = [("minecraft:coal", 4)]

    # F: furnaces at y101 z590; top turtle y102, bottom y100, side turtle south (z591) facing north
    for key, x, block, extra in (("F1", 698, "minecraft:furnace",
                                  [("ironfurnaces:upgrade_iron", 1), ("ironfurnaces:upgrade_gold", 1),
                                   ("ironfurnaces:upgrade_diamond", 1)]),
                                 ("F2", 703, "minecraft:blast_furnace", []),
                                 ("F3", 708, "minecraft:furnace", [])):
        w.setblock((x, 101, 590), block + "[facing=south]")
        inputs = [("alltheores:iron_dust", 8)] + ([("alltheores:steel_dust", 4)] if key == "F2" else [])
        bare(w, (x, 102, 590), key + "T", inputs)
        bare(w, (x, 101, 591), key + "S", coal + extra)
        bare(w, (x, 100, 590), key + "B", [])
    # F4: diamond furnace (712,101,590), computer south of it, chest east of the computer
    w.setblock((712, 101, 590), "ironfurnaces:diamond_furnace[facing=south]")
    w.computer((712, 101, 591), IDS["F4"], facing="south")
    w.chest((713, 101, 591), [("ironfurnaces:augment_factory", 1), ("ironfurnaces:augment_speed", 1),
                              ("ironfurnaces:augment_blasting", 1)])

    # M: Mekanism machines at y101 z600, placed by a turtle above; generator east
    for key, x, items in (("M1", 700, [("mekanism:metallurgic_infuser", 1), ("mekanism:upgrade_speed", 5)]),
                          ("M2", 705, [("mekanism:enrichment_chamber", 1), ("mekanism:basic_tier_installer", 1)]),
                          ("M3", 710, [("mekanism:energized_smelter", 1), ("alltheores:iron_dust", 4)])):
        powered(w, (x + 1, 101, 600))
        bare(w, (x, 102, 600), key, items)

    # O: Oritech at y101 z610, placed forward by a north-facing turtle at z611; generator east
    for key, x, items in (("O1", 700, [("oritech:pulverizer_block", 1), ("minecraft:raw_iron", 4)]),
                          ("O2", 705, [("oritech:centrifuge_block", 1), ("oritech:machine_core_1", 2),
                                       ("minecraft:stick", 1), ("minecraft:redstone", 4)]),
                          ("O3", 710, [("oritech:powered_furnace_block", 1), ("oritech:machine_core_1", 2),
                                       ("minecraft:stick", 1), ("alltheores:iron_dust", 4)])):
        powered(w, (x + 1, 101, 610))
        bare(w, (x, 101, 611), key, items)

    # P: facing, one east-facing turtle per block at x697 z618+2i
    for i, b in enumerate(FACING_BLOCKS):
        bare(w, (697, 101, 618 + 2 * i), f"P{i}", [(b, 2)], facing="east")

    # B: creative cell, drive (1k cell), bridge at (712,101,625); the turtle south of the bridge
    w.setblock((710, 101, 625), "ae2:creative_energy_cell")
    w.setblock((711, 101, 625), "ae2:drive", {"inv": {"item0": {"id": "ae2:item_storage_cell_1k", "count": 1}}})
    w.setblock((712, 101, 625), "advancedperipherals:me_bridge")
    bare(w, (712, 101, 626), "B1", [("minecraft:cobblestone", 16)])


def report(w):
    for name, cid in IDS.items():
        print(f"===== {name} (#{cid}) =====")
        print(w.read_file(cid, "probe.log", "(no log)").rstrip())
    for pos in ((698, 101, 590), (705, 102, 610), (710, 102, 610), (705, 101, 610), (710, 101, 610)):
        print("block", pos, w.cmd(f"data get block {pos[0]} {pos[1]} {pos[2]}")[:400])
    for x in (698, 705, 710):
        print("block above", (x, 102, 610), w.cmd(f"execute if block {x} 102 610 minecraft:air"))


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["run", "report", "run2", "report2", "run3", "run4"])
    ap.add_argument("--seconds", type=float, default=240)
    a = ap.parse_args()
    w = World()
    if a.op == "run4":
        w.tick_rate(20)
        build4(w)
        time.sleep(a.seconds)
        for name, cid in IDS4.items():
            print(f"===== {name} (#{cid}) =====")
            print(w.read_file(cid, "probe.log", "(no log)").rstrip())
        return
    if a.op == "run3":
        w.tick_rate(20)
        build3(w)
        time.sleep(a.seconds)
        print(w.read_file(3332, "probe.log", "(no log)"))
        return
    if a.op in ("run2", "report2"):
        if a.op == "run2":
            w.tick_rate(20)
            build2(w)
            time.sleep(a.seconds)
        for name, cid in IDS2.items():
            print(f"===== {name} (#{cid}) =====")
            print(w.read_file(cid, "probe.log", "(no log)").rstrip())
        return
    if a.op == "run":
        w.tick_rate(20)
        build(w)
        time.sleep(a.seconds)
    report(w)


if __name__ == "__main__":
    main()
