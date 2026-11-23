-- miner.lua: an M3d mining turtle. It lives on a dock at the hub, gets boxes of the
-- shared mining zone from the coordinator, travels only along routes the coordinator
-- grants (one turtle in shared space at a time), mines with the M1 skill, and
-- deposits/refuels at the one shared service cell.
--
-- Turtle-side safety does not depend on the coordinator: the gate never allows
-- anything but the hub's lines (lane, lift, docks, service leg, nursery) and the
-- zone box, and inside that only the granted route, the own work box and the
-- current cell. Digging: the work box only, plus fallen gravel/sand on a route.
--
-- Crash safety: the position comes from nav (write-ahead) + GPS; the assignment,
-- the dock and the current trip are saved. After a reboot the miner asks for a new
-- route from wherever it is (the coordinator re-grants its own lease), so a trip
-- simply continues; mining resumes at cell done+1 as in M1/M2.
local core = require("colony.core")
local store = require("colony.lib.store")
local regionmod = require("colony.lib.region")
local update = require("colony.lib.update")
local fuel = require("colony.lib.fuel")
local inv = require("colony.lib.inv")
local zone = require("colony.lib.zone")
local travel = require("colony.lib.travel")
local mine = require("colony.skills.mine_region")
local W = require("colony.worker")

local M = {}
local Miner = setmetatable({}, { __index = W.Worker })
Miner.__index = Miner

local function key(p) return p.x .. "," .. p.y .. "," .. p.z end

function M.validate(cfg)
  if cfg.role ~= "miner" then return "role must be miner" end
  local bad = zone.validate(cfg.zone)
  if bad then return bad end
  if not (cfg.gps and cfg.gps.enabled) then return "a miner needs gps.enabled = true" end
  return nil
end

function M.new(ctx)
  local self = W.new(ctx)
  setmetatable(self, Miner)
  self.z = ctx.cfg.zone
  local sv = ctx.state and ctx.state.service
  if type(sv) == "table" and type(sv.cur) == "table" then -- M4: a switched service cell, saved
    self.z.service, self.z.service_old = sv.cur, sv.old
  end
  self:serviceChanged()
  return self
end

