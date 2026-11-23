-- mockcc.lua: a small, deterministic CC:Tweaked simulator (plain Lua 5.2).
--
-- Two ways to use it:
--
-- 1. Single machine (M1 API, unchanged): newMachine() + m:boot(fn). boot installs
--    fresh CC globals (fs, turtle, os, peripheral, gps, settings) into _G, forgets
--    loaded "colony.*" modules and runs fn synchronously. A crash is injected by
--    counting "operations" (every turtle action and every file open/write/close)
--    and raising a CRASH error at operation N, either before the operation takes
--    effect or after it has (the nasty case: the world changed but the program
--    never saw the result).
--
-- 2. Multi machine (M2): newSim() owns one world, a virtual clock and a
--    scheduler. Every machine (turtle, computer, GPS host) runs its program as a
--    coroutine with its OWN global environment and its OWN require() that loads
--    code from the machine's virtual disk (so self-update really changes the
--    code that runs after a reboot). Blocking calls (turtle actions, os.sleep,
--    os.pullEvent, rednet.receive, gps.locate) yield to the scheduler. A crash
--    simply stops the coroutine at that point (no unwinding, so a pcall in the
--    program cannot swallow it); the machine then reboots with its disk intact.
--    Events behave like CC: a blocking turtle action or sleep discards events
--    that arrive meanwhile (CC filters them out), so a rednet message is only
--    seen by a program that is waiting in pullEvent/rednet.receive.
--
-- Axes: x east, y up, z south (like Minecraft/GPS). Facing 0=north(-z) 1=east
-- 2=south 3=west.

local M = {}

local DX = { [0] = 0, 1, 0, -1 }
local DZ = { [0] = -1, 0, 1, 0 }

M.CRASH = setmetatable({}, { __tostring = function() return "SIM_CRASH" end })

local function key(x, y, z) return x .. "," .. y .. "," .. z end

-- ------------------------------------------------------------------ block data
local DROPS = {
  ["minecraft:stone"] = "minecraft:cobblestone",
  ["minecraft:coal_ore"] = "minecraft:coal",
  ["minecraft:iron_ore"] = "minecraft:raw_iron",
  ["minecraft:diamond_ore"] = "minecraft:diamond",
  ["minecraft:grass_block"] = "minecraft:dirt",
}
local UNBREAKABLE = { ["minecraft:bedrock"] = true }
local LIQUID = { ["minecraft:lava"] = true, ["minecraft:water"] = true }
local FUEL = { -- fuel points per item
  ["minecraft:coal"] = 80, ["minecraft:charcoal"] = 80, ["minecraft:coal_block"] = 800,
  ["minecraft:lava_bucket"] = 1000, ["minecraft:planks"] = 15, ["minecraft:stick"] = 5,
  ["minecraft:oak_log"] = 15,
}
M.FUEL = FUEL

-- seconds a turtle action takes in the multi-machine sim (CC: animated actions 8 ticks)
local OP_TIME = { move = 0.4, turn = 0.4, dig = 0.4, place = 0.4, detect = 0.05, inspect = 0.05,
  drop = 0.05, suck = 0.05, refuel = 0.05, craft = 0.05, transfer = 0.05,
  me = 0.05 } -- AP peripheral methods are mainThread: one game tick each

local function newInv(n) return { size = n, slots = {} } end

local function deepcopy(v, depth)
  depth = depth or 0
  if depth > 50 then error("table too deep", 0) end
  local t = type(v)
  if t == "table" then
    local r = {}
    for k, x in pairs(v) do r[deepcopy(k, depth + 1)] = deepcopy(x, depth + 1) end
    return r
  elseif t == "function" or t == "thread" or t == "userdata" then
    error("Cannot serialize type " .. t, 0)
  end
  return v
end
M.deepcopy = deepcopy

-- ------------------------------------------------------------------ the world
function M.newWorld(opts)
  opts = opts or {}
  local w = {
    blocks = {},         -- key -> {name=, inv=}
    min_y = opts.min_y or 0,
    log = {},            -- {op=, x=, y=, z=, who=} for every dig/move/place
    lost = {},           -- items destroyed because the turtle inventory was full
    claims = opts.claims or {},
    turtles = {},        -- machines whose turtles stand in this world (multi-machine sim)
    bumps = 0,           -- moves that were blocked by another turtle
  }
  function w:get(x, y, z)
    if y < self.min_y then return { name = "minecraft:bedrock" } end
    return self.blocks[key(x, y, z)]
  end
  function w:set(x, y, z, name)
    if name == nil or name == "minecraft:air" then
      self.blocks[key(x, y, z)] = nil
    else
      local b = { name = name }
      if name == "minecraft:chest" then b.inv = newInv(27) end
      -- M4: an AE2 grid built in the world (one per world in the sim): the drive holds
      -- cells, an interface sends what it gets into the grid while it is online, a
      -- placed ME bridge joins it, the crystal resonance generator powers it
      if name == "ae2:drive" or name == "ae2:chest" then b.inv = newInv(name == "ae2:chest" and 2 or 10) end
      if name == "ae2:interface" or name == "advancedperipherals:me_bridge" or name == "ae2:crystal_resonance_generator" then
        self.placed_grid = self.placed_grid or M.newMEGrid()
        if not self.placed_power then self.placed_grid.online = false end
      end
      if name == "ae2:interface" then b.inv = newInv(9); b.sink = self.placed_grid end
      if name == "advancedperipherals:me_bridge" then b.grid = self.placed_grid end
      if name == "ae2:crystal_resonance_generator" then self.placed_power = true; self.placed_grid.online = true end
      -- M5: Mekanism machines and the Generator Galore generator (facing: set by the placer)
      if M.MEK_KINDS[name] then b.mek = M.newMek(M.MEK_KINDS[name], 0) end
      if M.GENERATORS[name] then b.inv = newInv(2); b.gen = { fe = 0 } end
      b.x, b.y, b.z = x, y, z
      self.blocks[key(x, y, z)] = b
    end
  end
  function w:fillBox(x1, y1, z1, x2, y2, z2, name)
    for x = math.min(x1, x2), math.max(x1, x2) do
      for y = math.min(y1, y2), math.max(y1, y2) do
        for z = math.min(z1, z2), math.max(z1, z2) do self:set(x, y, z, name) end
      end
    end
  end
  -- another turtle standing in a cell (turtles are solid to each other)
  function w:turtleAt(x, y, z, except)
    for _, m in ipairs(self.turtles) do
      local t = m.turtle_state
      if m ~= except and t.x == x and t.y == y and t.z == z then return m end
    end
    return nil
  end
  return w
end

-- add items to an inventory {size, slots}; returns how many fit (stacks of 64)
function M.addItem(inv, name, count, startSlot)
  local max = M.MAXSTACK[name] or 64
  local left = count
  local order = {}
  for i = 0, inv.size - 1 do order[#order + 1] = ((startSlot or 1) - 1 + i) % inv.size + 1 end
  for _, i in ipairs(order) do -- top up existing stacks first
    local s = inv.slots[i]
    if s and s.name == name and s.count < max and left > 0 then
      local add = math.min(max - s.count, left)
      s.count = s.count + add
      left = left - add
    end
  end
  for _, i in ipairs(order) do
    if left > 0 and not inv.slots[i] then
      local add = math.min(max, left)
      inv.slots[i] = { name = name, count = add }
      left = left - add
    end
  end
  return count - left
end

-- ------------------------------------------------------ crafting (turtle grid)
M.GRID = { 1, 2, 3, 5, 6, 7, 9, 10, 11 }   -- grid position (1..9, row-major) -> turtle slot
M.GRID_INDEX = {}
for g, i in ipairs(M.GRID) do M.GRID_INDEX[i] = g end

-- shift a 9-cell pattern (names or false) so its top-left used cell is at the top left
local function normGrid(g)
  local minr, minc = 3, 3
  for k = 1, 9 do
    if g[k] then minr = math.min(minr, math.floor((k - 1) / 3)); minc = math.min(minc, (k - 1) % 3) end
  end
  local r = {}
  for k = 1, 9 do r[k] = false end
  for k = 1, 9 do
    if g[k] then r[(math.floor((k - 1) / 3) - minr) * 3 + ((k - 1) % 3 - minc) + 1] = g[k] end
  end
  return r
end
M.normGrid = normGrid

-- recipes: list of {grid = {9 names or false}, out = name, n = count}
function M.matchRecipe(recipes, grid)
  local g = normGrid(grid)
  for _, r in ipairs(recipes) do
    local rg = normGrid(r.grid)
    local ok = true
    for k = 1, 9 do
      local want, have = rg[k] or false, g[k] or false
      if type(want) == "table" then -- a list of alternatives (a tag)
        local hit = false
        for _, a in ipairs(want) do if a == have then hit = true; break end end
        if not hit then ok = false; break end
      elseif want ~= have then ok = false; break end
    end
    if ok then return r end
  end
  return nil
end

-- ---------------------------------------------------- AE2 grid + AP ME bridge
-- A mock ME network. items: name -> count. patterns: name -> {n = out per craft,
-- inputs = {name = count}, time = seconds per craft}. Crafting jobs live in the grid
-- (they survive a crash of the computer that asked, as in AE2).
function M.newMEGrid(opts)
  opts = opts or {}
  local g = { items = {}, patterns = opts.patterns or {}, online = true, jobs = {}, next_job = 1,
    log = {}, calls = 0 }
  for k, v in pairs(opts.items or {}) do g.items[k] = v end
  function g:count(name) return self.items[name] or 0 end
  function g:take(name, n)
    local have = self.items[name] or 0
    n = math.min(n, have)
    self.items[name] = have - n
    if self.items[name] == 0 then self.items[name] = nil end
    return n
  end
  function g:add(name, n) if n > 0 then self.items[name] = (self.items[name] or 0) + n end end
  return g
end

function M.placeBridge(world, x, y, z, grid)
  world:set(x, y, z, "advancedperipherals:me_bridge")
  world:get(x, y, z).grid = grid
end

-- ------------------------------------------------------------ CC disk drive
-- files: path (relative to the disk root, e.g. "startup.lua") -> content, or nil for an
-- empty drive. Only booting from the disk is modelled (a disk startup runs instead of
-- the computer's own /startup.lua, as in CC's rom/startup.lua).
function M.placeDiskDrive(world, x, y, z, files)
  world:set(x, y, z, "computercraft:disk_drive")
  local b = world:get(x, y, z)
  b.drive = { disk = files and { files = files } or nil }
  return b
end

-- ------------------------------------- M5: Mekanism machines + Generator Galore generator
-- Modelled on what the dev-server probes showed (docs/M5_DESIGN.md §3):
-- * default ITEM side modes: FRONT/LEFT/TOP INPUT, RIGHT OUTPUT, BACK ENERGY, BOTTOM EXTRA
--   (infuser) or INPUT (chamber); LEFT = the facing turned clockwise; the CC peripheral
--   switches them (setMode)
-- * INPUT faces take only valid recipe inputs; EXTRA converts infusion items at once
--   (world.mek_chem: item -> {chemical, amount}, buffer 1000); OUTPUT and INPUT_OUTPUT
--   faces give the output slot
-- * one operation = MEK_OP_S seconds and MEK_FE FE, pulled from an adjacent generator,
--   which burns one coal into GEN_FE_PER_COAL FE when it runs low
-- Recipes: world.mek_recipes[kind][input] = {n_in, out, n_out, chem, amount}.
M.MEK_KINDS = { ["mekanism:metallurgic_infuser"] = "infuser", ["mekanism:enrichment_chamber"] = "chamber" }
M.MEK_PTYPE = { infuser = "metallurgicInfuser", chamber = "enrichmentChamber" }
M.GENERATORS = { ["generatorgalore:diamond_generator"] = true }
M.GEN_FUEL = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true }
M.MEK_OP_S, M.MEK_FE, M.GEN_FE_PER_COAL, M.MEK_CHEM_MAX = 10, 4000, 61440, 1000
M.MAXSTACK = {} -- item -> max stack size (tools: 1)

