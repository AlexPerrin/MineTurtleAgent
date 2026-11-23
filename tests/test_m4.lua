-- M4: the colony builds its own AE2 grid column behind the fabricator (colony/lib/column.lua),
-- delivers requested items into it, and the coordinator moves the miners' service cell there.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")
local C = require("colony.coordinator")
local zonemod = require("colony.lib.zone")
local column = require("colony.lib.column")

print("m4 (grid column build, deliveries, service switch)")

local COAL, STONE = "minecraft:coal", "minecraft:stone"
local PARTS_ME = { ["minecraft:chest"] = 2, ["ae2:interface"] = 1, ["advancedperipherals:me_bridge"] = 1,
  ["ae2:chest"] = 1, ["ae2:item_storage_cell_4k"] = 1, ["ae2:crystal_resonance_generator"] = 1,
  [COAL] = 100, [STONE] = 64 }
local GRID = { fuel_coal = 32, fuel_target = "@south", refill_s = 100000 }
local BUILD = { id = "grid", item = "ae2:drive", n = 1, kind = "build_grid", why = "test" }
local REQ = { id = "req", item = STONE, n = 10, kind = "request", why = "test" }

-- Layout (facing north = -z): user's bridge (0,63,0), fabricator H (0,64,0), buffer chest
-- (0,64,-1), furnace (0,66,-1). The grid column behind (z = 1): fuel chest y63, S' y64,
-- interface y65, colony bridge y66, ME chest y67, generator y68. R = (0,66,0).
local BOOK = dofile("colony/lib/recipes.lua")
local function simRecipes(book)
  local r = {}
  for out, b in pairs(book) do
    if b.grid then r[#r + 1] = { grid = b.grid, out = out, n = b.n } end
  end
  return r
end

local function build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world.recipes = simRecipes(BOOK)
  if opts.colony then world.placed_grid = mockcc.newMEGrid({ items = opts.colony }) end
  local grid = mockcc.newMEGrid({ items = opts.me_items or PARTS_ME })
  mockcc.placeBridge(world, 0, 63, 0, grid)
  world:set(0, 64, -1, "minecraft:chest")
  mockcc.placeFurnace(world, 0, 66, -1)
  if opts.blocker then world:set(opts.blocker[1], opts.blocker[2], opts.blocker[3], STONE) end
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, grid = grid }
  env.gps = {
    sim:addGpsHost({ id = 11, x = -10, y = 90, z = -10 }), sim:addGpsHost({ id = 12, x = 25, y = 90, z = -10 }),
    sim:addGpsHost({ id = 13, x = -10, y = 90, z = 30 }), sim:addGpsHost({ id = 14, x = 5, y = 110, z = 8 }),
  }
  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, "0.4.0-m4")
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig({ jobs = opts.jobs or { BUILD, REQ } })))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = 500 })
  W.installCode(sim, f, "0.4.0-m4")
  sim:writeFile(f, "/colony/config.cfg", store.serialise({
    role = "fabricator", net = { coordinator = 10 }, me = { target = "@up" },
    fabricator = { buffer = "front", poll_s = 2, timeout_s = 900, grid = GRID },
  }))
  env.fab = f
  return env
end

local function boot(env)
  env.sim:boot(env.coord)
  env.sim:at(1, function() env.sim:boot(env.fab) end)
end

local function finished(env)
  local cs = W.load(env.coord, "coord")
  if not cs or not cs.jobs then return false end
  for _, id in ipairs(cs.job_order or {}) do
    local s = cs.jobs[id].status
    if s ~= "done" and s ~= "failed" then return false end
  end
  local fs_ = W.load(env.fab, "fab")
  return fs_ ~= nil and fs_.job == nil and #(fs_.outbox or {}) == 0
end

local function run(env, maxTime)
  local outcome = "timeout"
  env.sim:run({ max_time = maxTime or 6000, check_every = 5, ["until"] = function()
    if finished(env) then outcome = "finished"; return true end
    if env.fab.program_done and env.fab.on then outcome = "fabricator ended: " .. tostring(env.fab.error); return true end
    return false
  end })
  return outcome
end

local function at(env) local t = env.fab.turtle_state; return t.x .. "," .. t.y .. "," .. t.z .. "/" .. t.facing end
local function name(env, y) local b = env.world:get(0, y, 1); return b and b.name end
local function count(inv, item)
  local n = 0
  for _, s in pairs(inv.slots) do if s.name == item then n = n + s.count end end
  return n
end
local function held(env, item)
  return count(env.fab.turtle_state.inv, item) + count(env.world:get(0, 64, -1).inv, item)
end

