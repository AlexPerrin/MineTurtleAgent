-- travel.lua: follow a granted route (colony/lib/zone.lua points) leg by leg.
-- Every step goes through nav:step (write-ahead position, the region gate). A step
-- blocked by another turtle waits (never digs a turtle) and keeps the travel lease
-- alive through opts.onWait; fallen gravel/sand in a passage is cleared (the gate's
-- `clear` set); anything else ends the trip with a reason.
local M = {}

local function axisFacing(axis, from, to)
  if axis == "x" then return to > from and 1 or 3 end
  return to > from and 2 or 0
end

local INSPECT = { up = "inspectUp", down = "inspectDown", forward = "inspect" }

-- one step with waiting / clearing. opts: wait_max_s (default 600), onWait(seconds)
function M.step(ctx, dir, opts)
  opts = opts or {}
  local waited, cleared = 0, 0
  while true do
    local ok, err = ctx.nav:step(dir)
    if ok then return true end
    if err == "outside allowed area" or err == "liquid ahead" or err == "out of fuel" or err == "facing unknown" then
      return false, err
    end
    local okI, info = turtle[INSPECT[dir]]()
    local name = okI and type(info) == "table" and tostring(info.name) or nil
    if name and name:find("turtle", 1, true) then
      if waited >= (opts.block_s or opts.wait_max_s or 600) then
        return false, "blocked by a turtle for " .. waited .. " s", true
      end
      os.sleep(2)
      waited = waited + 2
      if opts.onWait then opts.onWait(waited) end
    elseif name then
      cleared = cleared + 1
      if cleared > 12 then return false, "blocked by " .. name end
      local dok, derr = ctx.nav:digDir(dir)
      if not dok then return false, "blocked by " .. name .. ": " .. tostring(derr) end
    else
      -- nothing to see but the move failed: a mob or a player; wait a little
      if waited >= 120 then return false, "blocked (a mob or player?)" end
      os.sleep(1)
      waited = waited + 1
      if opts.onWait then opts.onWait(waited) end
    end
  end
end

-- follow `pts` from the current position. Returns true or false, reason.
function M.follow(ctx, pts, opts)
  local nav = ctx.nav
  for _, q in ipairs(pts) do
    local p = nav:pos()
    for _, axis in ipairs({ "x", "y", "z" }) do
      while p[axis] ~= q[axis] do
        local dir = "forward"
        if axis == "y" then
          dir = q.y > p.y and "up" or "down"
        else
          local ok, err = nav:turnTo(axisFacing(axis, p[axis], q[axis]))
          if not ok then return false, err end
        end
        local ok, err, blocked = M.step(ctx, dir, opts)
        if not ok then return false, err, blocked end
        if opts and opts.onStep then opts.onStep() end
        p = nav:pos()
      end
    end
  end
  return true
end

return M
