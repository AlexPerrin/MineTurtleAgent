-- M3e: the coordinator's autonomy loop orders zone births up to the cap.
-- Decision logic only (C.birthBlocker, Server:autonomy); the whole birth chain runs on the dev
-- server (devserver/scenarios/m3e.py) with the real fabricator, ME and floppy.
local T = require("tests.lib")
local C = require("colony.coordinator")
local zonemod = require("colony.lib.zone")

print("m3e (autonomy: births up to the cap)")

local CLOCK = 1700000000000
local realEpoch = os.epoch
os.epoch = function() return CLOCK end -- coordinator now() reads os.epoch at call time

local ZONE = { box = { x1 = 643, y1 = 27, z1 = 434, x2 = 666, y2 = 44, z2 = 463 }, size = { x = 6, y = 9, z = 6 },
  lane = { y = 19, z = 444, x1 = 638, x2 = 648 }, lift = { x = 645, z = 444 },
  docks = { { x = 643, y = 19, z = 445 }, { x = 644, y = 19, z = 445 }, { x = 645, y = 19, z = 445 },
    { x = 646, y = 19, z = 445 }, { x = 647, y = 19, z = 445 }, { x = 648, y = 19, z = 445 } },
  service = { x = 648, y = 19, z = 442 },
  nursery = { { x = 639, y = 20, z = 440 }, { x = 638, y = 20, z = 440 }, { x = 638, y = 19, z = 440 }, { x = 638, y = 19, z = 444 } } }
local BIRTH = { x = 639, y = 20, z = 440 }

local function cfg(b) return { role = "coordinator", sites = {}, zone = ZONE, births = b or { cap = 6 } } end