local function checkBuilt(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.grid.status, "done", "build done (" .. tostring(cs.jobs.grid.reason) .. ")")
  T.eq(name(env, 63), "minecraft:chest", "fuel chest"); T.eq(name(env, 64), nil, "S' stays free")
  T.eq(name(env, 65), "ae2:interface", "interface"); T.eq(name(env, 66), "advancedperipherals:me_bridge", "bridge")
  T.eq(name(env, 67), "ae2:chest", "ME chest"); T.eq(name(env, 68), "ae2:crystal_resonance_generator", "generator")
  T.eq(name(env, 69), nil, "nothing placed twice (above the column)")
  T.truthy(count(env.world:get(0, 63, 1).inv, COAL) >= 32, "fuel chest coal (32 + idle refills)")
  T.eq(count(env.world:get(0, 67, 1).inv, "ae2:item_storage_cell_4k"), 1, "one cell in the ME chest")
  T.eq(at(env), "0,64,0/0", "fabricator home, facing north")
  T.eq(W.load(env.fab, "fab").grid_built, true, "fabricator knows the grid is built")
end

local function checkAll(env, outcome)
  checkBuilt(env, outcome)
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.req.status, "done", "request done (" .. tostring(cs.jobs.req.reason) .. ")")
  T.eq(cs.jobs.req.got, 10, "request got 10")
  T.eq(env.world.placed_grid:count(STONE), 10, "10 stone in the colony grid")
  T.eq(env.grid:count(STONE), 54, "10 stone left the user's ME")
  T.eq(held(env, STONE), 0, "none left on the fabricator")
end

T.test("blueprint parts: one of each block, coal and cells", function()
  local p = {}
  for _, it in ipairs(column.parts(GRID)) do p[it[1]] = it[2] end
  T.eq(p["minecraft:chest"], 1); T.eq(p[COAL], 32); T.eq(p["ae2:item_storage_cell_4k"], 1); T.eq(p["ae2:chest"], 1)
  T.eq(p["ae2:crystal_resonance_generator"], 1)
end)

T.test("fabricator builds the grid column and delivers a request into it", function()
  local env = build({ seed = 3, loss = 0.2, dup = 0.1, delay = { 0.05, 1.5 } })
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then
    local fsx = W.load(env.fab, "fab") or {}
    print("at", at(env), "away", tostring(fsx.away), "home_pos", fsx.home_pos and textutils and "" or tostring(fsx.home_pos and (fsx.home_pos.x .. "," .. fsx.home_pos.y .. "," .. fsx.home_pos.z)))
    local j = fsx.job
    if j and j.plan then for i, st in ipairs(j.plan) do print(i, st.op, st.item, st.n, i == j.step and "<- step" or "") end end
  end
  checkAll(env, outcome)
end)

T.test("an occupied target cell fails the build for good (never digs, never places elsewhere)", function()
  local env = build({ seed = 5, jobs = { BUILD }, blocker = { 0, 63, 1 } })
  boot(env)
  T.eq(run(env), "finished")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.grid.status, "failed")
  T.truthy(tostring(cs.jobs.grid.reason):find("holds minecraft:stone"), cs.jobs.grid.reason)
  T.eq(name(env, 63), STONE, "the blocker is still there")
  T.eq(at(env), "0,64,0/0", "home")
end)

