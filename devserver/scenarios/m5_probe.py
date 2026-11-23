#!/usr/bin/env python3
"""M5 probes on the dev server: power sources (FE/t measured) and Mekanism machines without a GUI.

Platform at y100, x695..716 z555..585 (south of the M4 probe scenes, which end at z545).

  P   power: one generator per column at y101 z560, a computer north of it reads its buffer
      (energy_storage) and inventory over time, a turtle feeds it 3 coal:
        AA coal generator (side drop), Galore copper/iron(side drop)/gold/diamond/obsidian (dropDown),
        Powah starter solar panel (no feed, day time). FE/t = buffer growth (nothing draws from it).
  M1  metallurgic infuser placed by turtle M1 (placeDown); a Galore obsidian generator east of it.
      M1 reads the Mekanism peripheral (type, facing, side modes), then works the whole steel chain through
      the TOP face only, switching its mode by CC: EXTRA for coal, INPUT_OUTPUT for iron/enriched iron/dust.
  M2  enrichment chamber placed by turtle M2 (placeDown), generator east, chests W/N/S/below.
      M2 turns on ITEM auto-eject (generator below) through the peripheral and drops raw iron: which chest gets the dust?
      M3 places a second chamber forward (turtle facing east): which way does it face?

  python3 devserver/scenarios/m5_probe.py run [--seconds 170]
  python3 devserver/scenarios/m5_probe.py report
"""
import argparse
import os
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
from harness import World  # noqa: E402
from m4_probe import PRELUDE  # noqa: E402

LO, HI = (695, 99, 555), (716, 106, 585)

READER = r'''
local side = "back"  -- the reader faces north; the generator is south of it
local p = peripheral.wrap(side)
log("type", peripheral.getType(side))
local last_e, last_t
for _, t in ipairs({2, 5, 10, 20, 30, 45, 60, 90, 120, 150, 165}) do
  at(t)
  local e = p and p.getEnergy and p.getEnergy()
  local items = {}
  if p and p.list then for s, it in pairs(p.list()) do items[#items + 1] = s .. ":" .. it.name .. "x" .. it.count end end
  local rate = ""
  if e and last_e then rate = string.format("%.1f FE/t", (e - last_e) / ((os.clock() - last_t) * 20)) end
  log(string.format("t%d", t), "fe", e, "/", p and p.getEnergyCapacity and p.getEnergyCapacity(), rate, table.concat(items, " "))
  last_e, last_t = e, os.clock()
end
'''

FEED_DOWN = 'at(1); log("dropDown coal", turtle.dropDown(3), mine())'
FEED_FRONT = 'at(1); log("drop coal", turtle.drop(3), mine())'

MEK_COMMON = r'''
local function sel(name) for i = 1, 16 do local d = turtle.getItemDetail(i); if d and d.name == name then turtle.select(i); return true end end end
local function try(label, f, ...) local r = { pcall(f, ...) }; log(label, table.unpack(r)); return r[1], r[2] end
local function describe(p, side)
  log("type", peripheral.getType(side))
  local ms = {}
  for _, m in ipairs(peripheral.getMethods(side) or {}) do ms[#ms + 1] = m end
  table.sort(ms); log("methods", table.concat(ms, " "))
  try("getDirection", p.getDirection)
  try("getConfigurableTypes", p.getConfigurableTypes)
  try("supported ITEM", p.getSupportedModes, "ITEM")
  for _, s in ipairs({ "FRONT", "BACK", "LEFT", "RIGHT", "TOP", "BOTTOM" }) do try("ITEM mode " .. s, p.getMode, "ITEM", s) end
  try("canEject ITEM", p.canEject, "ITEM"); try("isEjecting ITEM", p.isEjecting, "ITEM")
  try("redstone", p.getRedstoneMode)
end
local function state(p, tag)
  local r = {}
  for _, k in ipairs({ "getInput", "getOutput", "getEnergy", "getRecipeProgress", "getTicksRequired", "getInfuseType" }) do
    if p[k] then local ok, v = pcall(p[k]); r[#r + 1] = k .. "=" .. (type(v) == "table" and textutils.serialize(v, { compact = true }) or tostring(v)) end
  end
  log(tag, table.concat(r, " "))
end
'''

