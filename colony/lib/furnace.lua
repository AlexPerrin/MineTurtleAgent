-- furnace.lua: the fabricator's furnace route (M3b). The fabricator never turns; it
-- faces the buffer chest. The vanilla furnace stands two blocks above that chest:
--
--        E          E = above the furnace: dropDown -> input slot (top face)
--        F   D      F = furnace
--        B   C      B = under the furnace: suckUp <- output; C: drop -> fuel (side face, M6a)
--      chest A      C, D = the way up (air)
--        |   H      H = home, on the ME bridge, facing the chest
--      (front) (bridge below H)
--
-- Round trip: H up A forward B [collect] back A up C [fuel] up D forward E [load]
-- back D down C down A down H. 10 moves, no turns.
--
-- Nothing about the position is persisted except "away" (set before leaving home):
-- after a crash the way home is read from the surroundings (furnace above = B,
-- furnace below = E, a block below that is not home = B: step back; otherwise go
-- down), and only down/back moves are used, at most 4 of them. Counts are never taken from what a call returned: the caller
-- measures inventories, so a crash anywhere just repeats a round.
local M = {}
local S = {}
S.__index = S

M.FUEL_ITEMS = { "minecraft:coal", "minecraft:charcoal" }
-- M6a: the furnace may be upgraded in place with Iron Furnaces kits (same faces as vanilla:
-- top input, side fuel, bottom output) [V dev server 2026-11-23]. Seconds per item by block
-- (ironfurnaces-common.toml: iron 160, gold 120, diamond 80 ticks; diamond measured 4.4 s).
M.FURNACES = {
  ["minecraft:furnace"] = 10, ["ironfurnaces:copper_furnace"] = 9, ["ironfurnaces:iron_furnace"] = 8,
  ["ironfurnaces:gold_furnace"] = 6, ["ironfurnaces:diamond_furnace"] = 4,
}

-- opts: state (persisted table), save (fn), log, furnace_block, home_block
function M.new(opts)
  local self = setmetatable({}, S)
  self.s = opts.state
  self.save = opts.save or function() end
  self.log = opts.log
  self.furnace_block = opts.furnace_block or "minecraft:furnace"
  self.furnaces = {}
  for k, v in pairs(M.FURNACES) do self.furnaces[k] = v end
  if self.furnace_block and not self.furnaces[self.furnace_block] then self.furnaces[self.furnace_block] = 10 end
  self.home_block = opts.home_block or "advancedperipherals:me_bridge"
  return self
end

local function blockName(dir)
  local f = dir == "up" and turtle.inspectUp or dir == "down" and turtle.inspectDown or turtle.inspect
  local ok, info = f()
  return ok and type(info) == "table" and info.name or nil
end

function S:isFurnace(name) return name ~= nil and self.furnaces[name] ~= nil end

function S:atHome()
  -- M4: the colony's own ME bridge is below the drive's stand cell, so a bridge below is
  -- not enough: home also has the buffer chest in front (every other cell has air there)
  if not turtle.detect() then return false end
  if blockName("down") == self.home_block then return true end
  return peripheral.getType("bottom") == "me_bridge"
end

local MOVES = { up = "up", down = "down", forward = "forward", back = "back" }
function S:move(dir)
  for _ = 1, 6 do
    if turtle[MOVES[dir]]() then return true end
    local f = turtle.getFuelLevel()
    if f ~= "unlimited" and f <= 0 then return false, "the fabricator is out of fuel" end
    os.sleep(1)
  end
  return false, "the way " .. dir .. " is blocked"
end

function S:setAway(v)
  if (self.s.away or false) ~= v then
    self.s.away = v or nil
    self.save()
  end
end

-- back to H from anywhere on the route. true | false, reason
function S:home()
  if self:atHome() then
    self:setAway(false)
    return true
  end
  if not self.s.away then return false, "not at home (no ME bridge below) and not on the furnace route" end
  local downs, backs = 0, 0
  for _ = 1, 8 do
    if self:atHome() then
      self:setAway(false)
      return true
    end
    local ok, err
    -- furnace above (B) or below (E), or a solid block below that is not home (B with
    -- the furnace gone: the chest): step back towards the home column
    if self:isFurnace(blockName("up")) or self:isFurnace(blockName("down")) or turtle.detectDown() then
      if backs >= 1 then return false, "lost on the furnace route (two back moves)" end
      ok, err = self:move("back"); backs = backs + 1
    else
      if downs >= 3 then return false, "lost on the furnace route (more than 3 down moves)" end
      ok, err = self:move("down"); downs = downs + 1
    end
    if not ok then return false, "on the way home: " .. tostring(err) end
  end
  return false, "lost on the furnace route"
