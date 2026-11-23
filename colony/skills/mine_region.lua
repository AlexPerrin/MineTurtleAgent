-- mine_region: clear the approved box layer by layer, deposit, refuel, repeat.
--
-- The plan is a pure function of the box: layers of three levels (the turtle
-- walks the middle one and digs up and down), each layer a serpentine over x/z.
-- Progress is a single integer (task.done) saved after every cell, so a
-- reboot simply resumes at cell done+1. Every cell is idempotent.
local fuel = require("colony.lib.fuel")
local inv = require("colony.lib.inv")

local M = {}

-- ----------------------------------------------------------------------- plan
local function layerCenters(box)
  local cs = {}
  local c = box.y2 - 1
  if c < box.y1 then c = box.y1 end
  while true do
    cs[#cs + 1] = c
    if c - 1 <= box.y1 then break end
    c = c - 3
    if c < box.y1 then c = box.y1 end
  end
  return cs
end

function M.plan(box)
  local W = box.x2 - box.x1 + 1
  local D = box.z2 - box.z1 + 1
  local cs = layerCenters(box)
  local per = W * D
  local plan = { box = box, W = W, D = D, centers = cs, per = per, total = per * #cs }

  function plan.cell(i)
    local i0 = i - 1
    local layer = math.floor(i0 / per)
    local r = i0 % per
    local row = math.floor(r / W)
    local col = r % W
    local x = (row % 2 == 0) and (box.x1 + col) or (box.x2 - col)
    return x, cs[layer + 1], box.z1 + row
  end

  -- index of the walked cell for column (x,z) in layer li
  function plan.index(li, x, z)
    local row = z - box.z1
    local col = (row % 2 == 0) and (x - box.x1) or (box.x2 - x)
    return (li - 1) * per + row * W + col + 1
  end

  -- which layers cover height y
  function plan.layerOf(y)
    for li, c in ipairs(cs) do
      if y >= c - 1 and y <= c + 1 then return li end
    end
  end
  return plan
end

-- ----------------------------------------------------------------- the skill
-- ctx.box / ctx.task_id / ctx.task_start (M2 worker) override the M1 config
-- region; a different box or id starts a new task.
function M.start(ctx)
  local box = ctx.box or ctx.cfg.region
  local t = ctx.state.task
  local same = t and t.kind == "mine" and t.box.x1 == box.x1 and t.box.y1 == box.y1
    and t.box.z1 == box.z1 and t.box.x2 == box.x2 and t.box.y2 == box.y2 and t.box.z2 == box.z2
    and t.id == ctx.task_id
  if not same then
    local plan = M.plan(box)
    local start = math.max(0, math.min(ctx.task_start or 0, plan.total))
    ctx.state.task = {
      kind = "mine", id = ctx.task_id, done = start, total = plan.total, skipped = {}, skips = 0,
      box = { x1 = box.x1, y1 = box.y1, z1 = box.z1, x2 = box.x2, y2 = box.y2, z2 = box.z2 },
    }
    ctx.save()
  end
  return ctx.state.task
end

-- What we know about a cell next to the turtle: true air / false solid / nil unknown.
function M.knownAirFn(ctx)
  local cfg = ctx.cfg
  local t = ctx.state.task
  local plan = t and M.plan(t.box)
  local h = cfg.home
  return function(x, y, z)
    -- the home nook: only the exit side(s) are open. home.exits (optional list of
    -- directions) lists every open side; default is just home.f. Two exits that are
    -- opposite each other make the orientation ambiguous, so avoid that layout.
    -- A side that is not an exit but lies inside the approved region is a cell to
    -- be mined: solid until dug, so it is judged like any other region cell below.
    local p = ctx.state.pos
    if p.x == h.x and p.y == h.y and p.z == h.z then
      local nav = require("colony.lib.nav")
      local open = {}
      for _, d in ipairs(h.exits or { h.f }) do open[d] = true end
      local r = cfg.region
      local inRegion = r and x >= r.x1 and x <= r.x2 and y >= r.y1 and y <= r.y2 and z >= r.z1 and z <= r.z2
      local side = false
      for d = 0, 3 do
        if x == h.x + nav.DX[d] and z == h.z + nav.DZ[d] then
          if open[d] then return true end
          side = true
        end
      end
      if not (side and inRegion and y == h.y) then return false end
    end
    if x == h.x and y == h.y and z == h.z then return true end -- the home cell is always open
    for _, c in ipairs(ctx.state.visited or {}) do
      if c[1] == x and c[2] == y and c[3] == z then return true end
    end
    if plan and x >= t.box.x1 and x <= t.box.x2 and z >= t.box.z1 and z <= t.box.z2 then
      local li = plan.layerOf(y)
      if li and plan.index(li, x, z) <= t.done and not t.skipped[x .. "," .. li .. "," .. z] then
        return true
      end
    end
    return nil
  end
end

local function halt(ctx, reason, permanent)
  ctx.state.halt = { reason = reason, permanent = permanent or false, at = os.clock() }
  ctx.save()
  ctx.log:error("HALT: " .. reason)
  return "halted", reason
end
M.halt = halt

local function goHome(ctx)
  local h = ctx.cfg.home
  local ok, err = ctx.nav:moveTo(h.x, h.y, h.z, { dig = true, orders = { "yzx", "yxz" } })
  if not ok then return false, "cannot reach home: " .. tostring(err) end
  return true
end

-- Deposit and refuel at home. M3d miners plug in their own (ctx.serviceFn: a trip
-- to the shared service cell and back into the box; ctx.finalServiceFn: the trip
-- after the last cell, which ends at the service cell).
local function service(ctx, final)
  if final and ctx.finalServiceFn then return ctx.finalServiceFn() end
  if ctx.serviceFn then return ctx.serviceFn() end
  local ok, err = goHome(ctx)
  if not ok then return false, err end
  local dok, derr, dropped = inv.deposit(ctx.cfg)
  if not dok then return false, derr end
  if ctx.onDeposit then ctx.onDeposit(dropped) end
  local lvl, ferr = fuel.refuelAtHome(ctx.cfg)
  if not lvl then return false, ferr end
  ctx.log:info(string.format("serviced at home, fuel %d", lvl))
  return true
end
M.service = service

-- moves from `p` back to where service happens (home, or the miner's service cell)
local function toService(ctx, p)
  if ctx.serviceDist then return ctx.serviceDist(p) end
  return fuel.distance(p, ctx.cfg.home)
end

local function fuelOK(ctx, from, cell)
  local cfg = ctx.cfg
  local need = fuel.distance(from, cell) + toService(ctx, cell) + cfg.fuel_margin
  return fuel.level() >= need
end

-- Run until the task is complete or we halt. Returns "done" or "halted", reason.
function M.run(ctx)
  local cfg, nav = ctx.cfg, ctx.nav
  local t = M.start(ctx)
  local plan = M.plan(t.box)
  while t.done < t.total do
    local i = t.done + 1
    local x, y, z = plan.cell(i)
    local pos = nav:pos()

    -- fuel / inventory service before the next cell
    if not fuelOK(ctx, pos, { x = x, y = y, z = z }) then
      fuel.refuelFromInventory(cfg, cfg.refuel_target)
    end
    if inv.freeSlots() < cfg.min_free_slots or not fuelOK(ctx, pos, { x = x, y = y, z = z }) then
      local toHome = toService(ctx, pos)
      if toHome > 0 and fuel.level() < toHome + 2 then
        return halt(ctx, "not enough fuel to return home; stopping in place")
      end
      local ok, err = service(ctx)
      if not ok then return halt(ctx, "service failed: " .. tostring(err)) end
      if not fuelOK(ctx, nav:pos(), { x = x, y = y, z = z }) then
        return halt(ctx, "not enough fuel even after refuelling")
      end
    end

    local ok, err = nav:moveTo(x, y, z, { dig = true, orders = { "xzy", "zxy" } })
    if not ok then
      if err == "out of fuel" or err == "facing unknown" then return halt(ctx, err) end
      -- Obstacles (liquid, protected blocks) are geometry: skip those cells. The
      -- same OTHER failure again and again is a setup fault (no pickaxe, wrong
      -- position, ...): stop WITHOUT marking the cell done so a reboot retries it
      -- once the cause is fixed.
      local obstacle = tostring(err):find("liquid", 1, true) or tostring(err):find("protected", 1, true)
      if obstacle then
        t.fail_streak = 0
      else
        if t.last_fail ~= err then t.fail_streak = 0 end
        t.fail_streak = (t.fail_streak or 0) + 1
        t.last_fail = err
        if t.fail_streak >= 5 or tostring(err):find("No tool", 1, true) then
          return halt(ctx, string.format("cannot reach cell %d (%d,%d,%d): %s", i, x, y, z, tostring(err)))
        end
      end
      local li = plan.layerOf(y)
      t.skipped[x .. "," .. li .. "," .. z] = true
      t.skips = t.skips + 1
      ctx.log:warn(string.format("skipping cell %d (%d,%d,%d): %s", i, x, y, z, tostring(err)))
      if t.skips > cfg.max_skipped_cells then
        return halt(ctx, "too many unreachable cells (last reason: " .. tostring(err) .. ")")
      end
    else
      t.fail_streak = 0
      nav:digDir("up")
      nav:digDir("down")
    end
    t.done = i
    ctx.save()
    if ctx.onCell then ctx.onCell(t) end
  end

  -- finish: empty out at home
  local ok, err = service(ctx, true)
  if not ok then return halt(ctx, "final service failed: " .. tostring(err)) end
  t.finished = true
  ctx.save()
  ctx.log:info("mine task complete")
  return "done"
end

return M
