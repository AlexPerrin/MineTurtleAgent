-- mek.lua: the M5 machine column (docs/M5_DESIGN.md). Mekanism machines and a Generator
-- Galore generator in the cells in front of the fabricator's shaft (dz -1), worked through
-- the fabricator's FRONT from the shaft (dz 0). The fabricator never turns; it reaches
-- the stand cells with column.lua's shaft-first moves.
--
--   dy 4 (y23) metallurgic infuser   placed forward: faces north, its BACK touches the shaft
--   dy 5 (y24) generator             touches both machines (FE goes to every neighbour)
--   dy 6 (y25) enrichment chamber
--
-- A Mekanism machine is driven by its CC peripheral [V dev server 2026-11-23]: the BACK face
-- is switched per action, EXTRA to drop infusion items (coal, redstone), INPUT_OUTPUT to
-- drop inputs and suck outputs. Its state is read back from the machine (getInput,
-- getOutput, getInfuseType), so a crash at any point repeats at most a round: nothing is
-- remembered but a base count, the time of the next round and an idle count (as the
-- furnace route).
local furnace = require("colony.lib.furnace")

local M = {}

M.INFUSER = "mekanism:metallurgic_infuser"
M.CHAMBER = "mekanism:enrichment_chamber"
M.GENERATOR = "generatorgalore:diamond_generator"
M.TYPES = { infuser = "metallurgicInfuser", chamber = "enrichmentChamber" }
M.BLOCKS = { infuser = M.INFUSER, chamber = M.CHAMBER, generator = M.GENERATOR }
M.POWER = { "minecraft:coal", "minecraft:charcoal" }
M.FACE = "BACK"      -- the machine's face that touches the fabricator
M.TICKS = 200        -- per operation, both machines (getTicksRequired) [V]
M.INFUSE_MAX = 1000  -- the infuser's chemical buffer [V]

-- cfg (fabricator.machines): { infuser = {dy}, generator = {dy}, chamber = {dy} } (defaults below)
local DEFAULT = { infuser = { dy = 4 }, generator = { dy = 5 }, chamber = { dy = 6 } }
function M.cells(cfg)
  local r = {}
  for k, d in pairs(DEFAULT) do r[k] = { dy = (cfg and cfg[k] and cfg[k].dy) or d.dy } end
  return r
end

-- Build stages: the chamber needs the infuser's steel and circuits, so it comes second.
M.STAGES = { { "infuser", "generator" }, { "chamber" } }

