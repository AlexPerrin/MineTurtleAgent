-- nav.lua: dead-reckoning movement that survives being killed at any instant.
--
-- Position is persisted with a write-ahead "intent": before a move we save what
-- we are about to do (target cell and the fuel level), then do it, then save
-- the result. After a crash, reconcile() reads the fuel level: a successful
-- move costs exactly 1 fuel, so fuel == intent.fuel - 1 means "it happened".
-- A crash in the middle of a turn leaves the facing unknown (one of two
-- candidates); calibrate() recovers it by probing the four neighbours and
-- matching them against what we know about the surroundings, and, when GPS is
-- available, by one test step into a neighbour that is allowed whatever the
-- facing is.
--
-- Every step goes through the region gate and refuses liquids. Functions return
-- (ok, reason); nothing here ever loops forever.
local region = require("colony.lib.region")

local M = {}
local Nav = {}
Nav.__index = Nav

local DX = { [0] = 0, 1, 0, -1 }
local DZ = { [0] = -1, 0, 1, 0 }
M.DX, M.DZ = DX, DZ

function M.new(ctx)
  return setmetatable({ ctx = ctx, s = ctx.state, steps = 0 }, Nav)
end

local function fuelLevel()
  local f = turtle.getFuelLevel()
  if f == "unlimited" then return nil end
  return f
end

local function targetCell(p, dir)
  if dir == "up" then return p.x, p.y + 1, p.z end
  if dir == "down" then return p.x, p.y - 1, p.z end
  return p.x + DX[p.f], p.y, p.z + DZ[p.f]
end

local INSPECT = { up = "inspectUp", down = "inspectDown", forward = "inspect" }
local DETECT = { up = "detectUp", down = "detectDown", forward = "detect" }
local MOVE = { up = "up", down = "down", forward = "forward" }
local DIG = { up = "digUp", down = "digDown", forward = "dig" }

function Nav:pos() return self.s.pos end

