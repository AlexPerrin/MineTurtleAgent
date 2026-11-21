-- M3a: ME link (AP me_bridge adapter), craft() routing (stock -> ME autocraft ->
-- turtle recipe book), the fabricator role and the ME withdrawal ledger.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")

print("m3a (ME bridge, craft(), fabricator, ME ledger)")

local IRON, RAW, PEARL = "minecraft:iron_ingot", "minecraft:raw_iron", "minecraft:ender_pearl"
local LOG, PLANK, STICK = "minecraft:oak_log", "minecraft:oak_planks", "minecraft:stick"

-- the test recipe book (also the sim's crafting recipes); the real book is generated in M3b
local BOOK = {
  [PLANK] = { grid = { LOG, false, false, false, false, false, false, false, false }, n = 4 },
  [STICK] = { grid = { PLANK, false, false, PLANK, false, false, false, false, false }, n = 4 },
}
local function simRecipes(book)
  local r = {}
  for out, b in pairs(book) do r[#r + 1] = { grid = b.grid, out = out, n = b.n } end
  return r
end

local ACCEPT_JOBS = {
  { id = "m3a-iron", item = IRON, n = 4, why = "M3a acceptance: iron" },
  { id = "m3a-pearl", item = PEARL, n = 1, why = "M3a acceptance: pearl" },
}

-- coordinator (id 10) + fabricator turtle (id 20) standing on the ME bridge, buffer
-- chest in front (north). opts: seed, loss, dup, delay, jobs, items, patterns, book
local function build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world.recipes = simRecipes(BOOK)
  local grid = mockcc.newMEGrid({
    items = opts.items or { [IRON] = 2, [RAW] = 50, [PEARL] = 3, [LOG] = 10, ["minecraft:cobblestone"] = 500 },
    patterns = opts.patterns or { [IRON] = { n = 1, inputs = { [RAW] = 1 }, time = 2 } },
  })
  mockcc.placeBridge(world, 0, 63, 0, grid)
  world:set(0, 64, -1, "minecraft:chest") -- buffer chest, in front of the fabricator
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, grid = grid, workers = {} }
  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, "0.3.0-m3a")
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig({ jobs = opts.jobs or ACCEPT_JOBS })))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = 0 })
  W.installCode(sim, f, "0.3.0-m3a")
  sim:writeFile(f, "/colony/config.cfg", store.serialise({
    role = "fabricator", net = { coordinator = 10 }, me = { target = "@up" },
    fabricator = { buffer = "front", poll_s = 2, timeout_s = opts.timeout_s or 900 },
  }))
  if opts.book then
    -- tests only: put the test book on the fabricator's disk in place of the empty one
    sim:writeFile(f, "/colony/lib/recipes.lua", "return " .. store.serialise(opts.book))
  end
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
  env.sim:run({ max_time = maxTime or 4000, check_every = 5, ["until"] = function()
    if finished(env) then outcome = "finished"; return true end
    if env.fab.program_done and env.fab.on then outcome = "fabricator ended: " .. tostring(env.fab.error); return true end
    if env.coord.program_done and env.coord.on then outcome = "coordinator ended"; return true end
    return false
  end })
  return outcome
end

-- items held by the fabricator (turtle + buffer chest)
local function held(env)
  local r = {}
  for _, s in pairs(env.fab.turtle_state.inv.slots) do r[s.name] = (r[s.name] or 0) + s.count end
  for _, s in pairs(env.world:get(0, 64, -1).inv.slots) do r[s.name] = (r[s.name] or 0) + s.count end
  return r
end