end

-- H -> B (under the furnace, facing the birth cell). true | false, reason (home again)
function S:goUnder()
  if not self:atHome() then return false, "not at home" end
  self:setAway(true)
  local ok, err = self:move("up")
  if ok then ok, err = self:move("forward") end
  if not ok then
    local hok, herr = self:home()
    return false, tostring(err) .. (hok and "" or ("; " .. tostring(herr)))
  end
  return true
end

local function count(name)
  local n = 0
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then n = n + d.count end
  end
  return n
end
M.count = count

-- drop up to n of `name` with dropFn (turtle.dropUp / dropDown); returns how many went
local function dropName(name, n, dropFn)
  local done = 0
  for i = 1, 16 do
    if done >= n then break end
    local d = turtle.getItemDetail(i)
    if d and d.name == name then
      turtle.select(i)
      local before = turtle.getItemCount(i)
      dropFn(math.min(n - done, before))
      done = done + (before - turtle.getItemCount(i))
    end
  end
  turtle.select(1)
  return done
end

local function slotOf(l, i) return l[i] end

-- One round. o = {input, out, fuel, have (out count in turtle + buffer before the
-- trip), target}. Must be called at home with only the input and fuel on board.
-- Returns a table {got, in_n, drop, collected, foreign} or nil, reason (the turtle is
-- home again whenever it can be).
function S:round(o)
  if not self:atHome() then return nil, "round: not at home" end
  local ok, err = self:goUnder()
  if not ok then return nil, "to the furnace: " .. tostring(err) end
  local fname = blockName("up")
  if not self:isFurnace(fname) then
    self:home()
    return nil, "no furnace two blocks above the buffer chest (found " .. tostring(fname) .. ")"
  end
  local l = {}
  local pok, pl = pcall(peripheral.call, "top", "list")
  if pok and type(pl) == "table" then l = pl end
  local inp, fu = slotOf(l, 1), slotOf(l, 2)
  local res = { in_n = 0, drop = 0, collected = 0, cook_s = self.furnaces[fname] }
  if inp and inp.name ~= o.input then res.foreign = inp.name else res.in_n = inp and inp.count or 0 end
  local fuel_n = fu and fu.count or 0
  -- collect the output
  local before = count(o.out)
  turtle.select(1)
  for _ = 1, 20 do if not turtle.suckUp() then break end end
  res.collected = count(o.out) - before
  res.got = o.have + res.collected
  -- how much more to load
  local deficit = o.target - res.got - res.in_n
  if not res.foreign and deficit > 0 then
    res.drop = math.max(0, math.min(deficit, count(o.input), 64 - res.in_n))
  end
  -- M6a: fuel goes in through the furnace's SIDE, from C (the shaft cell in front of it): an
  -- Iron Furnaces furnace's bottom face is output only (side config 2,1,4,4,4,4: down output,
  -- up input, sides fuel) [V dev server 2026-11-23]; a vanilla furnace takes side fuel too.
  local fuel_need = math.ceil((res.in_n + res.drop) / 8) - fuel_n
  if fuel_need > 0 or res.drop > 0 then
    ok, err = self:move("back")
    if ok then ok, err = self:move("up") end
    if ok and fuel_need > 0 then
      if self:isFurnace(blockName("forward")) then dropName(o.fuel, fuel_need, turtle.drop)
      else ok, err = false, "no furnace in front of the fuel cell" end
    end
    if ok and res.drop > 0 then
      ok, err = self:move("up")
      if ok then ok, err = self:move("forward") end
      if ok and not self:isFurnace(blockName("down")) then ok, err = false, "no furnace below the loading cell" end
      if ok then res.drop = dropName(o.input, res.drop, turtle.dropDown) end
    end
    if not ok then
      res.drop = 0
      res.err = err
    end
  end
  local hok, herr = self:home()
  if not hok then return nil, herr end
  return res
end

return M
