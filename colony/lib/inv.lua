-- inv.lua: inventory helpers. Never drops into the world; only into the deposit chest.
local M = {}

function M.freeSlots()
  local n = 0
  for slot = 1, 16 do if turtle.getItemCount(slot) == 0 then n = n + 1 end end
  return n
end

function M.count(name)
  local n = 0
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d and d.name == name then n = n + d.count end
  end
  return n
end

-- Put everything except a few fuel items into the deposit chest.
-- Returns true, or false + reason (chest full or missing), plus a table
-- name -> count of what actually went into the chest. Restores selection.
function M.deposit(cfg)
  local drop = turtle[cfg.deposit_dir == "up" and "dropUp" or cfg.deposit_dir == "down" and "dropDown" or "drop"]
  local sel = turtle.getSelectedSlot()
  local keepFuel = cfg.keep_fuel_items
  local ok, reason = true, nil
  local dropped = {}
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d then
      local n = d.count
      if cfg.fuel_items[d.name] and keepFuel > 0 then
        local keep = math.min(keepFuel, n)
        keepFuel = keepFuel - keep
        n = n - keep
      end
      if n > 0 then
        turtle.select(slot)
        local didDrop = drop(n)
        local moved = d.count - turtle.getItemCount(slot)
        if moved > 0 then dropped[d.name] = (dropped[d.name] or 0) + moved end
        -- turtle.drop returns true when it moved SOME items; verify the whole
        -- amount left, otherwise the chest is (nearly) full
        if not didDrop or moved ~= n then
          ok, reason = false, "deposit chest full or missing"
          break
        end
      end
    end
  end
  turtle.select(sel)
  return ok, reason, dropped
end

return M