local function remember(self, x, y, z)
  local v = self.s.visited
  if not v then v = {}; self.s.visited = v end
  v[#v + 1] = { x, y, z }
  if #v > 24 then table.remove(v, 1) end
end

-- One block, no digging. Persists intent before and the result after.
function Nav:step(dir)
  local p = self.s.pos
  if dir == "forward" and p.f == nil then return false, "facing unknown" end
  local x, y, z = targetCell(p, dir)
  if not self.ctx.region:canEnter(x, y, z) then return false, "outside allowed area" end
  local okI, info = turtle[INSPECT[dir]]()
  if okI and region.isLiquid(info.name) then return false, "liquid ahead" end
  local fl = fuelLevel()
  if fl and fl <= 0 then return false, "out of fuel" end
  self.s.intent = { kind = "move", to = { x = x, y = y, z = z }, fuel = fl }
  self.ctx.save()
  local ok, err = turtle[MOVE[dir]]()
  if ok then
    p.x, p.y, p.z = x, y, z
    remember(self, x, y, z)
  end
  self.s.intent = nil
  self.ctx.save()
  self.steps = self.steps + 1
  return ok, err
end

function Nav:turnTo(f)
  local p = self.s.pos
  if p.f == nil then return false, "facing unknown" end
  while p.f ~= f do
    local right = ((f - p.f) % 4) ~= 3
    local nextf = right and (p.f + 1) % 4 or (p.f + 3) % 4
    self.s.intent = { kind = "turn", from = p.f, to = nextf }
    self.ctx.save()
    local ok = (right and turtle.turnRight or turtle.turnLeft)()
    if not ok then
      self.s.intent = nil
      self.ctx.save()
      return false, "turn failed"
    end
    p.f = nextf
    self.s.intent = nil
    self.ctx.save()
  end
  return true
end

-- Dig the block in `dir` if the region allows it and it is not protected.
-- Returns true if the cell is clear afterwards.
function Nav:digDir(dir)
  local p = self.s.pos
  if dir == "forward" and p.f == nil then return false, "facing unknown" end
  local x, y, z = targetCell(p, dir)
  local reg = self.ctx.region
  if not reg:canDig(x, y, z) then
    -- M3d passages: only fallen gravel/sand may be cleared there
    if not reg.canClear then return false, "digging not allowed here" end
    local okI, infoI = turtle[INSPECT[dir]]()
    if not okI then return true end
    if not reg:canClear(x, y, z, infoI.name) then return false, "digging not allowed here (" .. tostring(infoI.name) .. ")" end
  end
  local ok, info = turtle[INSPECT[dir]]()
  if not ok then return true end -- already air
  if region.isLiquid(info.name) then return false, "liquid" end
  if self.ctx.region:isProtectedName(info.name) then return false, "protected block " .. info.name end
  for _ = 1, 10 do -- falling blocks (gravel/sand) refill the hole
    -- written BEFORE the dig: the dig log is a superset of what was dug
    if self.ctx.onDig then self.ctx.onDig(x, y, z, info.name) end
    local dok, derr = turtle[DIG[dir]]()
    if not dok then return false, derr end
    if not turtle[DETECT[dir]]() then return true end
  end
  return false, "block keeps refilling"
end

-- One block with digging allowed (inside the dig region) and a few retries for mobs.
function Nav:advance(dir, dig)
  local ok, err
  for attempt = 1, 6 do
    ok, err = self:step(dir)
    if ok then return true end
    if err == "outside allowed area" or err == "liquid ahead" or err == "out of fuel"
        or err == "facing unknown" then
      return false, err
    end
    if dig then
      local dok, derr = self:digDir(dir)
      if not dok then return false, derr end
    else
      os.sleep(0.5)
    end
  end
  return false, err or "blocked"
end

local function axisFacing(axis, from, to)
  if axis == "x" then return to > from and 1 or 3 end
  return to > from and 2 or 0
end

function Nav:moveAxis(axis, target, dig)
  local p = self.s.pos
  while p[axis] ~= target do
    local ok, err
    if axis == "y" then
      ok, err = self:advance(target > p.y and "up" or "down", dig)
    else
      ok, err = self:turnTo(axisFacing(axis, p[axis], target))
      if ok then ok, err = self:advance("forward", dig) end
    end
    if not ok then return false, err end
  end
  return true
end

-- Move to (x,y,z), axis by axis in the given order, e.g. "yxz". Tries each
-- order in `orders` until one reaches the target.
function Nav:moveTo(x, y, z, opts)
  opts = opts or {}
  local orders = opts.orders or { "yxz", "yzx" }
  local target = { x = x, y = y, z = z }
  local lastErr = "no path"
  for _, order in ipairs(orders) do
    local failed = false
    for i = 1, 3 do
      local axis = order:sub(i, i)
      local ok, err = self:moveAxis(axis, target[axis], opts.dig)
      if not ok then failed, lastErr = true, err; break end
    end
    if not failed then return true end
    if lastErr == "out of fuel" or lastErr == "facing unknown" then break end
  end
  return false, lastErr
end

-- Possible-facing sets: p.fs lists the facings the turtle may have when p.f is
-- unknown (nil = any of the four). A crash during a turn leaves exactly two
-- candidates (before/after), which is usually enough to settle the facing.
local function rot(set)
  local r = {}
  for _, f in ipairs(set) do r[#r + 1] = (f + 1) % 4 end
  return r
end

local function union(a, b)
  local seen, r = {}, {}
  for _, l in ipairs({ a, b }) do
    for _, f in ipairs(l) do
      if not seen[f] then seen[f] = true; r[#r + 1] = f end
    end
  end
  table.sort(r)
  return r
end

local function contains(set, f)
  for _, x in ipairs(set) do if x == f then return true end end
  return false
end

-- Called once per boot, before anything else moves.
-- Returns "ok", "need_calibration", "need_gps" (moved to an unknown neighbour
-- during a facing probe) or "lost", reason.
function Nav:reconcile()
  local s = self.s
  local it = s.intent
  if not it then return "ok" end
  local p = s.pos
  if it.kind == "move" then
    local fl = fuelLevel()
    if it.fuel and fl then
      if fl == it.fuel - 1 then
        p.x, p.y, p.z = it.to.x, it.to.y, it.to.z
        remember(self, p.x, p.y, p.z)
      elseif fl ~= it.fuel then
        s.intent = nil
        self.ctx.save()
        return "lost", "fuel changed unexpectedly during a move"
      end
      s.intent = nil
      self.ctx.save()
      return "ok"
    end
    s.intent = nil
    self.ctx.save()
    return "lost", "cannot tell whether the last move happened (no fuel counter)"
  elseif it.kind == "turn" then
    p.f = nil
    p.fs = { it.from, it.to }
    s.intent = nil
    self.ctx.save()
    return "need_calibration"
  elseif it.kind == "spin" then
    p.f = nil
    p.fs = union(it.fs, rot(it.fs))
    s.intent = nil
    self.ctx.save()
    return "need_calibration"
  elseif it.kind == "probe" then
    local fl = fuelLevel()
    p.f = nil
    s.intent = nil
    if it.fuel and fl and fl == it.fuel then
      p.fs = it.fs -- the probe move did not happen
      self.ctx.save()
      return "need_calibration"
    end
    p.fs = nil
    self.ctx.save()
    return "need_gps", "crashed during a facing probe"
  end
  s.intent = nil
  self.ctx.save()
  return "ok"
end

-- One right turn while the facing is unknown; the candidate set turns with it.
function Nav:spinRight()
  local p = self.s.pos
  local fs = p.fs or { 0, 1, 2, 3 }
  self.s.intent = { kind = "spin", fs = fs }
  self.ctx.save()
  local ok = turtle.turnRight()
  if ok then p.fs = rot(fs) end
  self.s.intent = nil
  self.ctx.save()
  return ok
end

-- Learn the facing again. knownAir(x,y,z) -> true (known air), false (known solid),
-- or nil (unknown). Probes four directions and keeps the candidate facings that
-- are consistent with what is known. If that leaves more than one and `locate`
-- (a GPS fix function) is given, it steps forward into a free neighbour that is
-- an allowed cell under EVERY remaining candidate and reads the direction from
-- the GPS delta. The turtle then stays in that (allowed) cell.
function Nav:calibrate(knownAir, locate)
  local p = self.s.pos
  if p.f ~= nil then return true end
  local fs = p.fs or { 0, 1, 2, 3 }
  if #fs == 1 then
    p.f, p.fs = fs[1], nil
    self.ctx.save()
    return true
  end
  -- Observe one direction at a time (k right turns from the start) and stop as
  -- soon as only one candidate fits: often a single inspect settles it.
  local obs = {} -- k -> "solid" | "free" | "liquid"
  local names = {} -- k -> block name when solid
  local survivors, informative
  local turned = 0
  for k = 0, 3 do
    if k > 0 then
      if not self:spinRight() then return false, "turn failed" end
      turned = k
    end
    local ok, info = turtle.inspect()
    if not ok then obs[k] = "free"
    elseif region.isLiquid(info.name) then obs[k] = "liquid"
    else obs[k] = "solid"; names[k] = info.name end
    survivors, informative = {}, {}
    for _, h in ipairs(fs) do
      local fits, n = true, 0
      for j = 0, k do
        local f = (h + j) % 4
        local known = knownAir(p.x + DX[f], p.y, p.z + DZ[f])
        if known ~= nil then
          if (known == false) ~= (obs[j] == "solid") then fits = false; break end
          n = n + 1
        end
      end
      if fits then survivors[#survivors + 1] = h; informative[h] = n end
    end
    if #survivors == 0 then return false, "facing ambiguous (no candidate fits)" end
    if #survivors == 1 and (informative[survivors[1]] > 0 or #fs < 4) then
      p.f, p.fs = (survivors[1] + turned) % 4, nil
      self.ctx.save()
      return true
    end
  end
  if not locate then return false, "facing ambiguous (" .. #survivors .. " candidates)" end

  -- p.fs currently describes the facing after `turned` spins; narrow it to the
  -- survivors (expressed for the current facing)
  local cur = {}
  for _, h in ipairs(survivors) do cur[#cur + 1] = (h + turned) % 4 end
  table.sort(cur)
  p.fs = cur
  self.ctx.save()
  local gate = self.ctx.region
  -- a direction is usable if, under every remaining candidate, its cell may be
  -- entered (free cells) or dug and entered (solid, not protected cells)
  local function usable(k, mode)
    if mode == "free" and obs[k] ~= "free" then return false end
    if mode == "dig" and (obs[k] ~= "solid" or gate:isProtectedName(names[k])) then return false end
    for _, h in ipairs(survivors) do
      local f = (h + k) % 4
      local x, z = p.x + DX[f], p.z + DZ[f]
      if not gate:canEnter(x, p.y, z) then return false end
      if mode == "dig" and not gate:canDig(x, p.y, z) then return false end
    end
    return true
  end
  local plan = {}
  for k = 0, 3 do if usable(k, "free") then plan[#plan + 1] = { k, false } end end
  for k = 0, 3 do if usable(k, "dig") then plan[#plan + 1] = { k, true } end end
  for _, step in ipairs(plan) do
    local k, dig = step[1], step[2]
    while turned % 4 ~= k do
      if not self:spinRight() then return false, "turn failed" end
      turned = turned + 1
    end
    local ready = true
    if dig then
      local okI, info = turtle.inspect()
      if okI and (region.isLiquid(info.name) or gate:isProtectedName(info.name)) then ready = false end
      if okI and ready then
        if self.ctx.onDig then
          -- the exact cell is not known yet: log every candidate
          local cands = {}
          for _, h in ipairs(survivors) do
            local f = (h + k) % 4
            cands[#cands + 1] = { p.x + DX[f], p.y, p.z + DZ[f] }
          end
          self.ctx.onDig(nil, nil, nil, info.name, cands)
        end
        if not turtle.dig() then ready = false end
      end
    end
    if ready then
      local fl = fuelLevel()
      if fl and fl <= 0 then return false, "out of fuel" end
      self.s.intent = { kind = "probe", fs = p.fs, fuel = fl }
      self.ctx.save()
      if turtle.forward() then
        local gx, gy, gz = locate()
        if not gx then
          -- keep the probe intent: the next boot knows the position is uncertain
          return false, "gps lost during a facing probe"
        end
        local d
        for f = 0, 3 do
          if gx - p.x == DX[f] and gz - p.z == DZ[f] and gy == p.y then d = f end
        end
        if d == nil or not contains(p.fs, d) then
          self.s.intent = nil
          p.f, p.fs = nil, nil
          self.ctx.save()
          return false, string.format("facing probe inconsistent (gps %s,%s,%s)", gx, gy, gz)
        end
        p.x, p.y, p.z, p.f, p.fs = gx, gy, gz, d, nil
        remember(self, gx, gy, gz)
        self.s.intent = nil
        self.ctx.save()
        return true
      end
      self.s.intent = nil
      self.ctx.save()
    end
  end
  return false, "facing ambiguous (" .. #survivors .. " candidates, no safe probe direction)"
end

return M