local function checkAcceptance(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs["m3a-iron"].status, "done", "iron job done (" .. tostring(cs.jobs["m3a-iron"].reason) .. ")")
  T.eq(cs.jobs["m3a-pearl"].status, "done", "pearl job done (" .. tostring(cs.jobs["m3a-pearl"].reason) .. ")")
  local h = held(env)
  T.eq(h[IRON], 4, "4 iron ingots in the fabricator")
  T.eq(h[PEARL], 1, "1 ender pearl in the fabricator")
  -- conservation: the ME gave exactly what arrived (2 stored + 2 crafted from 2 raw iron)
  T.eq(env.grid:count(IRON), 0, "ME iron left")
  T.eq(env.grid:count(RAW), 48, "ME raw iron left (2 used by the autocraft)")
  T.eq(env.grid:count(PEARL), 2, "ME pearls left")
  T.eq(cs.me.out[IRON], 4, "ledger: 4 iron out")
  T.eq(cs.me.out[PEARL], 1, "ledger: 1 pearl out")
  local whys = {}
  for _, e in ipairs(cs.me.log) do whys[e.item] = e end
  T.eq(whys[IRON].why, "M3a acceptance: iron", "iron entry has its reason")
  T.eq(whys[IRON].route, "autocraft", "iron came through an ME autocraft")
  T.eq(whys[PEARL].why, "M3a acceptance: pearl", "pearl entry has its reason")
  T.eq(whys[PEARL].route, "stock", "pearl came from stock")
  T.eq(#cs.me.log, 2, "exactly two ledger entries")
end

-- ---------------------------------------------------------------- adapter
T.test("adapter: target strings, argument order, getItem nil vs error", function()
  local env = build()
  local out = {}
  env.sim:boot(env.fab, function(e)
    local mb = e.require("colony.lib.mebridge")
    out.t1 = mb.normTarget("up")
    out.t2 = mb.normTarget("@North")
    out.t3, out.e3 = mb.normTarget("sideways")
    local b = mb.new({ target = "@up" })
    out.online = b:online()
    out.s1, out.c1 = b:stock(IRON)
    out.s2, out.c2 = b:stock("minecraft:diamond")   -- valid id, none, no pattern: plain nil
    out.s3, out.e4 = b:stock("not_an_id")           -- ITEM_NOT_FOUND
    out.moved = b:export("minecraft:cobblestone", 70) -- into the turtle on top
    out.back = b:import("minecraft:cobblestone", 6)
    out.ok5, out.e5 = mb.new({ target = "@west" }):export("minecraft:cobblestone", 1) -- nothing there
  end)
  env.sim:run({ max_time = 30 })
  T.eq(out.t1, "@up", "bare direction gets @"); T.eq(out.t2, "@north", "case folded")
  T.eq(out.t3, nil, "non-direction refused"); T.truthy(out.e3, "with a reason")
  T.eq(out.online, true, "online")
  T.eq(out.s1, 2, "iron stock"); T.eq(out.c1, true, "iron craftable")
  T.eq(out.s2, 0, "absent item = 0"); T.eq(out.c2, false, "not craftable")
  T.eq(out.s3, nil, "unknown id is an error"); T.eq(out.e4, "ITEM_NOT_FOUND", "error string")
  T.eq(out.moved, 70, "exported 70 into the turtle"); T.eq(out.back, 6, "imported 6 back")
  T.eq(held(env)["minecraft:cobblestone"], 64, "turtle holds 64")
  T.eq(out.ok5, nil, "export to an empty side fails"); T.truthy(tostring(out.e5):find("INVENTORY_NOT_FOUND"), "with AP's status")
end)

T.test("mecheck (the in-game adapter check) finds @up and leaves the ME as it was", function()
  local env = build()
  env.sim:boot(env.fab, "/colony/mecheck.lua")
  env.sim:run({ max_time = 60 })
  local txt = env.fab.files["colony/mecheck.txt"] or ""
  T.truthy(txt:find('RESULT: OK. Put me = { target = "@up" }', 1, true), "result line:\n" .. txt)
  T.truthy(txt:find("bridge on side bottom", 1, true), "bridge side")
  T.eq(env.grid:count("minecraft:cobblestone"), 500, "cobblestone back in the ME")
  T.eq(held(env)["minecraft:cobblestone"], nil, "turtle holds none")
end)

-- ------------------------------------------------------------- acceptance
T.test("M3a acceptance: coordinator asks for 4 iron + 1 pearl; both arrive; ledger has both with reasons", function()
  local env = build({ seed = 1 })
  boot(env)
  local outcome = run(env)
  checkAcceptance(env, outcome)
  env.sim:run({ max_time = env.sim.now + 15 }) -- let the coordinator rewrite status.txt (every 10 s)
  local st = env.coord.files["colony/status.txt"]
  T.truthy(st and st:find("m3a-iron done 4 x minecraft:iron_ingot", 1, true), "status shows the job")
  T.truthy(st and st:find("minecraft:ender_pearl 1 / 0", 1, true), "status shows the ME totals")
  print(string.format("    (finished at sim time %.0f s; fabricator ops %d)", env.sim.now, env.fab.ops))
end)

T.test("turtle recipe book: 8 sticks from logs (ME has no planks/sticks/patterns); only logs leave the ME", function()
  local env = build({ seed = 3, book = BOOK, jobs = { { id = "sticks", item = STICK, n = 8, why = "test sticks" } } })
  boot(env)
  local outcome = run(env)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.sticks.status, "done", "job done (" .. tostring(cs.jobs.sticks.reason) .. ")")
  local h = held(env)
  T.eq(h[STICK], 8, "8 sticks")
  T.eq(h[PLANK] or 0, 0, "no planks left over (1 log = 4 planks = 8 sticks)")
  T.eq(env.grid:count(LOG), 9, "one log taken")
  T.eq(cs.me.out[LOG], 1, "ledger: 1 log out"); T.eq(cs.me.out[STICK], nil, "sticks were not withdrawn")
  T.eq(next(env.world:get(0, 64, -1).inv.slots), nil, "buffer chest empty at the end")
end)

