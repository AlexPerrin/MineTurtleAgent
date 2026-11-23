-- column.lua: the fabricator's moves in its own vertical plane (M4). The fabricator
-- never turns (it always faces its buffer chest, "north" below), so every cell it
-- uses is given as (dy, dz) from its home H: dy up, dz = +1 behind it (back), -1 in
-- front (forward). Cells it may stand in:
--   dz =  0: H and the column above it (dy 0 .. max_dy)        "the shaft"
--   dz = -1: the furnace route cells (B dy 1, E dy 3)
--   dz = +1: the grid column behind the shaft (stand cells of the M4 grid build)
-- Every move goes shaft-first: off the side cell into the shaft, up/down the shaft,
-- then out to the side. So a path never crosses the grid column's blocks.
--
-- Position after a crash: GPS (the fabricator has a wireless modem and never turns, so
-- the facing is fixed). `state.away` is set before leaving home, like the furnace
-- route, and `state.home_pos` (H, by GPS at home) is learned once.
--
-- The M4 grid column (docs/M4_DESIGN.md), placed downwards from stand cells behind the shaft:
--   dy -1 fuel chest (from S' = dy 0), dy 1 interface, dy 2 colony ME bridge,
--   dy 3 ME chest (+ one cell), dy 4 crystal resonance generator (placed facing up: its
--   back, the only side it connects on, touches the ME chest)
-- Not a drive: a turtle-placed drive always faces up and a drive does not connect on its
-- front, so nothing above it joins the grid [V dev server 2026-11-23]. The ME chest
-- connects on every side.
-- R = (dy 2, dz 0): the colony bridge is behind it; it moves items into and out of
-- the fabricator there ("@north" as seen from the bridge).
local furnace = require("colony.lib.furnace")

local M = {}
local C = {}
C.__index = C

M.CHEST = "minecraft:chest"
M.INTERFACE = "ae2:interface"
M.BRIDGE = "advancedperipherals:me_bridge"
M.MECHEST = "ae2:chest"
M.CELL = "ae2:item_storage_cell_4k"
M.GEN = "ae2:crystal_resonance_generator"
M.COAL = "minecraft:coal"
M.R = { dy = 2, dz = 0 }

-- the build, bottom up: target cell (dy, dz) placed from the cell above it
function M.blueprint(g)
  g = g or {}
  return {
    { dy = -1, dz = 1, block = M.CHEST, fill = M.COAL, fill_n = g.fuel_coal or 32 },
    { dy = 1, dz = 1, block = M.INTERFACE },
    { dy = 2, dz = 1, block = M.BRIDGE },
    -- the ME chest's cell slot is not listed by its inventory: the fill is measured on board
    { dy = 3, dz = 1, block = M.MECHEST, fill = g.cell or M.CELL, fill_n = 1, fill_board = true },
    { dy = 4, dz = 1, block = M.GEN },
  }
end

-- what a build job crafts first: { {item, n}, ... }
function M.parts(g)
  local need = {}
  local order = {}
  for _, b in ipairs(M.blueprint(g)) do
    for _, it in ipairs({ { b.block, 1 }, b.fill and { b.fill, b.fill_n } or nil }) do
      if not need[it[1]] then order[#order + 1] = it[1] end
      need[it[1]] = (need[it[1]] or 0) + it[2]
    end
  end
  local r = {}
  for _, name in ipairs(order) do r[#r + 1] = { name, need[name] } end
  return r
end

-- opts: state, save, log, home_block, max_dy (default 6), locate (fn -> x,y,z; default gps.locate)
function M.new(opts)
  local self = setmetatable({}, C)
  self.s = opts.state
  self.save = opts.save or function() end
  self.log = opts.log
  self.home_block = opts.home_block or "advancedperipherals:me_bridge"
  self.max_dy = opts.max_dy or 6
  self.locate = opts.locate or function()
    for _ = 1, 3 do
      local x, y, z = gps.locate(2)
      if x then return math.floor(x + 0.5), math.floor(y + 0.5), math.floor(z + 0.5) end
    end
    return nil
  end
  return self
end

local function blockName(dir)
  local f = dir == "up" and turtle.inspectUp or dir == "down" and turtle.inspectDown or turtle.inspect
  local ok, info = f()
  return ok and type(info) == "table" and info.name or nil
end
M.blockName = blockName

function C:atHome()
  -- M4: the colony's own ME bridge is below the drive's stand cell, so a bridge below is
  -- not enough: home also has the buffer chest in front (every other cell has air there)
  if not turtle.detect() then return false end
  if blockName("down") == self.home_block then return true end
  return peripheral.getType("bottom") == "me_bridge"
end

function C:setAway(v)
  if (self.s.away or false) ~= v then
    self.s.away = v or nil
    self.save()
  end
end

-- where am I, as (dy, dz) from H? Needs H learned (at home) and a GPS fix.
function C:where()
  if self:atHome() then
    if not self.s.home_pos then
      local x, y, z = self.locate()
      if x then self.s.home_pos = { x = x, y = y, z = z }; self.save() end
    end
    return { dy = 0, dz = 0 }
  end
  local h = self.s.home_pos
  if not h then return nil, "home position unknown (never located at home)" end
  local x, y, z = self.locate()
  if not x then return nil, "no GPS fix" end
  if x ~= h.x then return nil, string.format("off the fabricator plane (x %d, home x %d)", x, h.x) end
  -- facing north: behind = +z
  local p = { dy = y - h.y, dz = z - h.z }
  if p.dz < -1 or p.dz > 1 or p.dy < -1 or p.dy > self.max_dy then
    return nil, string.format("outside the fabricator's cells (dy %d, dz %d)", p.dy, p.dz)
  end
  return p
end

local MOVES = { up = "up", down = "down", forward = "forward", back = "back" }
function C:move(dir)
  for _ = 1, 6 do
    if turtle[MOVES[dir]]() then return true end
    local f = turtle.getFuelLevel()
    if f ~= "unlimited" and f <= 0 then return false, "the fabricator is out of fuel" end
    os.sleep(1)
  end
  return false, "the way " .. dir .. " is blocked"
end

-- from p to q (both {dy, dz}); p is updated as we go. true | false, reason
function C:walk(p, q)
  local function step(dir)
    local ok, err = self:move(dir)
    if not ok then return false, err end
    if dir == "up" then p.dy = p.dy + 1 elseif dir == "down" then p.dy = p.dy - 1
    elseif dir == "forward" then p.dz = p.dz - 1 else p.dz = p.dz + 1 end
    return true
  end
  if p.dy == q.dy and p.dz == q.dz then return true end
  if p.dz ~= 0 then
    local ok, err = step(p.dz > 0 and "forward" or "back")
    if not ok then return false, err end
  end
  while p.dy ~= q.dy do
    local ok, err = step(q.dy > p.dy and "up" or "down")
    if not ok then return false, err end
  end
  if q.dz ~= 0 then
    local ok, err = step(q.dz > 0 and "back" or "forward")
    if not ok then return false, err end
  end
  return true
end

-- go to q = {dy, dz}. true | false, reason
function C:goTo(q)
  local p, err = self:where()
  if not p then return false, err end
  if p.dy == q.dy and p.dz == q.dz then return true end
  if p.dy == 0 and p.dz == 0 then
    if not self.s.home_pos then return false, "home position unknown (no GPS fix at home)" end
    self:setAway(true)
  end
  local ok, e2 = self:walk(p, q)
  if not ok then return false, e2 end
  return true
end

-- back to H from anywhere in the plane. true | false, reason
function C:home()
  if self:atHome() then
    self:setAway(false)
    return true
  end
  if not self.s.away then return false, "not at home (no ME bridge below) and not away on a route" end
  local p, err = self:where()
  if not p then return false, err end
  local ok, e2 = self:walk(p, { dy = 0, dz = 0 })
  if not ok then return false, "on the way home: " .. tostring(e2) end
  if not self:atHome() then return false, "walked home by GPS but there is no ME bridge below" end
  self:setAway(false)
  return true
end

local count = furnace.count

local function select(name)
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then turtle.select(i); return true end
  end
  return false
end

local function listCount(side, name)
  local ok, l = pcall(peripheral.call, side, "list")
  if not ok or type(l) ~= "table" then return nil end
  local n = 0
  for _, s in pairs(l) do if s.name == name then n = n + s.count end end
  return n
end

-- drop up to n of name downwards; returns how many went
local function dropDown(name, n)
  local done = 0
  for i = 1, 16 do
    if done >= n then break end
    local d = turtle.getItemDetail(i)
    if d and d.name == name then
      turtle.select(i)
      local before = turtle.getItemCount(i)
      turtle.dropDown(math.min(n - done, before))
      done = done + (before - turtle.getItemCount(i))
    end
  end
  turtle.select(1)
  return done
end

-- Fuel for column trips: top up from coal fetched for the purpose (never the job's parts).
-- At home only. true | nil, reason
function M.ensureFuel(crafter, min)
  min = min or 200
  local f = turtle.getFuelLevel()
  if f == "unlimited" or f >= min then return true end
  if not crafter.me then return nil, "the fabricator is low on fuel (" .. f .. ") and has no ME for coal" end
  local before = count(M.COAL)
  local moved = crafter.me:export(M.COAL, 16)
  local got = count(M.COAL) - before
  if got > 0 then
    crafter.report({ dir = "out", item = M.COAL, n = got, route = "fabricator fuel", why = "fuel for the fabricator's own moves" })
    for i = 1, 16 do
      local d = turtle.getItemDetail(i)
      if got > 0 and d and d.name == M.COAL then
        turtle.select(i)
        local k = math.min(got, d.count)
        turtle.refuel(k)
        got = got - k
      end
    end
    turtle.select(1)
  end
  f = turtle.getFuelLevel()
  if f < 40 then return nil, "the fabricator is low on fuel (" .. f .. "): no coal from the ME (" .. tostring(moved) .. ")" end
  return true
end

-- The build step (job kind "build_grid"). st: the persisted plan step ({op="build", grid=cfg});
-- st.done[i] marks finished blueprint entries. Idempotent: a target cell that already holds
-- the block is taken as placed; fills are measured in the block. Returns true | false, reason
-- (for good) | nil, reason (again later).
function M.buildStep(st, crafter, col)
  local ok, err = col:home()
  if not ok then return nil, err end
  local bp = M.blueprint(st.grid)
  st.done = st.done or {}
  local keep = {}
  for i, b in ipairs(bp) do
    if not st.done[i] then
      keep[b.block] = (keep[b.block] or 0) + 1
      if b.fill then keep[b.fill] = (keep[b.fill] or 0) + b.fill_n end
    end
  end
  if next(keep) == nil then return true end
  ok, err = M.ensureFuel(crafter)
  if not ok then return nil, err end
  ok, err = crafter:keepOnly(keep)
  if not ok then return nil, err end
  for i, b in ipairs(bp) do
    if not st.done[i] then
      ok, err = col:goTo({ dy = b.dy + 1, dz = b.dz })
      if not ok then col:home(); return nil, "to the stand cell of " .. b.block .. ": " .. tostring(err) end
      local below = blockName("down")
      if below ~= b.block then
        if below ~= nil then
          col:home()
          return false, string.format("the cell for %s (dy %d, dz %d) holds %s", b.block, b.dy, b.dz, below)
        end
        if not select(b.block) then col:home(); return nil, "no " .. b.block .. " on board" end
        local pok, perr = turtle.placeDown()
        turtle.select(1)
        if not pok then col:home(); return nil, "placing " .. b.block .. ": " .. tostring(perr) end
      end
      if b.fill and b.fill_board then
        -- all of it was fetched for this block: done when none is left on board
        if count(b.fill) > 0 then dropDown(b.fill, b.fill_n) end
        if count(b.fill) > 0 then
          col:home()
          return nil, string.format("the %s did not take the %s", b.block, b.fill)
        end
      elseif b.fill then
        local have = listCount("bottom", b.fill)
        if not have then col:home(); return nil, "cannot read the " .. b.block end
        if have < b.fill_n then
          local moved = dropDown(b.fill, b.fill_n - have)
          have = listCount("bottom", b.fill) or have
          if have < b.fill_n and moved == 0 then
            col:home()
            return nil, string.format("could not put %s into the %s (%d/%d)", b.fill, b.block, have, b.fill_n)
          end
        end
      end
      st.done[i] = true
      crafter.save()
      if crafter.log then crafter.log:info(string.format("grid build: %s in place", b.block)) end
    end
  end
  ok, err = col:home()
  if not ok then return nil, err end
  return true
end

-- The deliver step (job kind "request"): put st.n of st.item into the colony grid
-- through the bridge behind R. Measured on the turtle at home (buffer emptied first):
-- st.base = on board before the first trip; delivered = st.base - on board now.
function M.deliverStep(st, crafter, col)
  local ok, err = col:home()
  if not ok then return nil, err end
  ok, err = crafter:unpark()
  if not ok then return nil, err end
  if not st.base then st.base = count(st.item); crafter.save() end
  local delivered = st.base - count(st.item)
  st.delivered = delivered
  if delivered >= st.n then return true end
  if count(st.item) == 0 then return false, string.format("only %d of %d x %s to deliver", delivered, st.n, st.item) end
  if (st.empty or 0) >= 5 then
    return false, string.format("the colony grid took nothing %d times (offline or full?)", st.empty)
  end
  ok, err = M.ensureFuel(crafter)
  if not ok then return nil, err end
  ok, err = col:goTo(M.R)
  if not ok then col:home(); return nil, "to the colony bridge: " .. tostring(err) end
  local moved = 0
  if peripheral.getType("back") == "me_bridge" then
    local cok, m = pcall(peripheral.call, "back", "importItem", "@north", { name = st.item, count = st.n - delivered })
    if cok and type(m) == "number" then moved = m end
  end
  ok, err = col:home()
  if not ok then return nil, err end
  st.delivered = st.base - count(st.item)
  crafter.save()
  if st.delivered >= st.n then return true end
  if moved == 0 then
    st.empty = (st.empty or 0) + 1
    crafter.save()
    return nil, "the colony grid took nothing (offline or full?)"
  end
  return nil, "progress"
end

-- M4d: the colony grid as a craft() source. Its bridge is only reachable from R, so
-- every live call is a short trip (home -> R -> home); planning uses a snapshot taken in
-- one trip (refresh). Same shape as colony/lib/mebridge for stock/export.
local Src = {}
Src.__index = Src

function M.colonySource(col, crafter)
  return setmetatable({ col = col, crafter = crafter }, Src)
end

-- run fn(bridge peripheral call) at R; back home after. results | nil, reason
function Src:trip(fn)
  local ok, err = self.col:home()
  if not ok then return nil, err end
  if self.crafter then
    ok, err = M.ensureFuel(self.crafter)
    if not ok then return nil, err end
  end
  ok, err = self.col:goTo(M.R)
  if not ok then self.col:home(); return nil, "to the colony bridge: " .. tostring(err) end
  local res
  if peripheral.getType("back") ~= "me_bridge" then
    res = { nil, "no colony ME bridge behind R" }
  else
    res = table.pack(pcall(fn, function(method, ...) return peripheral.call("back", method, ...) end))
    if res[1] then res = { table.unpack(res, 2, res.n) } else res = { nil, "colony bridge error: " .. tostring(res[2]) } end
  end
  ok, err = self.col:home()
  if not ok then return nil, err end
  return table.unpack(res)
end

-- one trip: name -> count of everything in the colony grid (offline = empty)
function Src:refresh()
  local items, err = self:trip(function(call)
    if call("isOnline") ~= true then return {} end
    local r = {}
    for _, it in ipairs(call("getItems") or {}) do r[it.name] = (r[it.name] or 0) + (it.count or 0) end
    return r
  end)
  self.snap = items
  return items ~= nil, err
end

function Src:online() return true end

-- count, craftable(false): the snapshot while planning, else a trip
function Src:stock(name)
  if self.snap then return self.snap[name] or 0, false end
  local n, err = self:trip(function(call)
    local r = call("getItem", { name = name })
    return type(r) == "table" and math.floor(tonumber(r.count) or 0) or 0
  end)
  if n == nil then return nil, err end
  return n, false
end

-- move up to n out of the colony grid into the fabricator (at R); moved | nil, reason
function Src:export(name, n)
  return self:trip(function(call)
    local m = call("exportItem", "@north", { name = name, count = n })
    return type(m) == "number" and math.floor(m) or 0
  end)
end

return M