local function crashSweep(label, opts, check)
  local clean = build(opts)
  boot(clean)
  T.eq(run(clean), "finished", "clean run")
  local total = clean.fab.ops
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / (opts.samples or 60)))
  local bad, n = {}, 0
  for a = 1, total, step do
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env.fab.crash_at, env.fab.crash_phase = a, phase
      boot(env)
      local outcome = run(env, 9000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
  end
  print(string.format("    (%s: %d fab ops, %d crash scenarios, %d wrong)", label, total, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any fabricator operation (build + request): exact column, exact delivery, home", function()
  crashSweep("m4", { seed = 7, samples = 120 }, checkAll)
end)

-- M4d: a request crafted from the colony's own stock (mined logs), nothing from the user's ME
local CHESTREQ = { id = "chest", item = "minecraft:chest", n = 1, kind = "request", why = "test" }
local LOG = "minecraft:oak_log"
local ME_ONE_CHEST = {}
for k, v in pairs(PARTS_ME) do ME_ONE_CHEST[k] = v end
ME_ONE_CHEST["minecraft:chest"] = 1 -- the fuel chest only: the requested chest must be crafted
local function checkColonyCraft(env, outcome)
  checkBuilt(env, outcome)
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.chest.status, "done", "chest request done (" .. tostring(cs.jobs.chest.reason) .. ")")
  local g = env.world.placed_grid
  T.eq(g:count("minecraft:chest"), 1, "the chest is in the colony grid")
  T.eq(g:count(LOG), 2, "2 of the 4 colony logs used")
  for _, e in ipairs(cs.me.log) do
    T.truthy(e.item ~= LOG and e.item ~= "minecraft:oak_planks", "nothing wood from the user's ME: " .. e.item)
  end
end

T.test("M4d: a request is crafted from the colony grid's own stock", function()
  local env = build({ seed = 9, jobs = { BUILD, CHESTREQ }, colony = { [LOG] = 4 }, me_items = ME_ONE_CHEST })
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then
    local fsx = W.load(env.fab, "fab") or {}
    print("at", at(env), "job", fsx.job and fsx.job.id)
    for k, v in pairs(env.fab.files) do if k:find("last_error") or k:find("log.txt") then print(k, v:sub(-1500)) end end
    print(table.concat(env.fab.out or {}, "\n", math.max(1, #(env.fab.out or {}) - 10)))
  end
  checkColonyCraft(env, outcome)
end)

T.test("M4d: crash at any fabricator operation (colony-stock request)", function()
  crashSweep("m4d", { seed = 11, samples = 80, jobs = { BUILD, CHESTREQ }, colony = { [LOG] = 4 }, me_items = ME_ONE_CHEST }, checkColonyCraft)
end)

-- ------------------------------------------------------------------ coordinator
local CLOCK = 1700000000000
local realEpoch = os.epoch

local ZONE = { box = { x1 = 643, y1 = 27, z1 = 434, x2 = 666, y2 = 44, z2 = 463 }, size = { x = 6, y = 9, z = 6 },
  lane = { y = 19, z = 444, x1 = 638, x2 = 648 }, lift = { x = 645, z = 444 },
  docks = { { x = 643, y = 19, z = 445 }, { x = 644, y = 19, z = 445 } },
  service = { x = 648, y = 19, z = 442 },
  nursery = { { x = 639, y = 20, z = 440 }, { x = 638, y = 20, z = 440 }, { x = 638, y = 19, z = 440 }, { x = 638, y = 19, z = 444 } } }
local NEW = { x = 639, y = 19, z = 443 }

local function zcopy()
  local z = {}
  for k, v in pairs(ZONE) do z[k] = v end
  return z
end
local function ccfg(g) return { role = "coordinator", sites = {}, zone = zcopy(), grid = g or { service = NEW } } end
local function server(c)
  c = c or ccfg()
  local state = C.upgradeState(C.newState())
  C.syncTasks(state, c); C.syncZone(state, c)
  local log = { info = function() end, warn = function() end, error = function() end }
  return setmetatable({ cfg = c, state = state, log = log }, C.Server)
end
local function gridJobs(srv)
  local n = 0
  for _, j in pairs(srv.state.jobs) do if j.kind == "build_grid" then n = n + 1 end end
  return n
end

T.test("config: grid validated (service must be a valid service cell)", function()
  T.eq(C.validate(ccfg()), nil)
  T.truthy(C.validate(ccfg({ service = { x = 639, y = 20, z = 443 } })), "not on the lane level")
  T.truthy(C.validate(ccfg({ service = { x = 639, y = 19, z = 444 } })), "on the lane")
  local c = ccfg(); c.zone = nil; c.sites = { { id = "A", home = { x = 0, y = 0, z = 0 }, boxes = {} } }
  T.truthy(C.validate(c), "grid without a zone")
end)

T.test("grid build ordered once; done -> the service cell moves, the old one stays a hub leg", function()
  os.epoch = function() return CLOCK end
  local srv = server()
  T.truthy(srv:gridAutonomy())
  srv:gridAutonomy()
  T.eq(gridJobs(srv), 1, "one build at a time")
  srv.state.jobs["grid-build-1"].status = "done"
  T.truthy(srv:gridAutonomy())
  T.truthy(srv.state.grid.built, "built")
  T.truthy(zonemod.same(srv.cfg.zone.service, NEW), "service moved")
  T.truthy(zonemod.same(srv.cfg.zone.service_old, ZONE.service), "old service kept")
  srv:gridAutonomy()
  T.eq(gridJobs(srv), 1, "never ordered again")
  -- routes: to the new service from a dock; from the old service cell back to a dock
  local pts, rerr = zonemod.route(srv.cfg.zone, { finished = {} }, ZONE.docks[1], { kind = "service" })
  T.truthy(pts, "a route to the new service: " .. tostring(rerr))
  T.truthy(zonemod.same(pts[#pts], NEW), "ends at the new service")
  local back = zonemod.route(srv.cfg.zone, { finished = {} }, ZONE.service, { kind = "dock", i = 1 })
  T.truthy(back, "from the old service cell back to a dock")
  T.truthy(zonemod.onHub(srv.cfg.zone, ZONE.service), "the old service cell is still a hub line")
  -- reboot: the saved state re-applies the switch to a fresh config
  local c2 = ccfg()
  C.applyGrid(srv.state, c2)
  T.truthy(zonemod.same(c2.zone.service, NEW), "re-applied after a reboot")
  T.truthy(C.statusText(srv.state, "x"):find("grid: built"))
  os.epoch = realEpoch
end)

T.test("a failed grid build backs off, then stops", function()
  os.epoch = function() return CLOCK end
  local srv = server(ccfg({ service = NEW, backoff_s = 60, max_failures = 2 }))
  srv:gridAutonomy()
  srv.state.jobs["grid-build-1"].status = "failed"
  srv:gridAutonomy(); srv:gridAutonomy()
  T.eq(gridJobs(srv), 1, "backing off")
  CLOCK = CLOCK + 61000
  srv:gridAutonomy()
  T.eq(gridJobs(srv), 2, "retry")
  srv.state.jobs["grid-build-2"].status = "failed"
  srv:gridAutonomy()
  CLOCK = CLOCK + 61000
  srv:gridAutonomy()
  T.eq(gridJobs(srv), 2, "stopped after 2")
  T.truthy(not srv.cfg.zone.service_old, "no switch")
  os.epoch = realEpoch
end)

return T