T.test("turtle crafting parks unrelated items in the buffer and takes them back", function()
  local env = build({ seed = 4, book = BOOK, jobs = {
    { id = "cobble", item = "minecraft:cobblestone", n = 100, why = "clutter" },
    { id = "sticks", item = STICK, n = 4, why = "test sticks" } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local h = held(env)
  T.eq(h["minecraft:cobblestone"], 100, "cobblestone kept"); T.eq(h[STICK], 4, "4 sticks")
  T.eq(h[PLANK], 2, "2 planks spare")
  T.eq(next(env.world:get(0, 64, -1).inv.slots), nil, "buffer chest empty at the end")
end)

T.test("no route: the job fails with a reason; the colony goes on", function()
  local env = build({ seed = 5, jobs = { { id = "x", item = "minecraft:nether_star", n = 1, why = "impossible" },
    { id = "m3a-pearl", item = PEARL, n = 1, why = "after" } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.x.status, "failed", "failed")
  T.truthy(tostring(cs.jobs.x.reason):find("no route", 1, true), "reason: " .. tostring(cs.jobs.x.reason))
  T.eq(cs.jobs["m3a-pearl"].status, "done", "next job done")
  T.eq(cs.me.out["minecraft:nether_star"], nil, "nothing logged for the failed job")
end)

T.test("ME offline for 60 s mid-job: the fabricator waits and finishes", function()
  local env = build({ seed = 6 })
  boot(env)
  env.sim:at(3, function() env.grid.online = false end)
  env.sim:at(63, function() env.grid.online = true end)
  checkAcceptance(env, run(env))
end)

T.test("an ME autocraft that fails (missing items) ends the job as failed after its tries", function()
  local env = build({ seed = 7, items = { [IRON] = 0, [RAW] = 0, [PEARL] = 3 },
    jobs = { { id = "m3a-iron", item = IRON, n = 4, why = "no raw iron" } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs["m3a-iron"].status, "failed", "failed")
  T.truthy(tostring(cs.jobs["m3a-iron"].reason):find("did not deliver", 1, true), "reason: " .. tostring(cs.jobs["m3a-iron"].reason))
end)

T.test("lossy network (20% loss, 10% dup, delays) and a coordinator reboot: same result", function()
  local env = build({ seed = 8, loss = 0.2, dup = 0.1, delay = { 0, 1.5 } })
  boot(env)
  env.sim:at(20, function() env.sim:reboot(env.coord) end)
  checkAcceptance(env, run(env, 8000))
end)

-- --------------------------------------------------------- crash injection
local function crashSweep(label, opts, check, who)
  who = who or "fab"
  local clean = build(opts)
  boot(clean)
  T.eq(run(clean), "finished", "clean run")
  local total = clean[who].ops
  local step = tonumber(os.getenv("EXHAUSTIVE") and 1 or (opts.step or 3))
  local bad, n = {}, 0
  for at = 1, total, step do
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env[who].crash_at, env[who].crash_phase = at, phase
      boot(env)
      local outcome = run(env, 6000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, at, tostring(err)) end
    end
  end
  print(string.format("    (%s: %d %s ops, %d crash scenarios, %d wrong)", label, total, who, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

-- T.eq/T.truthy raise on failure, so a check can be used inside pcall as is
local function strict(check) return check end

T.test("crash at any fabricator operation (ME stock + autocraft): exact items, ledger counted once", function()
  crashSweep("acceptance", { seed = 9 }, strict(checkAcceptance))
end)

T.test("crash at any fabricator operation (turtle crafting): 8 sticks, 1 log, buffer empty", function()
  crashSweep("book", { seed = 10, book = BOOK, jobs = { { id = "sticks", item = STICK, n = 8, why = "t" } } },
    strict(function(env, outcome)
      T.eq(outcome, "finished", "outcome")
      local cs = W.load(env.coord, "coord")
      T.eq(cs.jobs.sticks.status, "done", "done")
      T.eq(held(env)[STICK], 8, "8 sticks")
      T.eq(env.grid:count(LOG), 9, "one log taken")
      T.eq(cs.me.out[LOG], 1, "ledger 1 log")
      T.eq(next(env.world:get(0, 64, -1).inv.slots), nil, "buffer empty")
    end))
end)

T.test("crash at any coordinator operation: jobs done once, ledger counted once", function()
  crashSweep("coordinator", { seed = 11, step = 7 }, checkAcceptance, "coord")
end)

return T