-- the hub cells and the protected chests follow the service cell(s)
function Miner:serviceChanged()
  self.hub = zone.hubCells(self.z)
  self.chests = {}
  for _, s in ipairs({ self.z.service, self.z.service_old }) do
    self.chests[#self.chests + 1] = { s.x, s.y + 1, s.z } -- deposit above
    self.chests[#self.chests + 1] = { s.x, s.y - 1, s.z } -- fuel below
  end
end

local function validCell(p) return type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" and type(p.z) == "number" end

-- M4: the coordinator names the service cell in its replies once the colony grid is built
function Miner:request(msg, opts)
  local r, err = W.Worker.request(self, msg, opts)
  if type(r) == "table" and validCell(r.service) and not zone.same(r.service, self.z.service) then
    local old = validCell(r.service_old) and r.service_old or self.z.service
    self.z.service, self.z.service_old = { x = r.service.x, y = r.service.y, z = r.service.z },
      { x = old.x, y = old.y, z = old.z }
    self:serviceChanged()
    self.ctx.state.service = { cur = self.z.service, old = self.z.service_old }
    self:save()
    self.ctx.log:info(string.format("service cell is now %d,%d,%d", self.z.service.x, self.z.service.y, self.z.service.z))
  end
  return r, err
end

-- the gate: route cells (+ the current cell), the work box, never the service chests
function Miner:gate(routeCells, work)
  local cells = {}
  for k in pairs(routeCells or {}) do cells[k] = true end
  local p = self.s.pos
  if p then cells[key(p)] = true end
  local w = work
  if w and not zone.inBox(self.z.box, w.x1, w.y1, w.z1) then w = nil end
  self.ctx.region = regionmod.new(self.cfg, { work = w or false, cells = cells, clear = routeCells or {},
    protected = self.chests })
end

-- The finished boxes the saved trip passes through: a route enters a finished box
-- only through its centre (zone.route), and no other box centre is ever a route
-- point, so a box whose centre is a point of the trip (not our own box) is mined
-- out: all air, and nobody works there. Returns {box...}.
function Miner:tripBoxes()
  local t, out = self.s.trip, {}
  if not (t and type(t.points) == "table") then return out end
  local boxes = zone.boxes(self.z)
  local own = self.s.assigned and self.s.assigned.id
  for _, q in ipairs(t.points) do
    local id = zone.boxAt(self.z, q.x, q.y, q.z)
    if id and id ~= own and boxes[id] and zone.same(zone.center(boxes[id]), q) then out[#out + 1] = boxes[id] end
  end
  return out
end

-- the boot gate (may a GPS fix be where we are? where may the facing probe step?):
-- the hub lines, the own work box, the last granted route and the finished boxes on
-- it, the current cell. Never the rest of the zone: other miners' boxes are there.
function Miner:outerGate()
  local cells = {}
  for k in pairs(self.hub) do cells[k] = true end
  local t = self.s.trip
  if t and t.from and type(t.points) == "table" then
    for k in pairs(zone.routeCells(t.from, t.points)) do cells[k] = true end
  end
  -- a crash mid-turn at a finished box's centre: air all around, so only a GPS
  -- probe step settles the facing, and every neighbour is in that box
  for _, b in ipairs(self:tripBoxes()) do
    for x = b.x1, b.x2 do for y = b.y1, b.y2 do for z = b.z1, b.z2 do cells[x .. "," .. y .. "," .. z] = true end end end
  end
  local p = self.s.pos
  if p then cells[key(p)] = true end
  local a = self.s.assigned
  local w = a and not a.finished and a.box or false
  self.ctx.region = regionmod.new(self.cfg, { work = w, cells = cells, protected = self.chests })
end

-- what is known to be air next to us (facing calibration): the hub lines that are
-- never parked on (lane, lift, nursery, service leg), the finished boxes of the
-- saved trip and cells we walked
function Miner:knownAirFn()
  local docks, solid = {}, {}
  for _, d in ipairs(self.z.docks) do docks[key(d)] = true end
  for _, c in ipairs(self.z.solid or {}) do solid[key(c)] = true end
  return function()
    local fin = self:tripBoxes()
    return function(x, y, z)
      local k = x .. "," .. y .. "," .. z
      if solid[k] then return false end
      if self.hub[k] and not docks[k] then return true end
      for _, b in ipairs(fin) do if zone.inBox(b, x, y, z) then return true end end
      for _, c in ipairs(self.s.visited or {}) do
        if c[1] == x and c[2] == y and c[3] == z then return true end
      end
      return nil
    end
  end
end

-- Facing unknown (a crash mid-turn) in the own work box: dig one neighbour that lies
-- in the box under every candidate facing. Returns true if something was opened.
function Miner:openForProbe()
  local a, p = self.s.assigned, self.s.pos
  if not (a and not a.finished and p and zone.inBox(a.box, p.x, p.y, p.z)) then return false end
  local DX, DZ = { [0] = 0, 1, 0, -1 }, { [0] = -1, 0, 1, 0 }
  local fs = p.fs or { 0, 1, 2, 3 }
  for k = 0, 3 do
    local all = true
    for _, f in ipairs(fs) do
      local d = (f + k) % 4
      if not zone.inBox(a.box, p.x + DX[d], p.y, p.z + DZ[d]) then all = false end
    end
    if all then
      for _ = 1, k do if not self.ctx.nav:spinRight() then return false end end
      if turtle.detect() then turtle.dig() end -- inside the own box under every candidate facing
      self.ctx.log:info("opened a neighbour in the box for the facing probe")
      return true
    end
  end
  return false
end

-- ------------------------------------------------------------------ travel
-- Go to dest ({kind = "dock"} | {kind = "service"} | {kind = "box", id}). Waits for
-- the travel lease, follows the route, re-plans after a failure. A trip to a dock or
-- a box ends with `arrived` (lease released); at the service cell the lease is kept
-- for the next trip. Returns true or false, reason.
function Miner:goTo(dest, work)
  local tries, busy, blocked = 0, 0, false
  while true do
    local p = self.s.pos
    if dest.kind == "box" and work and zone.inBox(work, p.x, p.y, p.z) then return self:release(true) end
    if dest.kind == "dock" and self.s.dock and zone.same(p, self.s.dock) then return self:release(true) end
    if dest.kind == "service" and zone.same(p, self.z.service) then return true end
    local r = self:request({ t = "travel", to = dest, pos = { x = p.x, y = p.y, z = p.z }, blocked = blocked or nil })
    blocked = false
    if r and r.t == "route" and type(r.points) == "table" then
      local bad = zone.checkLegs(p, r.points)
      if bad then return false, "bad route from the coordinator: " .. bad end
      local need = zone.length(p, r.points) + 5
      if fuel.level() < need then fuel.refuelFromInventory(self.cfg, self.cfg.refuel_target) end
      if fuel.level() < need then return false, "not enough fuel for the trip (" .. need .. ")" end
      self.s.trip = { grant = r.grant, dest = r.dest or dest.kind, from = { x = p.x, y = p.y, z = p.z }, points = r.points }
      self:save()
      self:gate(zone.routeCells(p, r.points), work)
      local lastRenew = os.clock()
      local function renew()
        if os.clock() - lastRenew > 20 then
          lastRenew = os.clock()
          self:request({ t = "travel_renew", grant = r.grant }, { tries = 1, timeout = 2 })
        end
      end
      local ok, err, byTurtle = travel.follow(self.ctx, r.points, { onWait = renew, onStep = renew, block_s = 20 })
      self:gate(nil, work)
      if ok then
        if r.dest and r.dest ~= dest.kind then
          -- a detour (our way was blocked): wait here, then ask again
          self.ctx.log:info("detour to the " .. tostring(r.dest) .. " done")
          self:release(true)
          os.sleep(5)
        elseif dest.kind == "service" then
          return true
        else
          return self:release(true)
        end
      elseif byTurtle then
        blocked = true -- the coordinator may ask us to step aside for a stranded turtle
        busy = busy + 1
        if busy % 15 == 1 then self.ctx.log:warn("trip to " .. dest.kind .. ": " .. tostring(err)) end
      else
        tries = tries + 1
        self.ctx.log:warn("trip to " .. dest.kind .. " interrupted: " .. tostring(err))
        if err == "out of fuel" or tries >= 5 then return false, "trip to " .. dest.kind .. ": " .. tostring(err) end
        os.sleep(3)
      end
    elseif r and r.t == "none" and r.drop and dest.kind == "box" then
      -- the box went to someone else while we were away: forget it, ask for work again
      self.ctx.log:warn("box " .. tostring(dest.id) .. " is no longer ours")
      self.s.assigned = nil
      self:save()
      return false, "box lost", true
    elseif r and r.t == "none" then
      busy = busy + 1
      if busy == 1 or busy % 20 == 0 then self.ctx.log:info("waiting to travel: " .. tostring(r.reason)) end
      os.sleep(math.min(math.max(r.retry_after or 3, 1), 30))
    else
      os.sleep(5)
    end
  end
end

-- give the travel lease back (reliably, through the outbox)
function Miner:release(result)
  local t = self.s.trip
  if t then
    self.s.trip = nil
    self:enqueue({ t = "arrived", grant = t.grant })
    self:flush(true, { tries = 2, timeout = 1.5 })
  end
  return result
end

-- ----------------------------------------------------------------- service
function Miner:serviceHere()
  local dok, derr, dropped = inv.deposit(self.cfg)
  if not dok then return false, derr end
  self:onDeposit(dropped)
  local lvl, ferr = fuel.refuelAtHome(self.cfg)
  if not lvl then return false, ferr end
  self.ctx.log:info(string.format("serviced, fuel %d", lvl))
  return true
end

function Miner:onDeposit(dropped)
  local s = self.z.service
  local chest = { x = s.x, y = s.y + 1, z = s.z }
  local items, audited = nil, false
  local okW, p = pcall(peripheral.wrap, "top")
  local okT, ptype = pcall(peripheral.getType, "top")
  if okT and ptype == "ae2:interface" then p = nil end -- items go straight into the colony grid
  if okW and p and p.list then
    local okL, list = pcall(p.list)
    if okL and type(list) == "table" then
      items, audited = {}, true
      for _, it in pairs(list) do items[it.name] = (items[it.name] or 0) + it.count end
    end
  end
  if not audited then
    items = dropped or {}
    if next(items) == nil then return end
  end
  self.s.ledger_seq = (self.s.ledger_seq or 0) + 1
  self:enqueue({ t = "ledger", chest = chest, chest_key = key(chest), items = items, audited = audited,
    seq = self.s.ledger_seq })
end

-- ------------------------------------------------------------------- mining
function Miner:mineAssigned()
  local ctx, a = self.ctx, self.s.assigned
  local p, S, cfg = self.s.pos, self.z.service, self.cfg
  if not zone.inBox(a.box, p.x, p.y, p.z) then
    -- outside the box (a reboot on the way): finish a service trip first, or serve if low
    local low = fuel.level() < zone.dist(p, S) + 2 * (zone.dist(S, zone.center(a.box)) + 24) + cfg.fuel_margin
    if (self.s.trip and self.s.trip.dest == "service") or low or inv.freeSlots() < cfg.min_free_slots then
      local ok1, e1 = self:goTo({ kind = "service" }, a.box)
      if not ok1 then return "halted", e1 end
      local ok2, e2 = self:serviceHere()
      if not ok2 then return "halted", e2 end
    end
  end
  local ok, err, lost = self:goTo({ kind = "box", id = a.id }, a.box)
  if lost then return "lost" end
  if not ok then return "halted", err end
  self:gate(nil, a.box)
  ctx.box, ctx.task_id, ctx.task_start = a.box, a.id, a.done
  local S = self.z.service
  ctx.serviceDist = function(p) return zone.dist(p, S) + 24 end
  ctx.serviceFn = function()
    local ok1, e1 = self:goTo({ kind = "service" }, a.box)
    if not ok1 then return false, e1 end
    local ok2, e2 = self:serviceHere()
    if not ok2 then return false, e2 end
    local ok3, e3, lost = self:goTo({ kind = "box", id = a.id }, a.box)
    if lost then self.lostBox = true end
    if not ok3 then return false, e3 end
    self:gate(nil, a.box)
    return true
  end
  ctx.finalServiceFn = function()
    local ok1, e1 = self:goTo({ kind = "service" }, a.box)
    if not ok1 then return false, e1 end
    return self:serviceHere()
  end
  ctx.onCell = function(t) self:onCell(t) end
  self.lostBox = false
  local res, why = mine.run(ctx)
  ctx.onCell, ctx.serviceFn, ctx.finalServiceFn, ctx.serviceDist = nil, nil, nil, nil
  if self.lostBox then -- not a fault: the box went to another miner while we were away
    self.lostBox = false
    self.s.halt, self.s.assigned = nil, nil
    self:save()
    return "lost"
  end
  if res ~= "done" then return res, why end
  a.finished = true
  local t = self.s.task
  self:enqueue({ t = "task_done", task = a.id, digs = t and t.digs })
  self:gate(nil, nil)
  self:flush(true)
  return "done"
end

function Miner:loop()
  while true do
    self:flush(false)
    local a = self.s.assigned
    if a and not a.finished then
      local res, why = self:mineAssigned()
      if res ~= "done" and res ~= "lost" then return self:halt(why, self.s.halt and self.s.halt.permanent) end
    elseif a and a.finished then
      if not self:flush(true) then os.sleep(math.max(1, self.silent_wait)) end
    else
      if os.clock() - (self.last_update_check or 0) > self.cfg.update.check_s then self:checkUpdate() end
      local r = self:request({ t = "task_request", zone = true, pos = self:position() })
      if r and r.t == "assign" and type(r.task) == "table" and type(r.task.box) == "table" then
        local tk = r.task
        local b = tk.box
        if not (zone.inBox(self.z.box, b.x1, b.y1, b.z1) and zone.inBox(self.z.box, b.x2, b.y2, b.z2)) then
          self:enqueue({ t = "task_failed", task = tk.id, reason = "box outside the zone" })
          return self:halt("refused assignment: box outside the zone", true)
        end
        self.s.assigned = { id = tk.id, box = b, done = tk.done or 0, total = tk.total }
        self:save()
        self.ctx.log:info(string.format("assigned %s (%d/%s done)", tk.id, tk.done or 0, tostring(tk.total)))
      else
        if self.s.dock and not zone.same(self.s.pos, self.s.dock) then
          local ok, err = self:goTo({ kind = "dock" })
          if not ok then return self:halt(err, false) end
        else
          self:release(true) -- a lease left over from a crash at the dock
        end
        os.sleep(math.min(math.max((r and r.retry_after) or 30, 1), 60))
      end
    end
  end
end

function M.main()
  local ctx = core.newContext({})
  local bad = M.validate(ctx.cfg)
  if bad then return mine.halt(ctx, "bad miner config: " .. bad, false) end
  local self = M.new(ctx)
  local s = ctx.state
  -- home (for the M1 machinery) = the dock, or where we stand on the first boot
  if ctx.fresh then
    local gx, gy, gz = core.locate(ctx)
    if not gx then return mine.halt(ctx, "a new miner needs a GPS fix to know where it is", false) end
    ctx.cfg.home = { x = gx, y = gy, z = gz, f = 0 }
  else
    local d = s.dock or s.pos or {}
    ctx.cfg.home = { x = d.x or 0, y = d.y or 0, z = d.z or 0, f = 0 }
  end
  ctx.cfg.region = { x1 = self.z.box.x1, y1 = self.z.box.y1, z1 = self.z.box.z1,
    x2 = self.z.box.x2, y2 = self.z.box.y2, z2 = self.z.box.z2 }
  self:outerGate()
  ctx.knownAirFn = self:knownAirFn()
  ctx.log:info("miner boot, version " .. update.version())
  local netOk, netErr = self:openNet()
  local res, why
  for attempt = 1, 5 do -- calibration can be disturbed by a turtle passing by
    res, why = core.boot(ctx)
    if res == "ok" or not tostring(why):find("facing", 1, true) then break end
    s.halt = nil
    ctx.save()
    -- inside our own box with stone all around: open one neighbour that is in the box
    -- whatever the facing, so the GPS probe has somewhere to step
    if not self:openForProbe() then os.sleep(10 * attempt) end
  end
  if res ~= "ok" then
    if netOk then
      self:enqueue({ t = "halt", reason = why, permanent = (s.halt and s.halt.permanent) or false })
      self:flushFor(30)
    end
    return res, why
  end
  if not netOk then return mine.halt(ctx, "miner: " .. tostring(netErr), false) end
  -- hello: the coordinator names our dock
  for _ = 1, 30 do
    local r = self:request({ t = "hello", role = "miner", pos = self:position(), fuel = fuel.level(),
      version = update.version(), task = s.assigned and s.assigned.id })
    if r and r.t == "ack" and type(r.dock) == "table" then
      s.dock = { x = r.dock.x, y = r.dock.y, z = r.dock.z, i = r.dock.i }
      ctx.cfg.home = { x = r.dock.x, y = r.dock.y, z = r.dock.z, f = 0 }
      ctx.save()
      break
    end
    if r and r.t == "ack" and r.reason then ctx.log:warn("hello: " .. tostring(r.reason)) end
    os.sleep(5)
  end
  if not s.dock then return self:halt("the coordinator gave no dock", false) end
  self:gate(nil, s.assigned and not s.assigned.finished and s.assigned.box or nil)
  self:checkUpdate()
  return self:loop()
end

return M
