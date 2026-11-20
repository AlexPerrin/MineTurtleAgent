-- nav.lua: dead-reckoning movement that survives being killed at any instant.
--
-- Position is persisted with a write-ahead "intent": before a move we save what
-- we are about to do (target cell and the fuel level), then do it, then save
-- the result. After a crash, reconcile() reads the fuel level: a successful
-- move costs exactly 1 fuel, so fuel == intent.fuel - 1 means "it happened".
-- A crash in the middle of a turn leaves the facing unknown; calibrate()
-- recovers it by probing the four neighbours with detect() and matching them
-- against what we know about the surroundings.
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
  if not self.ctx.region:canDig(x, y, z) then return false, "digging not allowed here" end
  local ok, info = turtle[INSPECT[dir]]()
  if not ok then return true end -- already air
  if region.isLiquid(info.name) then return false, "liquid" end
  if self.ctx.region:isProtectedName(info.name) then return false, "protected block " .. info.name end
  for _ = 1, 10 do -- falling blocks (gravel/sand) refill the hole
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

-- Called once per boot, before anything else moves.
-- Returns "ok", or "need_calibration", or "lost", reason.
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
    s.intent = nil
    self.ctx.save()
    return "need_calibration"
  end
  s.intent = nil
  self.ctx.save()
  return "ok"
end

-- Learn the facing again. knownAir(x,y,z) -> true (known air), false (known solid),
-- or nil (unknown). Probes four directions with detect() and keeps the only
-- orientation consistent with what is known.
function Nav:calibrate(knownAir)
  local p = self.s.pos
  if p.f ~= nil then return true end
  local obs = {}
  for k = 0, 3 do
    obs[k] = turtle.detect()
    if not turtle.turnRight() then return false, "turn failed" end
  end
  local survivors, informative = {}, {}
  for h = 0, 3 do
    local ok, info = true, 0
    for k = 0, 3 do
      local f = (h + k) % 4
      local known = knownAir(p.x + DX[f], p.y, p.z + DZ[f])
      if known ~= nil then
        local expectBlocked = (known == false)
        if expectBlocked ~= obs[k] then ok = false; break end
        info = info + 1
      end
    end
    if ok then survivors[#survivors + 1] = h; informative[h] = info end
  end
  if #survivors == 1 and informative[survivors[1]] > 0 then
    p.f = survivors[1]
    self.ctx.save()
    return true
  end
  return false, "facing ambiguous (" .. #survivors .. " candidates)"
end

return M