PROBES = {
    # ---- P: power ------------------------------------------------------------------------------
    "PA_R": READER, "PC_R": READER, "PI_R": READER, "PG_R": READER, "PD_R": READER, "PO_R": READER, "PS_R": READER,
    "PA_T": FEED_FRONT, "PI_T": FEED_FRONT,
    "PC_T": FEED_DOWN, "PG_T": FEED_DOWN, "PD_T": FEED_DOWN, "PO_T": FEED_DOWN,
    # generator feeders for M1/M2
    "M1_G": 'at(1); log("dropDown coal", turtle.dropDown(8), mine())',
    "M2_G": 'at(1); log("dropUp coal", turtle.dropUp(8), mine())',
    # ---- M1: metallurgic infuser, everything through the TOP face -----------------------------------
    "M1": MEK_COMMON + r'''
sel("mekanism:metallurgic_infuser"); log("placeDown infuser", turtle.placeDown())
sleep(1)
local p = peripheral.wrap("bottom")
describe(p, "bottom")
sel("minecraft:coal"); log("dropDown coal at default TOP mode", turtle.dropDown(1), mine())
try("setMode TOP EXTRA", p.setMode, "ITEM", "TOP", "EXTRA")
try("getMode TOP", p.getMode, "ITEM", "TOP")
sel("minecraft:coal"); log("dropDown 4 coal as EXTRA", turtle.dropDown(4), mine())
sleep(1); state(p, "after coal")
try("setMode TOP INPUT_OUTPUT", p.setMode, "ITEM", "TOP", "INPUT_OUTPUT")
try("getMode TOP", p.getMode, "ITEM", "TOP")
sel("minecraft:iron_ingot"); log("dropDown 2 iron", turtle.dropDown(2), mine())
local function drain(tag, want, timeout)
  local t0 = os.clock()
  while os.clock() - t0 < timeout do
    sleep(2); state(p, tag)
    while turtle.suckDown() do end
    local got = 0
    for i = 1, 16 do local d = turtle.getItemDetail(i); if d and d.name == want then got = got + d.count end end
    if got >= 2 then log(tag .. " got", want, got, "in", os.clock() - t0, "s", mine()); return true end
  end
  log(tag .. " timeout", mine())
end
drain("round1", "mekanism:enriched_iron", 50)
sel("mekanism:enriched_iron"); log("dropDown enriched iron", turtle.dropDown(2), mine())
drain("round2", "mekanism:dust_steel", 50)
state(p, "end")
''',
    # ---- M2: enrichment chamber with auto-eject, chests around ---------------------------------------
    "M2": MEK_COMMON + r'''
sel("mekanism:enrichment_chamber"); log("placeDown chamber", turtle.placeDown())
sleep(1)
local p = peripheral.wrap("bottom")
describe(p, "bottom")
try("setEjecting ITEM true", p.setEjecting, "ITEM", true)
try("isEjecting", p.isEjecting, "ITEM")
sel("minecraft:raw_iron"); log("dropDown 6 raw iron (TOP = INPUT)", turtle.dropDown(6), mine())
for _, t in ipairs({ 20, 40, 60, 90 }) do at(t); state(p, "t" .. t) end
''',
    "M3": MEK_COMMON + r'''
sel("mekanism:enrichment_chamber"); log("place forward (turtle faces east)", turtle.place())
sleep(1)
local p = peripheral.wrap("front")
try("getDirection", p.getDirection)
for _, s in ipairs({ "FRONT", "RIGHT" }) do try("ITEM mode " .. s, p.getMode, "ITEM", s) end
''',
}

IDS = {name: 3100 + i for i, name in enumerate(PROBES)}

