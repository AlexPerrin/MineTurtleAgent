-- mebridge.lua: the one place that talks to the Advanced Peripherals ME bridge
-- (AP 0.8.2a, read from the server jar 2026-11-21). Everything else in the colony
-- uses this adapter, so a difference found in game is fixed here only.
--
-- AP 0.8.2a facts this file relies on (jar):
--   * peripheral type "me_bridge"; every method costs one game tick (mainThread).
--   * errors are returned, not thrown: `nil, "NOT_CONNECTED"`, `nil, "ITEM_NOT_FOUND"`
--     (id not in the registry), `nil, "INVENTORY_NOT_FOUND"`, `nil, "NOT_CRAFTABLE"`...
--     A bad filter field type IS thrown (LuaException); we pcall every call anyway.
--   * getItem(filter) -> table {name, count, isCraftable, ...}; a plain nil (no second
--     value) means "valid id, none stored and no pattern".
--   * exportItem(target, filter) / importItem(target, filter): TARGET FIRST. target is
--     "@<dir>" (absolute north/south/east/west/up/down, or relative to the bridge
--     block: front/back/top/bottom/left/right) or a peripheral name on a wired network.
--     A bare "up" would be looked up as a peripheral name. filter.count = max to move;
--     returns the number moved.
--   * craftItem(filter[, cpu]) is asynchronous: returns a job object (or nil, status);
--     an "ae_crafting" event (isError, id, status) follows. We do not rely on the job
--     object or the event (both are lost on a reboot): we poll isCrafting and stock.
--
-- Every function returns its value, or nil plus a reason string. Never throws.
local M = {}

local ABS = { north = true, south = true, east = true, west = true, up = true, down = true }
local REL = { front = true, back = true, top = true, bottom = true, left = true, right = true }

-- "up" -> "@up"; "@north" stays; anything else is refused (nil, reason)
function M.normTarget(t)
  if type(t) ~= "string" then return nil, "ME target must be a string like \"@up\"" end
  local d = t:lower()
  if d:sub(1, 1) == "@" then d = d:sub(2) end
  if ABS[d] or REL[d] then return "@" .. d end
  return nil, "ME target " .. t .. " is not a direction (use @up, @north, ... or @front, @top, ...)"
end

local Bridge = {}
Bridge.__index = Bridge

-- opts: side (peripheral side/name; nil = peripheral.find("me_bridge")),
--       target (where exports go, as seen from the bridge, e.g. "@up" = the turtle
--       standing on top of it), log (optional)
function M.new(opts)
  opts = opts or {}
  local target, err = M.normTarget(opts.target or "@up")
  if not target then return nil, err end
  local self = setmetatable({ side = opts.side, target = target, log = opts.log }, Bridge)
  return self
end

function Bridge:wrap()
  if self.p then return self.p end
  local ok, p
  if self.side then
    ok, p = pcall(peripheral.wrap, self.side)
    if ok and p then
      local tok, ty = pcall(peripheral.getType, self.side)
      if not (tok and ty == "me_bridge") then p = nil end
    end
  else
    ok, p = pcall(peripheral.find, "me_bridge")
  end
  if not ok or not p then return nil, "no ME bridge attached" end
  self.p = p
  return p
end

-- call a bridge method; returns the results, or nil + reason
function Bridge:call(method, ...)
  local p, err = self:wrap()
  if not p then return nil, err end
  if type(p[method]) ~= "function" then return nil, "ME bridge has no method " .. method end
  local res = table.pack(pcall(p[method], ...))
  if not res[1] then
    self.p = nil -- detached or broken: wrap again next time
    return nil, "ME bridge error: " .. tostring(res[2])
  end
  return table.unpack(res, 2, res.n)
end

-- connected to a grid AND that grid is powered/linked (in game an unlinked wireless
-- connector gave isConnected true, isOnline false and empty stock)
function Bridge:online()
  local ok, err = self:call("isConnected")
  if ok ~= true then return false, err or "ME grid not connected" end
  local on, e2 = self:call("isOnline")
  if on ~= true then return false, e2 or "ME grid offline (no power or no link)" end
  return true
end

-- stored count and whether the network can craft it: count, craftable | nil, reason
function Bridge:stock(name)
  local r, err = self:call("getItem", { name = name })
  if type(r) == "table" then
    return math.floor(tonumber(r.count) or 0), r.isCraftable == true
  end
  if r == nil and err == nil then return 0, false end -- valid id, none stored, no pattern
  return nil, err or "getItem failed"
end

-- move up to n of `name` out of the ME into the target; returns moved | nil, reason
function Bridge:export(name, n)
  local moved, err = self:call("exportItem", self.target, { name = name, count = n })
  if type(moved) == "number" then return math.floor(moved) end
  return nil, err or "exportItem failed"
end

-- move up to n of `name` from the target into the ME; returns moved | nil, reason
function Bridge:import(name, n)
  local moved, err = self:call("importItem", self.target, { name = name, count = n })
  if type(moved) == "number" then return math.floor(moved) end
  return nil, err or "importItem failed"
end

-- start an ME autocraft of n; returns true | nil, reason ("NOT_CRAFTABLE", ...)
function Bridge:craft(name, n)
  local job, err = self:call("craftItem", { name = name, count = n })
  if job then return true end
  return nil, err or "craftItem failed"
end

-- is the network crafting this item right now? true/false | nil, reason
function Bridge:crafting(name)
  local r, err = self:call("isCrafting", { name = name })
  if r == true or r == false then return r end
  return nil, err or "isCrafting failed"
end

return M