function M.newMek(kind, facing)
  return { kind = kind, facing = facing or 0, progress = 0,
    modes = { FRONT = "INPUT", LEFT = "INPUT", RIGHT = "OUTPUT", BACK = "ENERGY", TOP = "INPUT",
      BOTTOM = kind == "infuser" and "EXTRA" or "INPUT" } }
end

-- M6a: in-place upgrades applied by turtle.place against the block [V dev server 2026-11-23]:
-- Iron Furnaces kits (place() reports false but the furnace changes, contents kept) and the
-- Mekanism basic tier installer (place() true: the machine becomes a 3-process factory with
-- the same side modes; auto-sort off; getInput(i)/getOutput(i) from 0; getChemical...).
M.FURNACE_COOK = { ["minecraft:furnace"] = 10, ["ironfurnaces:iron_furnace"] = 8, ["ironfurnaces:gold_furnace"] = 6,
  ["ironfurnaces:diamond_furnace"] = 4 }
M.KITS = {
  ["ironfurnaces:upgrade_iron"] = { ["minecraft:furnace"] = "ironfurnaces:iron_furnace" },
  ["ironfurnaces:upgrade_gold"] = { ["ironfurnaces:iron_furnace"] = "ironfurnaces:gold_furnace" },
  ["ironfurnaces:upgrade_diamond"] = { ["ironfurnaces:gold_furnace"] = "ironfurnaces:diamond_furnace" },
  ["mekanism:basic_tier_installer"] = { ["mekanism:metallurgic_infuser"] = "mekanism:basic_infusing_factory",
    ["mekanism:enrichment_chamber"] = "mekanism:basic_enriching_factory" },
}
M.KIT_PLACE_RESULT = { ["mekanism:basic_tier_installer"] = true } -- Iron Furnaces kits: false
M.FACTORY_PTYPE = { infuser = "basicInfusingFactory", chamber = "basicEnrichingFactory" }
M.FACTORY_CHEM_MAX = 3000

-- apply a kit to block b (true if it applied)
function M.applyKit(b, kit)
  local to = M.KITS[kit] and M.KITS[kit][b.name]
  if not to then return false end
  b.name = to
  if b.furnace then b.furnace.cook_s = M.FURNACE_COOK[to] end
  if b.mek and not b.mek.procs then
    local k = b.mek
    k.procs = { { input = k.input, output = k.output, progress = k.progress or 0, powered = k.powered },
      { progress = 0 }, { progress = 0 } }
    k.input, k.output, k.progress, k.powered = nil, nil, 0, nil
    k.autosort = false
    k.chem_max = M.FACTORY_CHEM_MAX
  end
  return true
end

-- face of the block (0..3 = north/east/south/west, or "up"/"down") -> Mekanism relative side
function M.mekSide(mek, face)
  if face == "up" then return "TOP" elseif face == "down" then return "BOTTOM" end
  return ({ [0] = "FRONT", [1] = "LEFT", [2] = "BACK", [3] = "RIGHT" })[(face - mek.facing) % 4]
end

local function mekRecipe(world, k, name)
  local rs = world.mek_recipes and world.mek_recipes[k.kind]
  return rs and name and rs[name]
end