local function server(c)
  c = c or cfg()
  local state = C.upgradeState(C.newState())
  C.syncTasks(state, c)
  C.syncZone(state, c)
  local logged = {}
  local log = { info = function(_, s) logged[#logged + 1] = s end, warn = function(_, s) logged[#logged + 1] = s end,
    error = function(_, s) logged[#logged + 1] = s end }
  local srv = setmetatable({ cfg = c, state = state, log = log, logged = logged }, C.Server)
  return srv
end

local function miner(srv, id, pos) srv.state.workers[tostring(id)] = { id = id, role = "miner", site = "zone", pos = pos } end
local function birthJobs(srv)
  local n = 0
  for _, j in pairs(srv.state.jobs) do if j.kind == "birth" then n = n + 1 end end
  return n
end
-- the fabricator finishes the open auto birth (ok) with newborn `id`, which then stands in the birth cell
local function finish(srv, ok, id)
  local j = srv.state.jobs[srv.state.auto.last]
  j.status = ok and "done" or "failed"
  j.reason = (not ok) and "no route for minecraft:diamond" or nil
  if ok then srv.state.births[id] = { site = "zone", job = j.id, at = CLOCK } end
end

T.test("config: births validated (needs a zone, whole cap)", function()
  T.eq(C.validate(cfg({ cap = 6 })), nil)
  T.truthy(C.validate(cfg({ cap = 0 })))
  T.truthy(C.validate(cfg({ cap = 6, no_me = "yes" })))
  local c = cfg({ cap = 6 }); c.zone = nil; c.sites = { { id = "A", home = { x = 0, y = 0, z = 0 }, boxes = {} } }
  T.truthy(C.validate(c), "births without a zone")
end)

T.test("orders one birth at a time, waits for the newborn to leave the cell, stops at the cap", function()
  local srv = server()
  miner(srv, 5, ZONE.docks[1]); miner(srv, 9, ZONE.docks[2])
  local born = 100
  for round = 1, 4 do
    T.truthy(srv:autonomy(), "round " .. round .. " orders")
    T.eq(birthJobs(srv), round)
    T.eq(srv.state.jobs["auto-birth-" .. round].site, "zone")
    srv:autonomy()
    T.eq(birthJobs(srv), round, "no second order while one is under way")
    born = born + 1
    finish(srv, true, born)
    srv:autonomy()
    T.eq(birthJobs(srv), round, "newborn still in the cell")
    miner(srv, born, BIRTH) -- hello from the birth cell: still blocks
    srv:autonomy()
    T.eq(birthJobs(srv), round, "newborn said hello from the cell")
    miner(srv, born, ZONE.docks[7 - round]) -- reached its dock
  end
  T.eq(C.liveTurtles(srv.state), 6)
  srv:autonomy()
  T.eq(birthJobs(srv), 4, "cap reached")
  T.truthy(srv.state.auto.why:find("at the cap"), srv.state.auto.why)
end)

T.test("a reboot (state reload) never orders twice", function()
  local srv = server()
  miner(srv, 5, ZONE.docks[1])
  srv:autonomy()
  T.eq(birthJobs(srv), 1)
  -- reboot: same saved state, new server object; config jobs re-synced
  local saved = srv.state
  local srv2 = server()
  srv2.state = C.upgradeState(saved)
  C.syncJobs(srv2.state, srv2.cfg)
  srv2:autonomy()
  T.eq(birthJobs(srv2), 1)
  finish(srv2, true, 50); miner(srv2, 50, ZONE.docks[6])
  srv2:autonomy()
  T.eq(birthJobs(srv2), 2)
  T.truthy(srv2.state.jobs["auto-birth-2"], "ids continue from the saved counter")
end)

T.test("failures back off, then stop after max_failures", function()
  local srv = server(cfg({ cap = 6, backoff_s = 60, max_failures = 2 }))
  miner(srv, 5, ZONE.docks[1])
  srv:autonomy(); finish(srv, false)
  srv:autonomy()
  T.eq(srv.state.auto.fails, 1)
  T.eq(birthJobs(srv), 1, "backing off")
  CLOCK = CLOCK + 61000
  srv:autonomy()
  T.eq(birthJobs(srv), 2, "retry after the backoff")
  finish(srv, false)
  CLOCK = CLOCK + 61000
  srv:autonomy(); srv:autonomy()
  T.eq(birthJobs(srv), 2, "stopped")
  T.truthy(srv.state.auto.why:find("stopped after 2"), srv.state.auto.why)
end)

T.test("a success resets the failure count; a stuck newborn stops blocking after stuck_s", function()
  local srv = server(cfg({ cap = 6, backoff_s = 0, stuck_s = 300 }))
  miner(srv, 5, ZONE.docks[1])
  srv:autonomy(); finish(srv, false); srv:autonomy()
  T.eq(srv.state.auto.fails, 1)
  T.eq(birthJobs(srv), 2)
  finish(srv, true, 77); srv:autonomy()
  T.eq(srv.state.auto.fails, 0)
  T.eq(birthJobs(srv), 2, "newborn 77 never reported")
  CLOCK = CLOCK + 301000
  srv:autonomy()
  T.eq(birthJobs(srv), 3, "stuck newborn no longer blocks")
end)

T.test("no births when the zone has no more boxes than turtles", function()
  local srv = server()
  miner(srv, 5, ZONE.docks[1]); miner(srv, 9, ZONE.docks[2])
  local left = 0
  for _, t in pairs(srv.state.tasks) do
    if t.site == "zone" then left = left + 1; if left > 2 then t.status = "done" end end
  end
  srv:autonomy()
  T.eq(birthJobs(srv), 0)
end)

T.test("status shows the autonomy line", function()
  local srv = server()
  miner(srv, 5, ZONE.docks[1])
  srv:autonomy()
  T.truthy(C.statusText(srv.state, "x"):find("autonomy: 1 ordered"))
end)

T.test("no birth during the warm-up after a coordinator boot", function()
  local srv = server(cfg({ cap = 6, warmup_s = 60 }))
  srv.started = CLOCK
  srv:autonomy()
  T.eq(birthJobs(srv), 0)
  T.truthy(srv.state.auto.why:find("warming up"))
  CLOCK = CLOCK + 61000
  srv:autonomy()
  T.eq(birthJobs(srv), 1)
end)

os.epoch = realEpoch