function M.blueprint(cfg, stage)
  local cells = M.cells(cfg)
  local bp = {}
  for _, k in ipairs(M.STAGES[stage] or {}) do
    bp[#bp + 1] = { key = k, dy = cells[k].dy, block = M.BLOCKS[k] }
  end
  return bp
end

function M.parts(cfg, stage)
  local r = {}
  for _, b in ipairs(M.blueprint(cfg, stage)) do r[#r + 1] = { b.block, 1 } end
  return r
end

local count = furnace.count
local function now() return os.epoch("utc") end

local function frontName()
  local ok, d = turtle.inspect()
  if ok and type(d) == "table" then return d.name end
  return nil
end

local function select(name)
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then turtle.select(i); return true end
  end
  return false
end

-- drop up to n of name forward; returns how many went
local function dropFront(name, n)
  local done = 0
  for i = 1, 16 do
    if done >= n then break end
    local d = turtle.getItemDetail(i)
    if d and d.name == name then
      turtle.select(i)
      local before = turtle.getItemCount(i)
      turtle.drop(math.min(n - done, before))
      done = done + (before - turtle.getItemCount(i))
    end
  end
  turtle.select(1)
  return done
end

-- The build step (job kind "build_machines"). st = {op="build_machines", stage, machines=cfg};
-- st.done[i] marks placed entries. Each machine goes in front of a shaft cell; a cell that
-- holds the block already counts as placed; anything else fails for good (nothing is dug).
function M.buildStep(st, crafter, col)
  local column = require("colony.lib.column")
  local ok, err = col:home()
  if not ok then return nil, err end
  local bp = M.blueprint(st.machines, st.stage)
  if #bp == 0 then return false, "no machine build stage " .. tostring(st.stage) end
  st.done = st.done or {}
  local keep = {}
  for i, b in ipairs(bp) do
    if not st.done[i] then keep[b.block] = (keep[b.block] or 0) + 1 end
  end
  if next(keep) == nil then return true end
  ok, err = column.ensureFuel(crafter)
  if not ok then return nil, err end
  ok, err = crafter:keepOnly(keep)
  if not ok then return nil, err end
  for i, b in ipairs(bp) do
    if not st.done[i] then
      ok, err = col:goTo({ dy = b.dy, dz = 0 })
      if not ok then col:home(); return nil, "to the stand cell of " .. b.block .. ": " .. tostring(err) end
      local front = frontName()
      if front ~= b.block then
        if front ~= nil then
          col:home()
          return false, string.format("the cell for %s (dy %d, in front of the shaft) holds %s", b.block, b.dy, front)
        end
        if not select(b.block) then col:home(); return nil, "no " .. b.block .. " on board" end
        local pok, perr = turtle.place()
        turtle.select(1)
        if not pok then col:home(); return nil, "placing " .. b.block .. ": " .. tostring(perr) end
      end
      st.done[i] = true
      crafter.save()
      if crafter.log then crafter.log:info(string.format("machine build: %s in place (dy %d)", b.block, b.dy)) end
    end
  end
  ok, err = col:home()
  if not ok then return nil, err end
  return true
end

-- ------------------------------------------------------------------ one round
local function call(p, name, ...)
  local ok, a, b = pcall(p[name], ...)
  if not ok then return nil, tostring(a) end
  return a, b
end

local function stackOf(v)
  if type(v) ~= "table" or not v.name or v.name == "minecraft:air" or (v.count or 0) == 0 then return nil, 0 end
  return v.name, v.count
end

-- Feed the generator if it holds less than 2 fuel items. Returns its FE (or nil).
local function feedGenerator(col, gdy, fuel_names, spare)
  local ok, err = col:goTo({ dy = gdy, dz = 0 })
  if not ok then return nil, "to the generator: " .. tostring(err) end
  local fe
  local okp, p = pcall(peripheral.wrap, "front")
  if okp and p then
    if p.getEnergy then fe = call(p, "getEnergy") end
    local have = 0
    if p.list then
      local l = call(p, "list") or {}
      for _, s in pairs(l) do have = have + (s.count or 0) end
    end
    if have < 2 then
      for _, name in ipairs(fuel_names) do
        local n = math.min(spare[name] or 0, 4)
        if n > 0 then
          local moved = dropFront(name, n)
          spare[name] = spare[name] - moved
          if moved > 0 then break end
        end
      end
    end
  end
  return true, fe
end

-- o = { machine, dy, gdy, item, input, n_in, n_out, target, have (at home), chem, amount,
--       infuse (item), per (chem per item), power = {name -> spare count} }
-- Returns r = { collected, dropped, infused, in_n, foreign, fe, progress } or nil, reason.
function M.round(col, o)
  local r = { collected = 0, dropped = 0, infused = 0, in_n = 0 }
  local ok, err
  if o.gdy then
    ok, err = feedGenerator(col, o.gdy, M.POWER, o.power or {})
    if not ok then return nil, err end
    r.fe = err
  end
  ok, err = col:goTo({ dy = o.dy, dz = 0 })
  if not ok then return nil, "to the " .. o.machine .. ": " .. tostring(err) end
  local want = M.TYPES[o.machine]
  local t = peripheral.getType("front")
  if t ~= want then return nil, string.format("no %s in front (found %s)", want, tostring(t)) end
  local p = peripheral.wrap("front")
  -- 1. collect: everything in the output slot comes out (measured)
  local _, e1 = call(p, "setMode", "ITEM", M.FACE, "INPUT_OUTPUT")
  if e1 then return nil, "setMode: " .. e1 end
  local before = count(o.item)
  for _ = 1, 16 do
    turtle.select(1)
    if not turtle.suck() then break end
  end
  r.collected = count(o.item) - before
  -- 2. the machine's state
  local in_name, in_n = stackOf(call(p, "getInput"))
  r.progress = call(p, "getRecipeProgress")
  if in_name and in_name ~= o.input then r.foreign = in_name; return r end
  r.in_n = in_n
  local got = o.have + r.collected
  local crafts_left = math.ceil(math.max(0, o.target - got) / o.n_out) -- crafts still needed in total
  local crafts_in = math.floor(in_n / o.n_in)
  local to_load = math.max(0, crafts_left - crafts_in)
  -- 3. infusion for everything in the machine and everything we load now
  if o.chem then
    local ct = call(p, "getInfuseType")
    local stored = 0
    if type(ct) == "table" and ct.name == o.chem then stored = ct.amount or 0
    elseif type(ct) == "table" and (ct.amount or 0) > 0 and ct.name ~= "mekanism:empty" then
      if in_n > 0 then r.foreign = ct.name; return r end -- let it finish what it holds
      call(p, "dumpInfuseType")
    end
    local crafts_chem = math.min(crafts_in + to_load, math.floor(M.INFUSE_MAX / o.amount))
    local need = crafts_chem * o.amount - stored
    if need > 0 then
      local items = math.min(math.ceil(need / o.per), math.floor((M.INFUSE_MAX - stored) / o.per))
      if items > 0 then
        call(p, "setMode", "ITEM", M.FACE, "EXTRA")
        r.infused = dropFront(o.infuse, items)
        call(p, "setMode", "ITEM", M.FACE, "INPUT_OUTPUT")
      end
    end
    -- never load more inputs than the infusion covers
    ct = call(p, "getInfuseType")
    stored = (type(ct) == "table" and ct.name == o.chem) and (ct.amount or 0) or stored
    to_load = math.max(0, math.min(to_load, math.floor(stored / o.amount) - crafts_in))
  end
  -- 4. inputs
  local room = 64 - in_n
  local n = math.min(to_load * o.n_in, room)
  if n > 0 then r.dropped = dropFront(o.input, n) end
  r.in_n = in_n + r.dropped
  return r
end

-- ------------------------------------------------------------------ the step
-- st = {op="mek", machine, item, n, input, n_in, n_out, chem, amount, infuse, per, power}
-- (planned by craft.lua). Returns true | false, reason | nil, reason (call again later).
function M.step(st, crafter, col, cfg)
  if not col then return false, "no column (fabricator.grid) for the machines" end
  local column = require("colony.lib.column")
  local ok, err = col:home()
  if not ok then return nil, err end
  local h, e1 = crafter:have(st.item)
  if not h then return nil, e1 end
  if not st.base then st.base = h; crafter.save() end
  local target = st.base + st.n
  if h >= target then return true end
  if st.next_at and now() < st.next_at then return nil, "the " .. st.machine .. " is working on " .. st.item end
  -- carry what this round may need: inputs, infusion items, a little generator fuel
  local keep = {}
  local function add(name, c) if name and c > 0 then keep[name] = (keep[name] or 0) + c end end
  local crafts = math.ceil((target - h) / st.n_out)
  add(st.input, math.min(crafter:have(st.input) or 0, crafts * st.n_in, 64))
  if st.chem then
    add(st.infuse, math.min(crafter:have(st.infuse) or 0, math.ceil(crafts * st.amount / st.per), 64))
  end
  local power = {}
  if st.power then
    local hp = crafter:have(st.power) or 0
    local extra = math.min(math.max(0, hp - (keep[st.power] or 0)), 4)
    power[st.power] = extra
    add(st.power, extra)
  end
  ok, err = column.ensureFuel(crafter)
  if not ok then return nil, err end
  ok, err = crafter:keepOnly(keep)
  if not ok then return nil, err end
  local cells = M.cells(cfg)
  local r, why = M.round(col, {
    machine = st.machine, dy = cells[st.machine].dy, gdy = cells.generator.dy,
    item = st.item, input = st.input, n_in = st.n_in, n_out = st.n_out, target = target, have = h,
    chem = st.chem, amount = st.amount, infuse = st.infuse, per = st.per, power = power,
  })
  local hok, herr = col:home()
  if not r then return nil, why end
  if not hok then return nil, herr end
  if crafter.log and r.fe then crafter.log:info(string.format("generator: %s FE", tostring(r.fe))) end
  if h + r.collected >= target then return true end
  if r.foreign then
    st.idle = (st.idle or 0) + 1
    if st.idle >= 12 then return false, "the " .. st.machine .. " is stuck with " .. r.foreign end
  elseif r.collected == 0 and r.dropped == 0 and r.infused == 0 then
    if r.in_n == 0 then
      return false, string.format("missing %s (or infusion) for %d more %s", st.input, target - h, st.item)
    end
    st.idle = (st.idle or 0) + 1
    if st.idle >= 6 then return false, "the " .. st.machine .. " is not working on " .. st.input .. " (no power?)" end
  else
    st.idle = 0
  end
  local secs = math.min(math.max(r.in_n, 1), 6) * M.TICKS / 20 + 2
  st.next_at = now() + math.floor(secs * 1000)
  crafter.save()
  return nil, "the " .. st.machine .. " is working on " .. st.item
end

return M