-- pull one operation's energy from an adjacent generator
function M.mekPull(world, b)
  for _, d in ipairs({ { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }) do
    local g = world:get(b.x + d[1], b.y + d[2], b.z + d[3])
    if g and g.gen then
      if g.gen.fe < M.MEK_FE then
        for i = 1, g.inv.size do
          local s = g.inv.slots[i]
          if s and M.GEN_FUEL[s.name] then
            s.count = s.count - 1
            if s.count == 0 then g.inv.slots[i] = nil end
            g.gen.fe = g.gen.fe + M.GEN_FE_PER_COAL
            g.gen.burned = (g.gen.burned or 0) + 1
            break
          end
        end
      end
      if g.gen.fe >= M.MEK_FE then g.gen.fe = g.gen.fe - M.MEK_FE; return true end
    end
  end
  return false
end

-- one process (a machine, or one of a factory's processes: p has input/output/progress/powered)
local function mekRun(world, b, k, p, t, now)
  for _ = 1, 100000 do
    if t >= now then break end
    local r = p.input and mekRecipe(world, k, p.input.name)
    local ok = r and p.input.count >= r.n_in
      and (not p.output or (p.output.name == r.out and p.output.count + r.n_out <= 64))
      and (not r.chem or (k.chem and k.chem.name == r.chem and k.chem.amount >= r.amount))
    if not ok then p.progress, p.powered = 0, false; break end
    if not p.powered then
      if not M.mekPull(world, b) then p.progress = 0; break end
      p.powered = true
    end
    local dt = math.min(M.MEK_OP_S - p.progress, now - t)
    p.progress, t = p.progress + dt, t + dt
    if p.progress >= M.MEK_OP_S - 1e-9 then
      p.progress, p.powered = 0, false
      p.input.count = p.input.count - r.n_in
      if p.input.count == 0 then p.input = nil end
      if r.chem then k.chem.amount = k.chem.amount - r.amount end
      if p.output then p.output.count = p.output.count + r.n_out else p.output = { name = r.out, count = r.n_out } end
      k.made = (k.made or 0) + r.n_out
    end
  end
end

function M.mekTick(world, b, now)
  local k = b.mek
  if not k.t then k.t = now; return end
  for _, p in ipairs(k.procs or { k }) do mekRun(world, b, k, p, k.t, now) end
  k.t = now
end

-- insert through a side; returns how many went in
function M.mekInsert(world, b, side, name, count)
  local k = b.mek
  local mode = k.modes[side]
  if mode == "INPUT" or mode == "INPUT_OUTPUT" then
    local r = mekRecipe(world, k, name)
    if not r then return 0 end
    local function into(p, n)
      if p.input and p.input.name ~= name then return 0 end
      local add = math.min(n, 64 - (p.input and p.input.count or 0))
      if add <= 0 then return 0 end
      if p.input then p.input.count = p.input.count + add else p.input = { name = name, count = add } end
      return add
    end
    if not k.procs then return into(k, count) end
    local moved = 0
    if k.autosort then -- spread in recipe-sized chunks over the processes [V: 6 raw iron -> 3/3]
      local progress = true
      while moved < count and progress do
        progress = false
        for _, p in ipairs(k.procs) do
          if moved >= count then break end
          local got = into(p, math.min(r.n_in, count - moved))
          if got > 0 then moved, progress = moved + got, true end
        end
      end
    else -- everything into the first process that takes it [V]
      for _, p in ipairs(k.procs) do
        if moved < count then moved = moved + into(p, count - moved) end
      end
    end
    return moved
  elseif mode == "EXTRA" then
    local c = world.mek_chem and world.mek_chem[name]
    if not c then return 0 end
    if k.chem and k.chem.amount > 0 and k.chem.name ~= c[1] then return 0 end
    local have = k.chem and k.chem.amount or 0
    local add = math.min(count, math.floor(((k.chem_max or M.MEK_CHEM_MAX) - have) / c[2]))
    if add <= 0 then return 0 end
    k.chem = { name = c[1], amount = have + add * c[2] }
    return add
  end
  return 0
end

-- the Mekanism CC peripheral (the methods M5 uses; each call is a crash point)
function M.makeMek(m, b)
  local k = b.mek
  local o = {}
  local MODES = { NONE = true, INPUT = true, OUTPUT = true, INPUT_OUTPUT = true, ENERGY = true, EXTRA = k.kind == "infuser" }
  local SIDE = { FRONT = true, BACK = true, LEFT = true, RIGHT = true, TOP = true, BOTTOM = true }
  local function call(f)
    return function(...)
      local after = m.opHook("me")
      M.mekTick(m.world, b, m.sim and m.sim.now or m.clock)
      local r = { f(...) }
      if after then m.crash() end
      return table.unpack(r)
    end
  end
  local function stack(s) return s and { name = s.name, count = s.count } or { name = "minecraft:air", count = 0 } end
  o.getMode = call(function(tp, side)
    if tp ~= "ITEM" or not SIDE[side] then error("bad argument", 0) end
    return k.modes[side]
  end)
  o.setMode = call(function(tp, side, mode)
    if tp ~= "ITEM" or not SIDE[side] or not MODES[mode] then error("bad argument", 0) end
    k.modes[side] = mode
  end)
  o.getDirection = call(function() return ({ [0] = "NORTH", "EAST", "SOUTH", "WEST" })[k.facing] end)
  o.getTicksRequired = call(function() return M.MEK_OP_S * 20 end)
  o.getEnergy = call(function() return 20000 end)
  if k.procs then -- M6a factory
    local function proc(i)
      if type(i) ~= "number" then error("Found 0 arguments, expected 1", 0) end
      local p = k.procs[i + 1]
      if not p then error("Process: '" .. i .. "' is out of bounds", 0) end
      return p
    end
    o.getInput = call(function(i) return stack(proc(i).input) end)
    o.getOutput = call(function(i) return stack(proc(i).output) end)
    o.getRecipeProgress = call(function(i) return math.floor(proc(i).progress * 20) end)
    o.isAutoSortEnabled = call(function() return k.autosort == true end)
    o.setAutoSort = call(function(v) k.autosort = v == true end)
    if k.kind == "infuser" then
      o.getChemical = call(function()
        return k.chem and k.chem.amount > 0 and { name = k.chem.name, amount = k.chem.amount } or { name = "mekanism:empty", amount = 0 }
      end)
      o.getChemicalCapacity = call(function() return k.chem_max end)
      o.dumpChemical = call(function() k.chem = nil end)
    end
    return o
  end
  o.getInput = call(function() return stack(k.input) end)
  o.getOutput = call(function() return stack(k.output) end)
  o.getRecipeProgress = call(function() return math.floor(k.progress * 20) end)
  if k.kind == "infuser" then
    o.getInfuseType = call(function()
      return k.chem and k.chem.amount > 0 and { name = k.chem.name, amount = k.chem.amount } or { name = "mekanism:empty", amount = 0 }
    end)
    o.dumpInfuseType = call(function() k.chem = nil end)
  end
  return o
end

-- ------------------------------------------------------------ vanilla furnace
-- A block with inv = 3 slots (1 input, 2 fuel, 3 output) and the vanilla face rules
-- (a turtle drops into the face it touches):
--   top face:    insert -> input slot (any item); extract <- input slot
--   bottom face: insert -> fuel slot (fuel only); extract <- output slot (and a bucket from fuel)
--   side faces:  insert -> fuel slot (fuel only); extract <- fuel slot
-- Smelting runs lazily on the sim clock: COOK_S per item, a fuel item burns FURNACE_FUEL
-- seconds (coal = 80 s = 8 items); the fire burns on while idle, as in vanilla.
M.SMELT = { ["minecraft:raw_iron"] = "minecraft:iron_ingot", ["minecraft:cobblestone"] = "minecraft:stone",
  ["minecraft:sand"] = "minecraft:glass" }
M.FURNACE_FUEL = { ["minecraft:coal"] = 80, ["minecraft:charcoal"] = 80 }
M.COOK_S = 10

function M.placeFurnace(world, x, y, z)
  world:set(x, y, z, "minecraft:furnace")
  local b = world:get(x, y, z)
  b.inv = newInv(3)
  b.furnace = { burn = 0, cook = 0 }
  return b
end

function M.furnaceTick(world, b, now)
  local f = b.furnace
  if not f.t then f.t = now; return end
  local slots = b.inv.slots
  local smelts = world.smelts or M.SMELT
  local t = f.t
  for _ = 1, 100000 do
    if t >= now then break end
    local inp = slots[1]
    local out = inp and smelts[inp.name]
    local o = slots[3]
    local room = out and (not o or (o.name == out and o.count < 64))
    if f.burn <= 0 then
      if not room then f.cook = 0; break end
      local fu = slots[2]
      local per = fu and M.FURNACE_FUEL[fu.name]
      if not per then f.cook = 0; break end
      fu.count = fu.count - 1
      if fu.count == 0 then slots[2] = nil end
      f.burn = per
    end
    if not room then
      local dt = math.min(f.burn, now - t)
      f.burn, t, f.cook = f.burn - dt, t + dt, 0
    else
      local cook = f.cook_s or M.COOK_S
      local dt = math.min(f.burn, cook - f.cook, now - t)
      f.burn, f.cook, t = f.burn - dt, f.cook + dt, t + dt
      if f.cook >= cook - 1e-9 then
        f.cook = 0
        inp.count = inp.count - 1
        if inp.count == 0 then slots[1] = nil end
        if o then o.count = o.count + 1 else slots[3] = { name = out, count = 1 } end
      end
    end
  end
  f.t = now
end

-- turtle side of the faces: dir is the turtle's direction towards the furnace
local FACE_OF = { down = "top", up = "bottom", forward = "side", back = "side" }
function M.furnaceInsert(b, dir, name, count)
  local face = FACE_OF[dir]
  local slot
  -- M6a: an Iron Furnaces furnace's bottom face is output only [V dev server 2026-11-23]
  if face == "bottom" and b.name ~= "minecraft:furnace" then return 0 end
  if face == "top" then slot = 1
  elseif M.FURNACE_FUEL[name] then slot = 2
  else return 0 end
  local s = b.inv.slots[slot]
  if s and s.name ~= name then return 0 end
  local add = math.min(count, 64 - (s and s.count or 0))
  if add <= 0 then return 0 end
  if s then s.count = s.count + add else b.inv.slots[slot] = { name = name, count = add } end
  return add
end
function M.furnaceExtractSlots(dir)
  local face = FACE_OF[dir]
  if face == "top" then return { 1 } end
  if face == "bottom" then return { 3 } end
  return { 2 }
end

local ABS_DIR = { north = { 0, 0, -1 }, south = { 0, 0, 1 }, east = { 1, 0, 0 }, west = { -1, 0, 0 },
  up = { 0, 1, 0 }, down = { 0, -1, 0 } }

-- The AP 0.8.2a ME bridge as seen from machine m (methods as in the jar; errors are
-- `nil, "STATUS"`, not thrown). exportItem/importItem take (target, filter) [jar 0.8.2a]. Targets: "@<dir>" with an absolute direction relative
-- to the bridge block; relative sides (front/left...) and peripheral names are not
-- modelled and give INVENTORY_NOT_FOUND. A turtle in the target cell is an inventory.
function M.makeBridge(m, block, bx, by, bz)
  local grid = block.grid
  local sim = m.sim
  local o = {}
  local function op()
    grid.calls = grid.calls + 1
    return m.opHook("me")
  end
  local function done(after, ...)
    if after then m.crash() end
    return ...
  end
  local function invAt(tgt)
    if type(tgt) ~= "string" or tgt:sub(1, 1) ~= "@" then return nil end
    local d = ABS_DIR[tgt:sub(2):lower()]
    if not d then return nil end
    local x, y, z = bx + d[1], by + d[2], bz + d[3]
    local tm = m.world:turtleAt(x, y, z)
    if tm then return tm.turtle_state.inv end
    local b = m.world:get(x, y, z)
    return b and b.inv or nil
  end
  local function filterName(f)
    if type(f) ~= "table" then error("bad argument (table expected)", 0) end
    if type(f.name) ~= "string" or f.name == "" then return nil, "EMPTY_FILTER" end
    return f.name
  end
  local function notConnected() return not grid.online end

  function o.isConnected() local a = op(); return done(a, grid.online) end
  function o.isOnline() local a = op(); return done(a, grid.online) end
  function o.getItem(f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    if not name:find(":", 1, true) then return done(a, nil, "ITEM_NOT_FOUND") end -- not a registry id
    local c = grid:count(name)
    if c == 0 and not grid.patterns[name] then return done(a, nil) end -- valid id, no stock, no pattern
    return done(a, { name = name, count = c, isCraftable = grid.patterns[name] ~= nil,
      displayName = name, maxStackSize = 64 })
  end
  function o.getItems()
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local r = {}
    for k, v in pairs(grid.items) do r[#r + 1] = { name = k, count = v } end
    table.sort(r, function(p, q) return p.name < q.name end)
    return done(a, r)
  end
  function o.isCraftable(f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    return done(a, grid.patterns[name] ~= nil)
  end
  function o.isCrafting(f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    for _, j in pairs(grid.jobs) do
      if j.name == name and not j.done then return done(a, true) end
    end
    return done(a, false)
  end
  -- move up to filter.count (default all) from the network into the target inventory
  function o.exportItem(tgt, f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    f = f or {}
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    local inv = invAt(tgt)
    if not inv then return done(a, nil, "INVENTORY_NOT_FOUND") end
    local want = math.min(f.count or 2147483647, grid:count(name))
    local moved = M.addItem(inv, name, want, 1)
    grid:take(name, moved)
    grid.log[#grid.log + 1] = { "export", name, moved }
    return done(a, moved)
  end
  function o.importItem(tgt, f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    local inv = invAt(tgt)
    if not inv then return done(a, nil, "INVENTORY_NOT_FOUND") end
    local left = f.count or 2147483647
    local moved = 0
    for i = 1, inv.size do
      local s = inv.slots[i]
      if left > 0 and s and s.name == name then
        local k = math.min(left, s.count)
        s.count = s.count - k; left = left - k; moved = moved + k
        if s.count == 0 then inv.slots[i] = nil end
      end
    end
    grid:add(name, moved)
    grid.log[#grid.log + 1] = { "import", name, moved }
    return done(a, moved)
  end
  -- asynchronous: returns a job object; inputs are taken at start, outputs added
  -- after n_crafts * time seconds; an "ae_crafting" event goes to the asking machine
  function o.craftItem(f)
    local a = op()
    if notConnected() then return done(a, nil, "NOT_CONNECTED") end
    local name, err = filterName(f)
    if not name then return done(a, nil, err) end
    local p = grid.patterns[name]
    if not p then return done(a, nil, "NOT_CRAFTABLE") end
    local amount = f.count or 1
    local crafts = math.ceil(amount / (p.n or 1))
    local job = { id = grid.next_job, name = name, amount = amount, done = false, error = nil }
    grid.next_job = grid.next_job + 1
    grid.jobs[job.id] = job
    local ok = true
    for k, v in pairs(p.inputs or {}) do if grid:count(k) < v * crafts then ok = false end end
    local function event(isErr, status)
      if sim and m.on ~= false then sim:push(m, { "ae_crafting", isErr, job.id, status, n = 4 }) end
    end
    if not ok or grid.fail_crafts then
      job.done = true; job.error = "MISSING_ITEMS"
      if sim then sim:at(sim.now + 0.1, function() event(true, "MISSING_ITEMS") end) end
    else
      for k, v in pairs(p.inputs or {}) do grid:take(k, v * crafts) end
      local finishJob = function()
        grid:add(name, crafts * (p.n or 1)); job.done = true
        grid.log[#grid.log + 1] = { "crafted", name, crafts * (p.n or 1) }
        event(false, "JOB_DONE")
      end
      if sim then sim:at(sim.now + crafts * (p.time or 1), finishJob) else finishJob() end
    end
    local jo = {}
    function jo.getId() return job.id end
    function jo.isDone() return job.done end
    function jo.hasErrorOccurred() return job.error ~= nil end
    function jo.isCanceled() return false end
    return done(a, jo)
  end
  return o
end

-- ----------------------------------------------------------------- the machine
function M.newMachine(opts)
  opts = opts or {}
  local m = {
    world = opts.world or M.newWorld(),
    files = {},            -- path -> content (committed on close only)
    dirs = { [""] = true },
    clock = 0,
    ops = 0,               -- operation counter for crash injection
    crash_at = nil,        -- operation number to crash on
    crash_phase = "before",-- "before" | "after"
    settings = {},
    boots = 0,
    id = opts.id or 1,
    kind = opts.kind or "turtle",
    label = opts.label,
    gps_enabled = opts.gps or false,
    gps_origin = opts.gps_origin or { 0, 0, 0 },
    tick_cost = opts.tick_cost or 0.4,
    chat = {},
    out = {},
    turtle_state = {
      x = opts.x or 0, y = opts.y or 64, z = opts.z or 0, facing = opts.facing or 0,
      fuel = opts.fuel or 0, fuel_limit = opts.fuel_limit or 20000, need_fuel = true,
      slot = 1, inv = newInv(16), tool = not opts.no_tool, crafty = opts.crafty,
    },
  }
  m.stats = { moves = 0, digs = 0, crashes = 0 }

  -- crash point: returns true when this call is the "after" crash
  local function opHook(kind)
    if m.sim then
      local dt = OP_TIME[kind]
      if dt then m.sim:wait(m, dt) end -- the action takes time; others run meanwhile
      m.ops = m.ops + 1
      if m.op_trace then m.op_trace[m.ops] = kind end
      if m.crash_at and m.ops == m.crash_at then
        m.crash_at = nil
        m.stats.crashes = m.stats.crashes + 1
        if m.crash_phase == "before" then m.sim:die(m) end
        return true
      end
      return false
    end
    -- a crash is sticky for the rest of the boot: if a pcall in the program
    -- swallowed it, the very next operation fails again (before any effect),
    -- which is the same as having died at the first one
    if m.dead then error(M.CRASH, 0) end
    m.ops = m.ops + 1
    m.clock = m.clock + m.tick_cost
    if m.op_trace then m.op_trace[m.ops] = kind end
    if m.crash_at and m.ops == m.crash_at then
      m.crash_at = nil
      m.stats.crashes = m.stats.crashes + 1
      m.dead = true
      if m.crash_phase == "before" then error(M.CRASH, 0) end
      return true -- caller must raise after applying the effect
    end
    return false
  end
  m.opHook = opHook

  local function crash()
    if m.sim then m.sim:die(m) end
    error(M.CRASH, 0)
  end
  m.crash = crash

  ---------------------------------------------------------------- inventory
  local addItem = M.addItem
  m.addItem = addItem

  ------------------------------------------------------------------ fs
  local function norm(p)
    local parts = {}
    for seg in tostring(p):gmatch("[^/]+") do
      if seg == ".." then parts[#parts] = nil elseif seg ~= "." then parts[#parts + 1] = seg end
    end
    return table.concat(parts, "/")
  end
  m.norm = norm

  local function makeFs()
    local fsapi = {}
    function fsapi.combine(a, b, ...)
      local r = norm(a .. "/" .. b)
      for _, c in ipairs({ ... }) do r = norm(r .. "/" .. c) end
      return r
    end
    function fsapi.exists(p) p = norm(p); return m.files[p] ~= nil or m.dirs[p] == true end
    function fsapi.isDir(p) return m.dirs[norm(p)] == true end
    function fsapi.isReadOnly() return false end
    function fsapi.makeDir(p)
      p = norm(p)
      local acc = ""
      for seg in p:gmatch("[^/]+") do
        acc = (acc == "") and seg or (acc .. "/" .. seg)
        m.dirs[acc] = true
      end
    end
    function fsapi.getSize(p) p = norm(p); return m.files[p] and #m.files[p] or 0 end
    function fsapi.getFreeSpace() return 1000000 end
    function fsapi.getName(p) return norm(p):match("([^/]*)$") end
    function fsapi.getDir(p) return norm(p):match("^(.*)/[^/]*$") or "" end
    function fsapi.delete(p)
      p = norm(p)
      if opHook("fs.delete") then m.files[p] = nil; crash() end
      m.files[p] = nil
      if m.dirs[p] then
        for f in pairs(m.files) do if f:sub(1, #p + 1) == p .. "/" then m.files[f] = nil end end
        m.dirs[p] = nil
      end
    end
    function fsapi.list(p)
      p = norm(p)
      local out, seen = {}, {}
      local prefix = p == "" and "" or (p .. "/")
      local function add(path)
        if path:sub(1, #prefix) == prefix and path ~= p then
          local rest = path:sub(#prefix + 1)
          local first = rest:match("^[^/]+")
          if first and not seen[first] then seen[first] = true; out[#out + 1] = first end
        end
      end
      for f in pairs(m.files) do add(f) end
      for d in pairs(m.dirs) do if d ~= "" then add(d) end end
      table.sort(out)
      return out
    end
    function fsapi.move(a, b)
      a, b = norm(a), norm(b)
      if opHook("fs.move") then crash() end
      if m.files[b] then error("Destination exists", 2) end
      if m.files[a] == nil then error("No such file", 2) end
      m.files[b], m.files[a] = m.files[a], nil
    end
    function fsapi.copy(a, b)
      a, b = norm(a), norm(b)
      if m.files[b] then error("Destination exists", 2) end
      m.files[b] = m.files[a]
    end
    function fsapi.open(p, mode)
      p = norm(p)
      if mode == "r" or mode == "rb" then
        local data = m.files[p]
        if not data then return nil, "No such file" end
        local pos = 1
        local h = {}
        function h.readAll() local s = data:sub(pos); pos = #data + 1; return s end
        function h.readLine()
          if pos > #data then return nil end
          local e = data:find("\n", pos, true)
          local line
          if e then line = data:sub(pos, e - 1); pos = e + 1 else line = data:sub(pos); pos = #data + 1 end
          return line
        end
        function h.read(n)
          if pos > #data then return nil end
          n = n or 1
          local s = data:sub(pos, pos + n - 1); pos = pos + n; return s
        end
        function h.close() end
        return h
      end
      -- write / append: file is created (and truncated for "w") right away;
      -- data only becomes visible when the handle is flushed or closed.
      if opHook("fs.open") then
        if mode == "w" or mode == "wb" then m.files[p] = "" end
        crash()
      end
      if mode == "w" or mode == "wb" then m.files[p] = "" elseif not m.files[p] then m.files[p] = "" end
      fsapi.makeDir(fsapi.getDir(p))
      local buf = {}
      local h = {}
      function h.write(s)
        if opHook("fs.write") then crash() end
        buf[#buf + 1] = tostring(s)
      end
      function h.writeLine(s) h.write(tostring(s) .. "\n") end
      function h.flush()
        m.files[p] = (m.files[p] or "") .. table.concat(buf)
        buf = {}
      end
      function h.close()
        local after = opHook("fs.close")
        local data = table.concat(buf)
        m.files[p] = (m.files[p] or "") .. data
        buf = {}
        if after then crash() end
      end
      return h
    end
    return fsapi
  end
  m.makeFs = makeFs

  -------------------------------------------------------------------- turtle
  local function ahead(dir)
    local t = m.turtle_state
    if dir == "up" then return t.x, t.y + 1, t.z
    elseif dir == "down" then return t.x, t.y - 1, t.z
    elseif dir == "back" then return t.x - DX[t.facing], t.y, t.z - DZ[t.facing]
    else return t.x + DX[t.facing], t.y, t.z + DZ[t.facing] end
  end

  local function logop(op, x, y, z)
    local w = m.world
    w.log[#w.log + 1] = { op = op, x = x, y = y, z = z, tx = m.turtle_state.x,
      ty = m.turtle_state.y, tz = m.turtle_state.z, who = m.id, t = m.sim and m.sim.now or m.clock }
  end

  -- what occupies a cell, seen from this turtle: a block, another turtle, or nil
  local function blockAt(x, y, z)
    local b = m.world:get(x, y, z)
    if b then return b end
    if m.sim and m.world:turtleAt(x, y, z, m) then return { name = "computercraft:turtle_normal", turtle = true } end
    return nil
  end

  local function makeTurtle()
    local T = {}
    local t = m.turtle_state

    local function finish(after, ...)
      if after then crash() end
      return ...
    end

    local function move(dir)
      local after = opHook("move")
      if t.need_fuel and t.fuel <= 0 then return finish(after, false, "Out of fuel") end
      local x, y, z = ahead(dir)
      local b = blockAt(x, y, z)
      if b and b.turtle then m.world.bumps = m.world.bumps + 1 end
      if b and not LIQUID[b.name] then return finish(after, false, "Movement obstructed") end
      -- (entities ignored in the sim)
      t.x, t.y, t.z = x, y, z
      if t.need_fuel then t.fuel = t.fuel - 1 end
      m.stats.moves = m.stats.moves + 1
      logop("move", x, y, z)
      return finish(after, true)
    end
    function T.forward() return move("forward") end
    function T.back() return move("back") end
    function T.up() return move("up") end
    function T.down() return move("down") end
    function T.turnLeft()
      local after = opHook("turn")
      t.facing = (t.facing + 3) % 4
      return finish(after, true)
    end
    function T.turnRight()
      local after = opHook("turn")
      t.facing = (t.facing + 1) % 4
      return finish(after, true)
    end

    local function dig(dir)
      local after = opHook("dig")
      if not t.tool then return finish(after, false, "No tool to dig with") end
      local x, y, z = ahead(dir)
      local b = blockAt(x, y, z)
      if not b then return finish(after, false, "Nothing to dig here") end
      if b.turtle or UNBREAKABLE[b.name] then return finish(after, false, "Unbreakable block detected") end
      if LIQUID[b.name] then return finish(after, false, "Nothing to dig here") end
      for _, c in ipairs(m.world.claims) do
        if x >= c[1] and x <= c[4] and y >= c[2] and y <= c[5] and z >= c[3] and z <= c[6] then
          return finish(after, false, "Cannot break protected block")
        end
      end
      logop("dig", x, y, z)
      m.world:set(x, y, z, nil)
      m.stats.digs = m.stats.digs + 1
      local drop = DROPS[b.name] or b.name
      if b.inv then -- a chest drops its contents too
        for _, s in pairs(b.inv.slots) do
          local n = addItem(t.inv, s.name, s.count, t.slot)
          if n < s.count then m.world.lost[#m.world.lost + 1] = { s.name, s.count - n } end
        end
      end
      local n = addItem(t.inv, drop, 1, t.slot)
      if n < 1 then m.world.lost[#m.world.lost + 1] = { drop, 1 } end
      return finish(after, true)
    end
    function T.dig() return dig("forward") end
    function T.digUp() return dig("up") end
    function T.digDown() return dig("down") end

    local function detect(dir)
      local after = opHook("detect")
      local b = blockAt(ahead(dir))
      return finish(after, b ~= nil and not LIQUID[b.name])
    end
    function T.detect() return detect("forward") end
    function T.detectUp() return detect("up") end
    function T.detectDown() return detect("down") end

    local function inspect(dir)
      local after = opHook("inspect")
      local b = blockAt(ahead(dir))
      if not b then return finish(after, false, "No block to inspect") end
      return finish(after, true, { name = b.name, state = {}, tags = {} })
    end
    function T.inspect() return inspect("forward") end
    function T.inspectUp() return inspect("up") end
    function T.inspectDown() return inspect("down") end

    -- the face of the block in direction dir that the turtle touches
    local function touchedFace(dir)
      if dir == "down" then return "up" elseif dir == "up" then return "down" end
      if dir == "back" then return t.facing end
      return (t.facing + 2) % 4
    end
    local function place(dir)
      local after = opHook("place")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to place") end
      local x, y, z = ahead(dir)
      local kb = M.KITS[s.name] and m.world:get(x, y, z)
      if M.KITS[s.name] and not kb then return finish(after, false, "Cannot place item here") end
      if kb then -- M6a: an upgrade kit used on the block in front
        if not M.applyKit(kb, s.name) then return finish(after, false, "Cannot place item here") end
        logop("upgrade", x, y, z)
        s.count = s.count - 1
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, M.KIT_PLACE_RESULT[s.name] == true)
      end
      if blockAt(x, y, z) then return finish(after, false, "Cannot place block here") end
      if s.name == "computercraft:turtle_normal" and m.sim then
        -- a placed turtle item is a new, switched-off turtle (no upgrades, no fuel);
        -- assumed to face the same way as the turtle that placed it [unverified in game]
        local nb = m.sim:addTurtle({ id = m.sim:newId(), x = x, y = y, z = z, facing = t.facing, fuel = 0,
          modem = false, no_tool = true, gps = m.gps_enabled, gps_origin = m.gps_origin })
        nb.program = "rom"
        nb.born_from = m.id
        logop("place", x, y, z)
        s.count = s.count - 1
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      m.world:set(x, y, z, s.name)
      local nb = m.world:get(x, y, z)
      if nb and nb.mek then -- faces the way the turtle faces (forward), away from it (up/down) [V]
        nb.mek.facing = dir == "forward" and t.facing or (t.facing + 2) % 4
      end
      logop("place", x, y, z)
      s.count = s.count - 1
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, true)
    end
    function T.place() return place("forward") end
    function T.placeUp() return place("up") end
    function T.placeDown() return place("down") end

    local function drop(dir, count)
      local after = opHook("drop")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to drop") end
      count = math.min(count or s.count, s.count)
      local b = m.world:get(ahead(dir))
      if b and b.mek then
        M.mekTick(m.world, b, m.sim and m.sim.now or m.clock)
        local moved = M.mekInsert(m.world, b, M.mekSide(b.mek, touchedFace(dir)), s.name, count)
        if moved == 0 then return finish(after, false, "No space for items") end
        s.count = s.count - moved
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      if b and b.furnace then
        M.furnaceTick(m.world, b, m.sim and m.sim.now or m.clock)
        local moved = M.furnaceInsert(b, dir, s.name, count)
        if moved == 0 then return finish(after, false, "No space for items") end
        s.count = s.count - moved
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      if b and b.sink and b.sink.online then -- an ME interface on an online grid
        b.sink:add(s.name, count)
        s.count = s.count - count
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      if b and b.inv then
        local moved = addItem(b.inv, s.name, count, 1)
        if moved == 0 then return finish(after, false, "No space for items") end
        s.count = s.count - moved
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      local tx, ty, tz = ahead(dir)
      local tm = m.sim and m.world:turtleAt(tx, ty, tz, m)
      if tm then -- a turtle is an inventory
        local moved = addItem(tm.turtle_state.inv, s.name, count, 1)
        if moved == 0 then return finish(after, false, "No space for items") end
        s.count = s.count - moved
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      -- dropped on the ground: lost to us
      m.world.lost[#m.world.lost + 1] = { s.name, count }
      s.count = s.count - count
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, true)
    end
    function T.drop(c) return drop("forward", c) end
    function T.dropUp(c) return drop("up", c) end
    function T.dropDown(c) return drop("down", c) end

    local function suck(dir, count)
      local after = opHook("suck")
      local b = m.world:get(ahead(dir))
      if b and b.mek then
        M.mekTick(m.world, b, m.sim and m.sim.now or m.clock)
        local mode = b.mek.modes[M.mekSide(b.mek, touchedFace(dir))]
        local holder = b.mek
        for _, p in ipairs(b.mek.procs or {}) do if p.output then holder = p; break end end
        local o = holder.output
        if not o or (mode ~= "OUTPUT" and mode ~= "INPUT_OUTPUT") then return finish(after, false, "No items to take") end
        local moved = addItem(t.inv, o.name, math.min(count or o.count, o.count), t.slot)
        if moved == 0 then return finish(after, false, "No space for items") end
        o.count = o.count - moved
        if o.count == 0 then holder.output = nil end
        return finish(after, true)
      end
      if not (b and b.inv) then return finish(after, false, "No items to take") end
      local order
      if b.furnace then
        M.furnaceTick(m.world, b, m.sim and m.sim.now or m.clock)
        order = M.furnaceExtractSlots(dir)
      else
        order = {}
        for i = 1, b.inv.size do order[i] = i end
      end
      for _, i in ipairs(order) do
        local s = b.inv.slots[i]
        if s then
          local take = math.min(count or s.count, s.count)
          local moved = addItem(t.inv, s.name, take, t.slot)
          if moved > 0 then
            s.count = s.count - moved
            if s.count == 0 then b.inv.slots[i] = nil end
            return finish(after, true)
          end
        end
      end
      return finish(after, false, "No items to take")
    end
    function T.suck(c) return suck("forward", c) end
    function T.suckUp(c) return suck("up", c) end
    function T.suckDown(c) return suck("down", c) end

    -- upgrades: pickaxe (dig), wireless modem (rednet), crafting table (craft). equip swaps the
    -- selected slot with the upgrade on that side (an empty slot unequips).
    local UPGRADE = { ["minecraft:diamond_pickaxe"] = "tool", ["computercraft:wireless_modem_normal"] = "modem",
      ["minecraft:crafting_table"] = "crafty" }
    local function upgrades()
      if not t.up then
        t.up = {}
        if m.modem_side == "left" or m.modem_side == "right" then t.up[m.modem_side] = "computercraft:wireless_modem_normal" end
        local free = m.modem_side == "left" and "right" or "left"
        if t.tool then t.up[free] = "minecraft:diamond_pickaxe"
        elseif t.crafty then t.up[free] = "minecraft:crafting_table" end
      end
      return t.up
    end
    local function equip(side)
      local after = opHook("equip")
      local up = upgrades()
      local s = t.inv.slots[t.slot]
      if s and not UPGRADE[s.name] then return finish(after, false, "Not a valid upgrade") end
      local old = up[side]
      if not s and not old then return finish(after, false, "Nothing to equip") end
      if s then
        s.count = s.count - 1
        if s.count == 0 then t.inv.slots[t.slot] = nil end
      end
      up[side] = s and s.name or nil
      if old then addItem(t.inv, old, 1, t.slot) end
      t.tool, t.crafty, m.modem_side = false, false, nil
      for sd, name in pairs(up) do
        local k = UPGRADE[name]
        if k == "tool" then t.tool = true elseif k == "crafty" then t.crafty = true else m.modem_side = sd end
      end
      return finish(after, true)
    end
    local function getEquipped(side)
      local after = opHook("inspect")
      local n = upgrades()[side]
      return finish(after, n and { name = n, count = 1 } or nil)
    end
    function T.getEquippedLeft() return getEquipped("left") end
    function T.getEquippedRight() return getEquipped("right") end
    function T.equipLeft() return equip("left") end
    function T.equipRight() return equip("right") end

    function T.select(n) t.slot = n; return true end
    function T.getSelectedSlot() return t.slot end
    function T.getItemCount(n) local s = t.inv.slots[n or t.slot]; return s and s.count or 0 end
    function T.getItemSpace(n)
      local s = t.inv.slots[n or t.slot]
      return s and (64 - s.count) or 64
    end
    function T.getItemDetail(n)
      local s = t.inv.slots[n or t.slot]
      if not s then return nil end
      return { name = s.name, count = s.count }
    end
    function T.transferTo(dst, count) -- a queued turtle command in CC, so a crash point
      local after = opHook("transfer")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false) end
      local d = t.inv.slots[dst]
      count = count or s.count
      count = math.min(count, s.count)
      if d and d.name ~= s.name then return finish(after, false) end
      if not d then t.inv.slots[dst] = { name = s.name, count = 0 }; d = t.inv.slots[dst] end
      local mv = math.min(count, (M.MAXSTACK[s.name] or 64) - d.count)
      d.count = d.count + mv
      s.count = s.count - mv
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      if d.count == 0 then t.inv.slots[dst] = nil end
      return finish(after, mv > 0)
    end
    function T.getFuelLevel() return t.need_fuel and t.fuel or "unlimited" end
    function T.getFuelLimit() return t.need_fuel and t.fuel_limit or "unlimited" end
    function T.refuel(count)
      local after = opHook("refuel")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to combust") end
      local per = FUEL[s.name]
      if not per then return finish(after, false, "Items not combustible") end
      count = math.min(count or s.count, s.count)
      local used = 0
      while used < count and t.fuel + per <= t.fuel_limit do
        t.fuel = t.fuel + per
        used = used + 1
      end
      s.count = s.count - used
      if s.name == "minecraft:lava_bucket" then addItem(t.inv, "minecraft:bucket", used, t.slot) end
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, used > 0)
    end
    -- CC: the inventory is the grid (slots 1-3, 5-7, 9-11); ALL other slots must be
    -- empty; `limit` = max crafting steps (0 = only check); output goes from the
    -- selected slot on. Recipes come from world.recipes (shape normalised to the top left).
    function T.craft(limit)
      local after = opHook("craft")
      if not t.crafty then return finish(after, false, "No crafting table") end
      limit = limit or 64
      for i = 1, 16 do
        if not M.GRID_INDEX[i] and t.inv.slots[i] then return finish(after, false, "No matching recipes") end
      end
      local grid = {}
      for g, i in ipairs(M.GRID) do grid[g] = t.inv.slots[i] and t.inv.slots[i].name or false end
      local r = M.matchRecipe(m.world.recipes or {}, grid)
      if not r then return finish(after, false, "No matching recipes") end
      -- M5: a tool (world.tools: name -> uses, e.g. an ore hammer) stays in its cell and
      -- wears out: it breaks after `uses` crafts (damage is lost when it leaves the turtle)
      local tools = m.world.tools or {}
      local steps = limit
      for g, i in ipairs(M.GRID) do
        local s = t.inv.slots[i]
        if grid[g] then
          if tools[s.name] then steps = math.min(steps, tools[s.name] - (s.damage or 0))
          else steps = math.min(steps, s.count) end
        end
      end
      if limit == 0 then return finish(after, true) end
      for g, i in ipairs(M.GRID) do
        if grid[g] then
          local s = t.inv.slots[i]
          if tools[s.name] then
            s.damage = (s.damage or 0) + steps
            if s.damage >= tools[s.name] then t.inv.slots[i] = nil end
          else
            s.count = s.count - steps
            if s.count == 0 then t.inv.slots[i] = nil end
          end
        end
      end
      local made = addItem(t.inv, r.out, steps * r.n, t.slot)
      if made < steps * r.n then m.world.lost[#m.world.lost + 1] = { r.out, steps * r.n - made } end
      return finish(after, true)
    end
    return T
  end
  m.makeTurtle = makeTurtle

  ------------------------------------------------------------- peripherals
  local SIDES = { front = "forward", back = "back", top = "up", bottom = "down" }
  local ALL_SIDES = { "top", "bottom", "left", "right", "front", "back" }
  local function makePeripheral()
    local P = {}
    local function target(side)
      if m.kind ~= "turtle" then return nil end
      local t = m.turtle_state
      local x, y, z
      if side == "front" or side == "top" or side == "bottom" or side == "back" then
        x, y, z = ahead(SIDES[side])
      elseif side == "left" then
        local f = (t.facing + 3) % 4; x, y, z = t.x + DX[f], t.y, t.z + DZ[f]
      elseif side == "right" then
        local f = (t.facing + 1) % 4; x, y, z = t.x + DX[f], t.y, t.z + DZ[f]
      else return nil end
      return m.world:get(x, y, z), x, y, z
    end
    local function isModem(side) return m.modem_side ~= nil and side == m.modem_side end
    local function turtleOn(side)
      local b, x, y, z = target(side)
      if b or not x then return nil end
      return m.world:turtleAt(x, y, z, m)
    end
    -- the startup file of a floppy in an adjacent drive (sim-only helper for the boot)
    function P._diskStartup()
      for _, sd in ipairs(ALL_SIDES) do
        local b = target(sd)
        local d = b and b.drive and b.drive.disk
        if d and (d.files["startup.lua"] or d.files["startup"]) then return d.files["startup.lua"] or d.files["startup"] end
      end
      return nil
    end
    function P.getType(side)
      if isModem(side) then return "modem" end
      if turtleOn(side) then return "turtle" end
      local b = target(side)
      if b and b.drive then return "drive" end
      if b and b.mek then return (b.mek.procs and M.FACTORY_PTYPE or M.MEK_PTYPE)[b.mek.kind] end
      if b and b.inv then return b.name, "inventory" end
      if b and b.grid then return "me_bridge" end
      return nil
    end
    function P.isPresent(side) return P.getType(side) ~= nil end
    function P.getNames()
      local r = {}
      for _, s in ipairs(ALL_SIDES) do if P.getType(s) then r[#r + 1] = s end end
      return r
    end
    function P.wrap(side)
      if isModem(side) then
        local o = {}
        function o.isWireless() return true end
        function o.isOpen() return false end
        return o
      end
      local tm = turtleOn(side)
      if tm then -- the `computer` peripheral of a turtle next to us
        local o = {}
        function o.turnOn() if not tm.on then m.sim:boot(tm) end end
        function o.isOn() return tm.on == true end
        function o.getID() return tm.id end
        function o.getLabel() return tm.label end
        function o.shutdown() if tm.on then m.sim:kill(tm, false) end end
        function o.reboot() m.sim:reboot(tm) end
        return o
      end
      local bb, bx, by, bz = target(side)
      if bb and bb.grid then return M.makeBridge(m, bb, bx, by, bz) end
      if bb and bb.mek then return M.makeMek(m, bb) end
      if m.no_inventory_peripheral then return nil end
      local b = target(side)
      if not (b and b.inv) then return nil end
      local o = {}
      function o.size() return b.inv.size end
      function o.list()
        if b.furnace then M.furnaceTick(m.world, b, m.sim and m.sim.now or m.clock) end
        local r = {}
        for i, s in pairs(b.inv.slots) do r[i] = { name = s.name, count = s.count } end
        return r
      end
      function o.getItemDetail(i)
        local s = b.inv.slots[i]
        return s and { name = s.name, count = s.count, maxCount = 64 } or nil
      end
      if b.gen then function o.getEnergy() return b.gen.fe end end -- energy_storage (M5 generator)
      return o
    end
    function P.find(ptype, filter)
      local r = {}
      for _, s in ipairs(P.getNames()) do
        if P.getType(s) == ptype then
          local w = P.wrap(s)
          if w and (not filter or filter(s, w)) then r[#r + 1] = w end
        end
      end
      return table.unpack(r)
    end
    function P.call(side, method, ...)
      local w = P.wrap(side)
      if not w then error("No peripheral attached", 2) end
      return w[method](...)
    end
    return P
  end
  m.makePeripheral = makePeripheral

  --------------------------------------------------------------- the boot
  local saved = {}
  local names = { "fs", "turtle", "os", "peripheral", "gps", "settings", "textutils", "sleep" }

  local function makeOs()
    local o = {}
    function o.getComputerID() return m.id end
    function o.getComputerLabel() return "turtle" .. m.id end
    function o.clock() return m.clock end
    function o.epoch() return math.floor(m.clock * 1000) end
    function o.time() return (m.clock / 50) % 24 end
    function o.day() return 1 + math.floor(m.clock / 1200) end
    function o.sleep(s) m.clock = m.clock + (s or 0) end
    function o.shutdown() error({ sim_shutdown = true }, 0) end
    function o.reboot() error({ sim_reboot = true }, 0) end
    function o.pullEvent() error("pullEvent not available in sim", 2) end
    function o.queueEvent() end
    return o
  end

  function m:install()
    for _, n in ipairs(names) do saved[n] = _G[n] end
    _G.fs = makeFs()
    _G.turtle = makeTurtle()
    _G.os = makeOs()
    _G.peripheral = makePeripheral()
    _G.gps = {
      locate = function()
        if not m.gps_enabled then return nil end
        local t = m.turtle_state
        local o = m.gps_origin
        return t.x + o[1], t.y + o[2], t.z + o[3]
      end,
    }
    _G.settings = {
      get = function(k, d) local v = m.settings[k]; if v == nil then return d end; return v end,
      set = function(k, v) m.settings[k] = v end,
      save = function() return true end,
    }
    _G.textutils = {
      serialise = function(v) return require("colony.lib.store").serialise(v) end,
    }
    _G.sleep = function(s) m.clock = m.clock + (s or 0) end
  end

  function m:uninstall()
    for _, n in ipairs(names) do _G[n] = saved[n] end
    for k in pairs(package.loaded) do
      if k:match("^colony") then package.loaded[k] = nil end
    end
  end

  -- run fn as one "boot". Returns ok, err. err == CRASH for an injected crash.
  function m:boot(fn)
    self.boots = self.boots + 1
    self.dead = false
    local realos = os
    for k in pairs(package.loaded) do
      if k:match("^colony") then package.loaded[k] = nil end
    end
    self:install()
    local ok, err = pcall(fn)
    self:uninstall()
    _G.os = realos
    if self.dead and ok then ok, err = false, M.CRASH end -- crashed, but swallowed and never re-hit
    self.dead = false
    return ok, err
  end

  -- true physical state, for test assertions
  function m:truth()
    local t = self.turtle_state
    return { x = t.x, y = t.y, z = t.z, facing = t.facing, fuel = t.fuel }
  end

  return m
end

-- =====================================================================
-- Multi-machine simulator
-- =====================================================================

-- deterministic RNG (LCG, 31 bits) so runs are identical on every platform
local function newRng(seed)
  local s = (seed or 1) % 2147483647
  if s <= 0 then s = s + 2147483646 end
  return function()
    s = (s * 48271) % 2147483647
    return s / 2147483647
  end
end
M.newRng = newRng

-- binary heap of {t, seq, ...}
local function heapPush(h, e)
  h[#h + 1] = e
  local i = #h
  while i > 1 do
    local p = math.floor(i / 2)
    local a, b = h[p], h[i]
    if a.t < b.t or (a.t == b.t and a.seq < b.seq) then break end
    h[p], h[i] = b, a
    i = p
  end
end
local function heapPop(h)
  local n = #h
  if n == 0 then return nil end
  local top = h[1]
  h[1] = h[n]
  h[n] = nil
  n = n - 1
  local i = 1
  while true do
    local l, r, s = 2 * i, 2 * i + 1, i
    local function less(x, y) return h[x].t < h[y].t or (h[x].t == h[y].t and h[x].seq < h[y].seq) end
    if l <= n and less(l, s) then s = l end
    if r <= n and less(r, s) then s = r end
    if s == i then break end
    h[i], h[s] = h[s], h[i]
    i = s
  end
  return top
end

-- small textutils.serialise for the sim (programs should use colony.lib.store)
local function tserialise(v, depth)
  depth = depth or 0
  local t = type(v)
  if t == "string" then return string.format("%q", v)
  elseif t == "number" or t == "boolean" or t == "nil" then return tostring(v)
  elseif t == "table" then
    if depth > 30 then error("too deep", 0) end
    local parts = {}
    for k, x in pairs(v) do
      parts[#parts + 1] = "[" .. tserialise(k, depth + 1) .. "]=" .. tserialise(x, depth + 1)
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  error("Cannot serialize type " .. t, 0)
end

-- wireless modem range at height y (CC: 64, rising linearly to 384 at high altitude)
function M.modemRange(y)
  if y <= 96 then return 64 end
  if y >= 320 then return 384 end
  return 64 + (384 - 64) * (y - 96) / (320 - 96)
end

function M.newSim(opts)
  opts = opts or {}
  local sim = {
    now = 0,
    seq = 0,
    agenda = {},
    machines = {},
    byId = {},
    world = opts.world or M.newWorld(),
    rng = newRng(opts.seed or 1),
    epoch0 = 1700000000000,
    net = {
      loss = opts.loss or 0,           -- probability a rednet message is lost
      dup = opts.dup or 0,             -- probability it is delivered twice
      delay = opts.delay or { 0.05, 0.05 }, -- min/max seconds in flight (random => reordering)
      gps_loss = opts.gps_loss or 0,   -- probability one GPS host reply is lost
      tamper = nil,                    -- function(msg, from, to, protocol) -> msg (tests)
    },
    reboot_delay = opts.reboot_delay or 2,
    stats = { sent = 0, lost = 0, dup = 0, delivered = 0, dropped = 0, out_of_range = 0, crashes = 0, reboots = 0 },
    errors = {},
    trace = opts.trace,
  }

  function sim:at(t, fn, m)
    self.seq = self.seq + 1
    heapPush(self.agenda, { t = t, seq = self.seq, fn = fn, m = m, gen = m and m.gen })
  end

  function sim:posOf(m)
    if m.kind == "turtle" then local t = m.turtle_state; return t.x, t.y, t.z end
    return m.pos[1], m.pos[2], m.pos[3]
  end

  function sim:inRange(a, b)
    local ax, ay, az = self:posOf(a)
    local bx, by, bz = self:posOf(b)
    if a.ender or b.ender then return true end
    local d = math.sqrt((ax - bx) ^ 2 + (ay - by) ^ 2 + (az - bz) ^ 2)
    return d <= math.max(M.modemRange(ay), M.modemRange(by))
  end

  local function addMachine(m)
    m.sim = sim
    m.gen = 0
    m.tok = 0
    m.on = false
    m.queue = {}
    m.auto_reboot = true
    sim.machines[#sim.machines + 1] = m
    sim.byId[m.id] = m
    return m
  end

  function sim:newId()
    local id = 1000
    while self.byId[id] do id = id + 1 end
    return id
  end

  -- opts: id, x,y,z, facing, fuel, modem (default true), no_tool
  function sim:addTurtle(o)
    o.world = self.world
    o.kind = "turtle"
    local m = M.newMachine(o)
    if o.modem ~= false then m.modem_side = "right" end
    self.world.turtles[#self.world.turtles + 1] = m
    addMachine(m)
    if self.on_new_turtle then self.on_new_turtle(m) end -- tests: crash injection on newborns
    return m
  end

  -- a computer (no turtle API) at {x,y,z}; modem on top by default
  function sim:addComputer(o)
    local m = M.newMachine({ world = self.world, id = o.id, kind = "computer", label = o.label })
    m.pos = { o.x or 0, o.y or 64, o.z or 0 }
    if o.modem ~= false then m.modem_side = o.modem_side or "top" end
    m.ender = o.ender
    return addMachine(m)
  end

  -- a stock `gps host` computer: no program of ours runs there
  function sim:addGpsHost(o)
    local m = self:addComputer(o)
    m.gps_host = true
    m.on = true
    return m
  end

  ----------------------------------------------------------- coroutine glue
  function sim:wait(m, dt)
    assert(self.current == m, "sim: blocking call outside the machine's own coroutine")
    coroutine.yield({ "sleep", dt })
    -- CC discards events a filtered pull did not ask for (turtle_response, timer)
    m.queue = {}
  end

  function sim:die(m)
    assert(self.current == m, "sim: die outside the machine's coroutine")
    coroutine.yield({ "crash" })
    error("sim: a crashed machine was resumed", 0)
  end

  -- pull the next event (optionally filtered); non-matching events are discarded
  function sim:pull(m, filter)
    while true do
      local e = table.remove(m.queue, 1)
      if e then
        if filter == nil or e[1] == filter then
          local after = m.opHook("pullEvent")
          if after then m.sim:die(m) end
          return table.unpack(e, 1, e.n or #e)
        end
      else
        coroutine.yield({ "event" })
      end
    end
  end

  function sim:push(m, ev)
    if not m.on or m.gps_host then return false end
    if #m.queue >= 256 then return false end
    m.queue[#m.queue + 1] = ev
    if m.waiting then
      m.waiting = false
      self:schedResume(m, self.now)
    end
    return true
  end

  function sim:schedResume(m, t)
    local tok = m.tok
    self:at(t, function()
      if m.tok == tok and m.on and m.co then self:resume(m) end
    end, m)
  end

  local GLOBALS = { "fs", "turtle", "os", "peripheral", "gps", "settings", "textutils", "sleep", "rednet" }

  function sim:resume(m)
    m.tok = m.tok + 1
    self.current = m
    -- also expose this machine's APIs as real globals while it runs (test closures)
    local saved = {}
    for _, n in ipairs(GLOBALS) do saved[n] = rawget(_G, n); rawset(_G, n, m.env[n]) end
    local ok, req = coroutine.resume(m.co)
    for _, n in ipairs(GLOBALS) do rawset(_G, n, saved[n]) end
    self.current = nil
    if not ok then
      m.error = tostring(req)
      self.errors[#self.errors + 1] = { id = m.id, t = self.now, err = m.error }
      m.co = nil
      m.program_done = true
      return
    end
    if coroutine.status(m.co) == "dead" then
      m.co = nil
      m.program_done = true
      m.result = req
      return
    end
    if type(req) ~= "table" then error("sim: bad yield from machine " .. m.id .. ": " .. tostring(req)) end
    local k = req[1]
    if k == "sleep" then
      self:schedResume(m, self.now + req[2])
    elseif k == "event" then
      if #m.queue > 0 then self:schedResume(m, self.now) else m.waiting = true end
    elseif k == "crash" then
      self.stats.crashes = self.stats.crashes + 1
      self:kill(m, true)
    elseif k == "reboot" then
      self:kill(m, false)
      self:at(self.now + 0.5, function() self:boot(m) end)
    elseif k == "shutdown" then
      self:kill(m, false)
    else
      error("sim: unknown yield " .. tostring(k))
    end
  end

  -- stop a machine (crash/power loss). Disk survives. autoReboot: come back later.
  function sim:kill(m, autoReboot)
    m.kills = m.kills or {}
    m.kills[#m.kills + 1] = { t = self.now, ops = m.ops }
    m.on = false
    m.co = nil
    m.waiting = false
    m.queue = {}
    m.rnet = nil
    m.gen = m.gen + 1
    if autoReboot and m.auto_reboot then
      local gen = m.gen
      self:at(self.now + self.reboot_delay, function()
        if m.gen == gen and not m.on then self:boot(m) end
      end)
    end
  end

  -- crash a machine from outside (e.g. "the coordinator loses power now")
  function sim:crash(m, autoReboot)
    if m.gps_host then
      m.on = false
      if autoReboot ~= false then self:at(self.now + self.reboot_delay, function() m.on = true end) end
      return
    end
    self:kill(m, autoReboot ~= false)
  end

  function sim:reboot(m)
    self:kill(m, false)
    self:at(self.now + 0.5, function() self:boot(m) end)
  end

  ------------------------------------------------------------- per-boot APIs
  local function makeSimOs(m)
    local o = {}
    local timers = 0
    function o.getComputerID() return m.id end
    function o.computerID() return m.id end
    function o.getComputerLabel() return m.label end
    function o.setComputerLabel(l) m.label = l end
    function o.clock() return sim.now - m.boot_time end
    function o.epoch() return math.floor(sim.epoch0 + sim.now * 1000) end
    function o.time() return (sim.now / 50) % 24 end
    function o.day() return 1 + math.floor(sim.now / 1200) end
    function o.version() return "CraftOS 1.9 (sim)" end
    function o.startTimer(s)
      timers = timers + 1
      local id = timers
      sim:at(sim.now + math.max(s or 0, 0.05), function() sim:push(m, { "timer", id, n = 2 }) end, m)
      return id
    end
    function o.cancelTimer() end
    function o.sleep(s)
      local after = m.opHook("sleep")
      if after then sim:die(m) end
      sim:wait(m, math.max(s or 0, 0.05))
    end
    function o.pullEventRaw(filter) return sim:pull(m, filter) end
    function o.pullEvent(filter) return sim:pull(m, filter) end
    function o.queueEvent(...)
      local ev = { ... }
      ev.n = select("#", ...)
      sim:push(m, ev)
    end
    function o.reboot() coroutine.yield({ "reboot" }); error("sim: rebooted machine resumed", 0) end
    function o.shutdown() coroutine.yield({ "shutdown" }); error("sim: shut-down machine resumed", 0) end
    return o
  end

  local function anyOpen(m)
    if not m.rnet then return false end
    for _ in pairs(m.rnet.open) do return true end
    return false
  end

  -- send (to == nil: broadcast). Delivery is decided now (range), arrival later.
  function sim:transmit(from, to, msg, protocol)
    local copy = deepcopy(msg)
    local targets = {}
    if to == nil then
      for _, m in ipairs(self.machines) do if m ~= from then targets[#targets + 1] = m end end
    else
      targets[1] = self.byId[to]
    end
    for _, tm in ipairs(targets) do
      self.stats.sent = self.stats.sent + 1
      if not self:inRange(from, tm) then
        self.stats.out_of_range = self.stats.out_of_range + 1
      elseif self.rng() < self.net.loss then
        self.stats.lost = self.stats.lost + 1
      else
        local n = 1
        if self.rng() < self.net.dup then n = 2; self.stats.dup = self.stats.dup + 1 end
        for _ = 1, n do
          local d = self.net.delay
          local dt = d[1] + (d[2] - d[1]) * self.rng()
          local payload = deepcopy(copy)
          local fromId = from.id
          self:at(self.now + dt, function()
            if not (tm.on and anyOpen(tm)) then self.stats.dropped = self.stats.dropped + 1; return end
            local p = payload
            if self.net.tamper then p = self.net.tamper(p, fromId, tm.id, protocol) end
            if p == nil then return end
            if self:push(tm, { "rednet_message", fromId, p, protocol, n = 4 }) then
              self.stats.delivered = self.stats.delivered + 1
            else
              self.stats.dropped = self.stats.dropped + 1
            end
          end)
        end
      end
    end
  end

  local function makeRednet(m)
    local R = { CHANNEL_BROADCAST = 65535, CHANNEL_REPEAT = 65533 }
    m.rnet = { open = {}, hosts = {} }
    function R.open(side)
      if m.modem_side == nil or side ~= m.modem_side then error("No such modem: " .. tostring(side), 2) end
      m.rnet.open[side] = true
    end
    function R.close(side)
      if side then m.rnet.open[side] = nil else m.rnet.open = {} end
    end
    function R.isOpen(side)
      if side then return m.rnet.open[side] == true end
      return anyOpen(m)
    end
    local function checkMsg(msg)
      local ok, err = pcall(deepcopy, msg)
      if not ok then error(err, 3) end
    end
    function R.send(id, msg, protocol)
      checkMsg(msg)
      local after = m.opHook("rednet.send")
      if not anyOpen(m) then if after then sim:die(m) end; return false end
      if id == m.id then
        sim:push(m, { "rednet_message", m.id, deepcopy(msg), protocol, n = 4 })
      else
        sim:transmit(m, id, msg, protocol)
      end
      if after then sim:die(m) end
      return true
    end
    function R.broadcast(msg, protocol)
      checkMsg(msg)
      local after = m.opHook("rednet.send")
      if anyOpen(m) then sim:transmit(m, nil, msg, protocol) end
      if after then sim:die(m) end
    end
    function R.receive(filter, timeout)
      if type(filter) == "number" and timeout == nil then filter, timeout = nil, filter end
      local timer = timeout and m.env.os.startTimer(timeout)
      while true do
        local e, p1, p2, p3 = sim:pull(m, nil)
        if e == "rednet_message" and (filter == nil or p3 == filter) then return p1, p2, p3
        elseif e == "timer" and p1 == timer then return nil end
      end
    end
    function R.host(protocol, name) m.rnet.hosts[protocol] = name end
    function R.unhost(protocol) m.rnet.hosts[protocol] = nil end
    function R.lookup(protocol, name)
      if not anyOpen(m) then error("No open sides", 2) end
      local found = {}
      for _, o in ipairs(sim.machines) do
        if o.on and o.rnet and anyOpen(o) and o.rnet.hosts[protocol] and sim:inRange(m, o)
            and (name == nil or o.rnet.hosts[protocol] == name) then
          -- request and response may each be lost
          if sim.rng() >= sim.net.loss and sim.rng() >= sim.net.loss then found[#found + 1] = o.id end
        end
      end
      if name then
        sim:wait(m, found[1] and 0.1 or 2)
        return found[1]
      end
      sim:wait(m, 2)
      return table.unpack(found)
    end
    function R.run() error("rednet.run is not needed in the sim", 2) end
    return R
  end

  local function makeGps(m)
    local G = { CHANNEL_GPS = 65534 }
    function G.locate(timeout)
      timeout = timeout or 2
      local after = m.opHook("gps.locate")
      if after then sim:die(m) end
      if not m.modem_side then return nil end
      local n = 0
      for _, h in ipairs(sim.machines) do
        if h.gps_host and h.on and sim:inRange(m, h) then
          if sim.rng() >= sim.net.gps_loss then n = n + 1 end
        end
      end
      if n >= 4 then
        sim:wait(m, 0.1)
        local x, y, z = sim:posOf(m)
        local e = m.gps_error
        if e then return x + e[1], y + e[2], z + e[3] end
        return x, y, z
      end
      sim:wait(m, timeout)
      return nil
    end
    return G
  end

  local function makeEnv(m)
    local env = {}
    for _, k in ipairs({ "assert", "error", "ipairs", "next", "pairs", "pcall", "select", "tonumber",
      "tostring", "type", "xpcall", "setmetatable", "getmetatable", "rawequal", "rawget", "rawset",
      "rawlen", "unpack" }) do
      env[k] = _G[k]
    end
    env.unpack = env.unpack or table.unpack
    env.string, env.table, env.math, env.bit32 = string, table, math, bit32
    env._G = env
    env._VERSION = _VERSION
    env.fs = m.makeFs()
    if m.kind == "turtle" then env.turtle = m.makeTurtle() end
    env.os = makeSimOs(m)
    env.sleep = env.os.sleep
    env.peripheral = m.makePeripheral()
    env.rednet = makeRednet(m)
    env.gps = makeGps(m)
    env.settings = {
      get = function(k, d) local v = m.settings[k]; if v == nil then return d end; return v end,
      set = function(k, v) m.settings[k] = v end,
      unset = function(k) m.settings[k] = nil end,
      save = function() return true end,
    }
    env.textutils = {
      serialise = function(v) return tserialise(v) end,
      unserialise = function(s)
        local fn = load("return " .. s, "unserialise", "t", {})
        if not fn then return nil end
        local ok, r = pcall(fn)
        if ok then return r end
        return nil
      end,
    }
    env.textutils.serialize, env.textutils.unserialize = env.textutils.serialise, env.textutils.unserialise
    local function out(...)
      local parts = {}
      for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
      m.out[#m.out + 1] = string.format("[%.1f] ", sim.now) .. table.concat(parts, " ")
      if #m.out > 300 then table.remove(m.out, 1) end
      if sim.trace then print("  [" .. m.id .. "] " .. table.concat(parts, " ")) end
    end
    env.print, env.write, env.printError = out, out, out
    env.load = function(s, name, mode, e) return load(s, name, mode, e or env) end
    env.loadfile = function(path, mode, e)
      local src = m.files[m.norm(path)]
      if not src then return nil, "File not found" end
      return load(src, "@/" .. m.norm(path), mode or "t", e or env)
    end
    env.dofile = function(path)
      local fn, err = env.loadfile(path)
      if not fn then error(err, 2) end
      return fn()
    end
    env.shell = {
      run = function(path, ...)
        local f, err = env.loadfile(path)
        if not f then out(err); return false end
        f(...)
        return true
      end,
    }
    local loaded = {}
    env.package = { path = "/?.lua;/?/init.lua", loaded = loaded }
    env.require = function(name)
      if loaded[name] ~= nil then return loaded[name] end
      local rel = name:gsub("%.", "/")
      for pat in (env.package.path or ""):gmatch("[^;]+") do
        local p = m.norm((pat:gsub("%?", rel)))
        local src = m.files[p]
        if src then
          local fn, err = load(src, "@/" .. p, "t", env)
          if not fn then error(err, 2) end
          local r = fn(name)
          if r == nil then r = true end
          loaded[name] = r
          return r
        end
      end
      error("module '" .. name .. "' not found", 2)
    end
    m.env = env
    return env
  end

  -- start (or restart) a machine's program. program: function(env) or a path on its disk.
  function sim:boot(m, program)
    if program ~= nil then m.program = program end
    m.boots = m.boots + 1
    m.on = true
    m.program_done = false
    m.error = nil
    m.result = nil
    m.gen = m.gen + 1
    m.boot_time = self.now
    m.queue = {}
    m.waiting = false
    if m.gps_host then return end
    local env = makeEnv(m)
    local prog = m.program or "/colony/startup.lua"
    local fn
    if type(prog) == "function" then
      fn = function() return prog(env) end
    elseif prog == "rom" then
      -- CC's rom/startup.lua: a disk startup (if allowed) runs instead of /startup.lua
      fn = function()
        local src = env.settings.get("shell.allow_disk_startup", true) and env.peripheral._diskStartup()
        if src then
          local f, err = load(src, "@disk/startup.lua", "t", env)
          if not f then error("disk startup: " .. tostring(err), 0) end
          return f()
        end
        if env.fs.exists("/startup.lua") then
          local f, err = env.loadfile("/startup.lua")
          if not f then error("cannot load /startup.lua: " .. tostring(err), 0) end
          return f()
        end
        return "idle (no startup)"
      end
    else
      fn = function()
        local f, err = env.loadfile(prog)
        if not f then error("cannot load " .. prog .. ": " .. tostring(err), 0) end
        return f()
      end
    end
    m.co = coroutine.create(fn)
    self.stats.reboots = self.stats.reboots + 1
    self:schedResume(m, self.now)
  end

  -- run the scheduler. opts.max_time: stop at this sim time. opts["until"]: function(sim)
  -- checked every opts.check_every seconds; stops when it returns true.
  function sim:run(o)
    o = o or {}
    local maxT = o.max_time or math.huge
    local stopFn = o["until"]
    local every = o.check_every or 5
    local nextCheck = self.now + every
    local stopped = false
    while true do
      local e = heapPop(self.agenda)
      if not e then break end
      if e.t > maxT then heapPush(self.agenda, e); self.now = maxT; break end
      if e.t > self.now then self.now = e.t end
      if not (e.m and e.m.gen ~= e.gen) then e.fn() end
      if stopFn and self.now >= nextCheck then
        nextCheck = self.now + every
        if stopFn(self) then stopped = true; break end
      end
    end
    return stopped
  end

  -- copy repo files into a machine's disk. files: list of repo-relative paths.
  function sim:install(m, files, root)
    root = root or "."
    for _, rel in ipairs(files) do
      local f = assert(io.open(root .. "/" .. rel, "rb"))
      local data = f:read("*a")
      f:close()
      m.files[m.norm(rel)] = data
      local dir = m.norm(rel):match("^(.*)/[^/]*$")
      if dir then
        local acc = ""
        for seg in dir:gmatch("[^/]+") do
          acc = (acc == "") and seg or (acc .. "/" .. seg)
          m.dirs[acc] = true
        end
      end
    end
  end

  function sim:writeFile(m, path, data)
    path = m.norm(path)
    m.files[path] = data
    local dir = path:match("^(.*)/[^/]*$")
    if dir then
      local acc = ""
      for seg in dir:gmatch("[^/]+") do
        acc = (acc == "") and seg or (acc .. "/" .. seg)
        m.dirs[acc] = true
      end
    end
  end

  return sim
end

return M