GENERATORS = [  # (key, block, feed side)
    ("PA", "actuallyadditions:coal_generator", "front"),
    ("PC", "generatorgalore:copper_generator", "down"),
    ("PI", "generatorgalore:iron_generator", "front"),
    ("PG", "generatorgalore:gold_generator", "down"),
    ("PD", "generatorgalore:diamond_generator", "down"),
    ("PO", "generatorgalore:obsidian_generator", "down"),
]
CHESTS = [(699, 101, 580), (700, 101, 579), (700, 101, 581), (701, 101, 580)]


def build(w):
    w.forceload(LO, HI)
    w.fill(LO, HI, "minecraft:air")
    w.fill((LO[0], 99, LO[2]), (HI[0], 99, HI[2]), "minecraft:stone")
    w.cmd("time set day")
    for name, cid in IDS.items():
        w.wipe_computer(cid)
        w.write_file(cid, "startup.lua", PRELUDE + PROBES[name])
    t = dict(left=None, right=None, fuel=0)

    # P: generators at z560, reader computers north (z559) looking south
    for i, (key, block, feed) in enumerate(GENERATORS):
        x = 697 + 3 * i
        w.setblock((x, 101, 560), block)
        w.computer((x, 101, 559), IDS[key + "_R"], facing="north")
        if feed == "down":
            w.turtle((x, 102, 560), IDS[key + "_T"], items=[("minecraft:coal", 3)], **t)
        else:
            w.turtle((x, 101, 561), IDS[key + "_T"], facing="north", items=[("minecraft:coal", 3)], **t)
    w.setblock((716, 101, 560), "powah:solar_panel_starter")
    w.computer((716, 101, 559), IDS["PS_R"], facing="north")

    # M1: infuser goes to (700,101,570); generator east with its feeder on top
    w.setblock((701, 101, 570), "generatorgalore:obsidian_generator")
    w.turtle((701, 102, 570), IDS["M1_G"], items=[("minecraft:coal", 8)], **t)
    w.turtle((700, 102, 570), IDS["M1"], facing="north", fuel=100,
             items=[("mekanism:metallurgic_infuser", 1), ("minecraft:coal", 8), ("minecraft:iron_ingot", 2)], **{k: v for k, v in t.items() if k != "fuel"})

    # M2: chamber goes to (700,101,580); generator below, its feeder under it; chests W, N, S, E
    w.setblock((700, 100, 580), "generatorgalore:obsidian_generator")
    w.turtle((700, 99, 580), IDS["M2_G"], items=[("minecraft:coal", 8)], **t)
    for c in CHESTS:
        w.chest(c)
    w.turtle((700, 102, 580), IDS["M2"], facing="north", fuel=100,
             items=[("mekanism:enrichment_chamber", 1), ("minecraft:raw_iron", 6)], **{k: v for k, v in t.items() if k != "fuel"})
    # M3: forward placement, turtle facing east at (705,101,580) -> chamber at (706,101,580)
    w.turtle((705, 101, 580), IDS["M3"], facing="east", fuel=100,
             items=[("mekanism:enrichment_chamber", 1)], **{k: v for k, v in t.items() if k != "fuel"})


def report(w):
    for name, cid in IDS.items():
        print(f"===== {name} (#{cid}) =====")
        print(w.read_file(cid, "probe.log", "(no log)").rstrip())
    for c in CHESTS:
        print("chest", c, w.cmd(f"data get block {c[0]} {c[1]} {c[2]} Items"))
    for x, z in ((700, 570), (700, 580), (706, 580)):
        print("block", (x, 101, z), w.cmd(f"data get block {x} 101 {z}")[:300])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("op", choices=["run", "report"])
    ap.add_argument("--seconds", type=float, default=170)
    a = ap.parse_args()
    w = World()
    if a.op == "run":
        w.tick_rate(20)
        build(w)
        time.sleep(a.seconds)
    report(w)


if __name__ == "__main__":
    main()
