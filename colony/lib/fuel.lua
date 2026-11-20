-- fuel.lua: keep the turtle fuelled, and know how much fuel is needed to get home.
local M = {}

local BIG = 1e9

function M.level()
  local f = turtle.getFuelLevel()
  if f == "unlimited" then return BIG end
  return f
end

function M.limit()
  local f = turtle.getFuelLimit()
  if f == "unlimited" then return BIG end
  return f
end

function M.distance(pos, to)
  return math.abs(pos.x - to.x) + math.abs(pos.y - to.y) + math.abs(pos.z - to.z)
end

-- Fuel to get from pos to home, with margin for detours and mobs.
function M.needToReturn(cfg, pos)
  return M.distance(pos, cfg.home) + cfg.fuel_margin
end

-- Burn fuel items from the inventory until `target` is reached. Restores the
-- selected slot. Returns the new level.
function M.refuelFromInventory(cfg, target)
  local sel = turtle.getSelectedSlot()
  for slot = 1, 16 do
    if M.level() >= target then break end
    local d = turtle.getItemDetail(slot)
    local per = d and cfg.fuel_items[d.name]
    if per then
      turtle.select(slot)
      local want = math.ceil((target - M.level()) / per)
      -- keep refuelling only as many items as needed
      turtle.refuel(math.min(want, d.count))
    end
  end
  turtle.select(sel)
  return M.level()
end

-- At home: pull fuel from the fuel chest, burn it, put leftovers back.
-- Returns the new level, or nil + reason if no fuel could be obtained.
function M.refuelAtHome(cfg)
  local target = math.min(cfg.refuel_target, M.limit())
  if M.level() >= target then return M.level() end
  M.refuelFromInventory(cfg, target)
  local suck = turtle[cfg.fuel_dir == "up" and "suckUp" or cfg.fuel_dir == "down" and "suckDown" or "suck"]
  local drop = turtle[cfg.fuel_dir == "up" and "dropUp" or cfg.fuel_dir == "down" and "dropDown" or "drop"]
  local sel = turtle.getSelectedSlot()
  for _ = 1, 20 do
    if M.level() >= target then break end
    -- take into a free slot
    local free
    for slot = 1, 16 do if turtle.getItemCount(slot) == 0 then free = slot; break end end
    if not free then break end
    turtle.select(free)
    if not suck() then break end
    local d = turtle.getItemDetail(free)
    if d and cfg.fuel_items[d.name] then
      M.refuelFromInventory(cfg, target)
    end
    -- anything left in that slot goes back to the chest (not fuel for us: e.g. wrong item)
    local left = turtle.getItemDetail(free)
    if left and (not cfg.fuel_items[left.name]) then drop() end
  end
  -- Do not hoard the colony's fuel: put surplus fuel items back into the fuel
  -- chest, keeping only a few on board for emergencies.
  local keepLeft = cfg.keep_fuel_items
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d and cfg.fuel_items[d.name] then
      local keep = math.min(keepLeft, d.count)
      keepLeft = keepLeft - keep
      local surplus = d.count - keep
      if surplus > 0 then
        turtle.select(slot)
        drop(surplus) -- if the chest is full the items simply stay on board
      end
    end
  end
  turtle.select(sel)
  if M.level() <= 0 then return nil, "no fuel available at home" end
  return M.level()
end

return M
