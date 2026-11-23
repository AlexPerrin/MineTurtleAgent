-- M5: the machine column (colony/lib/mek.lua): the fabricator builds a metallurgic infuser and a
-- Galore generator, then an enrichment chamber from the infuser's own steel and circuits;
-- machine steps (Mekanism side modes switched through the CC peripheral); ore-hammer doubling
-- (tool cells); top-up requests; the coordinator's machine and stock loops.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")
local C = require("colony.coordinator")

print("m5 (machine column, machine steps, ore hammer, standing orders)")

local COAL, STONE = "minecraft:coal", "minecraft:stone"
local INFUSER, CHAMBER, GEN = "mekanism:metallurgic_infuser", "mekanism:enrichment_chamber", "generatorgalore:diamond_generator"
local STEEL, IRON, RAW_IRON = "alltheores:steel_ingot", "minecraft:iron_ingot", "minecraft:raw_iron"
local HAMMER = "alltheores:copper_ore_hammer"
local GRID_PARTS = { ["minecraft:chest"] = 2, ["ae2:interface"] = 1, ["advancedperipherals:me_bridge"] = 1,
  ["ae2:chest"] = 1, ["ae2:item_storage_cell_4k"] = 1, ["ae2:crystal_resonance_generator"] = 1, [COAL] = 200 }
local GRID = { fuel_coal = 32, fuel_target = "@south", refill_s = 100000 }
local BUILD = { id = "grid", item = "ae2:drive", n = 1, kind = "build_grid", why = "test" }
local MACH1 = { id = "mach1", item = INFUSER, n = 1, kind = "build_machines", stage = 1, why = "test" }
local MACH2 = { id = "mach2", item = CHAMBER, n = 1, kind = "build_machines", stage = 2, why = "test" }

-- the book as the sim's recipes: every grid route; tools; furnace and machine recipes
local BOOK = dofile("colony/lib/recipes.lua")
local function first(v) if type(v) == "table" then return v[1] end return v end
local function routes(b) if b.grid or b.smelt or b.mek then return { b } end return b end
local function simWorld()
  local world = mockcc.newWorld()
  local rec, smelts, mek = {}, {}, { infuser = {}, chamber = {} }
  for out, b in pairs(BOOK) do
    for _, r in ipairs(routes(b)) do
      if r.grid then rec[#rec + 1] = { grid = r.grid, out = out, n = r.n } end
      if r.smelt then
        for _, i in ipairs(type(r.smelt) == "table" and r.smelt or { r.smelt }) do smelts[i] = out end
      end
      if r.mek then
        mek[r.mek][first(r.input)] = { n_in = r.n_in, out = out, n_out = r.n, chem = r.chem, amount = r.amount }
      end
    end
  end
  world.recipes, world.smelts, world.mek_recipes = rec, smelts, mek
  world.mek_chem = { [COAL] = { "mekanism:carbon", 10 }, ["minecraft:charcoal"] = { "mekanism:carbon", 20 },
    ["minecraft:redstone"] = { "mekanism:redstone", 10 } }
  world.tools = { [HAMMER] = 64 }
  mockcc.MAXSTACK[HAMMER] = 1
  return world
end

-- Layout as test_m4 (facing north = -z): user's bridge (0,63,0), fabricator H (0,64,0), buffer
-- chest (0,64,-1), furnace (0,66,-1); grid column behind (z = 1). Machine column in front of the
-- shaft (z = -1): infuser y68 (dy 4), generator y69 (dy 5), chamber y70 (dy 6).
local function build(opts)
  local world = simWorld()
  if opts.colony then world.placed_grid = mockcc.newMEGrid({ items = opts.colony }) end
  local items = {}
  for k, v in pairs(GRID_PARTS) do items[k] = v end
  for k, v in pairs(opts.me or {}) do items[k] = v end
  local grid = mockcc.newMEGrid({ items = items })
  mockcc.placeBridge(world, 0, 63, 0, grid)
  world:set(0, 64, -1, "minecraft:chest")
  mockcc.placeFurnace(world, 0, 66, -1)
  if opts.blocker then world:set(opts.blocker[1], opts.blocker[2], opts.blocker[3], STONE) end
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, grid = grid }
  sim:addGpsHost({ id = 11, x = -10, y = 90, z = -10 }); sim:addGpsHost({ id = 12, x = 25, y = 90, z = -10 })
  sim:addGpsHost({ id = 13, x = -10, y = 90, z = 30 }); sim:addGpsHost({ id = 14, x = 5, y = 110, z = 8 })
  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, "0.5.0-m5")
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig({ jobs = opts.jobs })))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = 500 })
  W.installCode(sim, f, "0.5.0-m5")
  sim:writeFile(f, "/colony/config.cfg", store.serialise({
    role = "fabricator", net = { coordinator = 10 }, me = { target = "@up" },
    fabricator = { buffer = "front", poll_s = 2, timeout_s = 900, grid = GRID, machines = {} },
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
  env.sim:run({ max_time = maxTime or 20000, check_every = 5, ["until"] = function()
    if finished(env) then outcome = "finished"; return true end
    if env.fab.program_done and env.fab.on then outcome = "fabricator ended: " .. tostring(env.fab.error); return true end
    return false
  end })
  return outcome
end

local function at(env) local t = env.fab.turtle_state; return t.x .. "," .. t.y .. "," .. t.z .. "/" .. t.facing end
local function blk(env, y, z) return env.world:get(0, y, z or -1) end
local function name(env, y, z) local b = blk(env, y, z); return b and b.name end

local function diagnose(env, outcome)
  if outcome == "finished" then return end
  local fsx = W.load(env.fab, "fab") or {}
  print("    at", at(env), "outcome", outcome, "job", fsx.job and fsx.job.id)
  local j = fsx.job
  if j and j.plan then for i, st in ipairs(j.plan) do print("     ", i, st.op, st.item, st.n, i == j.step and "<- step" or "") end end
  local log = env.fab.files["/colony/log.txt"] or env.fab.files["colony/log.txt"] or ""
  print(log:sub(-1500))
end

-- ------------------------------------------------------------ machines + steel
-- The user's ME (stopgap) has the plain materials; the infuser, casing, circuits, steel and
-- chamber are all made by the colony. The generator comes from the ME (its tier chain is
-- plain 3x3 crafting, tested by the planner test below).
local MACH_ME = { [GEN] = 1, [IRON] = 20, ["minecraft:cobblestone"] = 16, ["minecraft:redstone"] = 20,
  ["alltheores:osmium_ingot"] = 4, ["minecraft:sand"] = 4 }
local STEELREQ = { id = "steel", item = STEEL, n = 2, kind = "request", why = "test" }

local function checkMachines(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  for _, id in ipairs({ "grid", "mach1", "mach2", "steel" }) do
    T.eq(cs.jobs[id].status, "done", id .. " done (" .. tostring(cs.jobs[id].reason) .. ")")
  end
  T.eq(name(env, 68), INFUSER, "infuser at dy 4"); T.eq(blk(env, 68).mek.facing, 0, "infuser faces north")
  T.eq(name(env, 69), GEN, "generator at dy 5")
  T.eq(name(env, 70), CHAMBER, "chamber at dy 6"); T.eq(blk(env, 70).mek.facing, 0, "chamber faces north")
  T.eq(name(env, 71), nil, "nothing above the column")
  T.eq(name(env, 67), nil, "E (furnace load cell) still air")
  T.eq(env.world.placed_grid:count(STEEL), 2, "2 steel in the colony grid")
  T.eq(W.load(env.fab, "fab").machines.chamber, true, "fabricator knows the chamber exists")
  T.truthy(blk(env, 69).gen.burned and blk(env, 69).gen.burned > 0, "the generator burned coal")
  T.eq(at(env), "0,64,0/0", "fabricator home, facing north")
  -- the infuser made: 4+2 enriched iron, 4+2 steel dust, 2 circuits
  T.eq(blk(env, 68).mek.made, 14, "infuser operations")
  for _, e in ipairs(cs.me.log) do
    T.truthy(e.item ~= STEEL and e.item ~= "mekanism:basic_control_circuit" and e.item ~= INFUSER and e.item ~= CHAMBER,
      "made by the colony, not taken from the ME: " .. e.item)
  end
end

T.test("fabricator builds the machine column (infuser + generator, then the chamber) and makes steel", function()
  local env = build({ seed = 3, loss = 0.1, dup = 0.05, delay = { 0.05, 1.0 }, me = MACH_ME,
    jobs = { BUILD, MACH1, MACH2, STEELREQ } })
  boot(env)
  local outcome = run(env)
  diagnose(env, outcome)
  checkMachines(env, outcome)
end)

T.test("a machine cell already holding something else fails the build for good", function()
  local env = build({ seed = 5, me = MACH_ME, jobs = { BUILD, MACH1 }, blocker = { 0, 68, -1 } })
  boot(env)
  T.eq(run(env), "finished")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.mach1.status, "failed")
  T.truthy(tostring(cs.jobs.mach1.reason):find("holds minecraft:stone"), cs.jobs.mach1.reason)
  T.eq(name(env, 68), STONE, "the blocker is still there")
  T.eq(name(env, 69), nil, "nothing placed elsewhere")
  T.eq(at(env), "0,64,0/0", "home")
end)

T.test("machine routes are not planned before the machine exists", function()
  local env = build({ seed = 6, me = { [IRON] = 4 }, jobs = { BUILD, STEELREQ } })
  boot(env)
  T.eq(run(env), "finished")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.steel.status, "failed")
  T.truthy(tostring(cs.jobs.steel.reason):find("no infuser built yet"), cs.jobs.steel.reason)
end)

local function crashSweep(label, opts, check)
  local clean = build(opts)
  boot(clean)
  local o = run(clean)
  diagnose(clean, o)
  T.eq(o, "finished", "clean run")
  local total = clean.fab.ops
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / (opts.samples or 60)))
  local bad, n = {}, 0
  -- SHARD=i/k: only every k-th crash point, from the i-th (split an EXHAUSTIVE run over processes)
  local si, sk = (os.getenv("SHARD") or ""):match("^(%d+)/(%d+)$")
  si, sk = tonumber(si), tonumber(sk)
  for a = 1, total, step do
    if sk and math.floor((a - 1) / step) % sk ~= si then goto continue end
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env.fab.crash_at, env.fab.crash_phase = a, phase
      boot(env)
      local outcome = run(env, 30000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
    ::continue::
  end
  print(string.format("    (%s: %d fab ops, %d crash scenarios, %d wrong)", label, total, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any fabricator operation (machine column build + steel)", function()
  crashSweep("m5 machines", { seed = 7, samples = tonumber(os.getenv("SAMPLES") or "") or 100, me = MACH_ME,
    jobs = { BUILD, MACH1, MACH2, STEELREQ } }, function(env, outcome)
      checkMachines(env, outcome)
    end)
end)

-- ------------------------------------------------------------------ ore hammer
local IRONREQ = { id = "iron", item = IRON, n = 10, kind = "request", why = "test" }
local function checkHammer(env, outcome, raw_left)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.iron.status, "done", "iron request done (" .. tostring(cs.jobs.iron.reason) .. ")")
  T.eq(env.world.placed_grid:count(IRON), 10, "10 iron in the colony grid")
  T.eq(env.grid:count(RAW_IRON), raw_left, "5 raw iron doubled (2 dust each)")
end

T.test("ore hammer: 5 raw iron -> 10 dust -> 10 iron ingots (the hammer is a tool, not consumed)", function()
  local env = build({ seed = 8, me = { [RAW_IRON] = 20, [HAMMER] = 1 }, jobs = { BUILD, IRONREQ } })
  boot(env)
  local outcome = run(env)
  diagnose(env, outcome)
  checkHammer(env, outcome, 15)
  local n = 0
  for _, s in pairs(env.fab.turtle_state.inv.slots) do if s.name == HAMMER then n = n + 1 end end
  for _, s in pairs(env.world:get(0, 64, -1).inv.slots) do if s.name == HAMMER then n = n + 1 end end
  T.eq(n, 1, "the hammer is still there")
end)

T.test("ore hammer crafted from raw copper (the recipe loop through copper dust falls back to smelting)", function()
  local env = build({ seed = 9, me = { [RAW_IRON] = 20, ["minecraft:raw_copper"] = 18, ["minecraft:stick"] = 3 },
    jobs = { BUILD, IRONREQ } })
  boot(env)
  local outcome = run(env)
  diagnose(env, outcome)
  checkHammer(env, outcome, 15)
  T.eq(env.grid:count("minecraft:raw_copper"), 0, "18 raw copper -> 2 copper blocks -> the hammer")
end)

T.test("crash at any fabricator operation (hammer doubling)", function()
  crashSweep("m5 hammer", { seed = 12, samples = 60, me = { [RAW_IRON] = 20, [HAMMER] = 1 }, jobs = { BUILD, IRONREQ } },
    function(env, outcome) checkHammer(env, outcome, 15) end)
end)

-- ------------------------------------------------------------------ top-up request
T.test("top-up request: only the difference is made (never taken from the user's ME as is) and delivered", function()
  local TOP = { id = "top", item = STONE, n = 10, kind = "request", topup = true, why = "test" }
  local TOP2 = { id = "top2", item = STONE, n = 4, kind = "request", topup = true, why = "test" }
  local env = build({ seed = 10, me = { [STONE] = 64, ["minecraft:cobblestone"] = 10 }, colony = { [STONE] = 4 },
    jobs = { BUILD, TOP, TOP2 } })
  boot(env)
  T.eq(run(env), "finished")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.top.status, "done", tostring(cs.jobs.top.reason)); T.eq(cs.jobs.top.got, 6, "6 delivered")
  T.eq(cs.jobs.top2.status, "done"); T.eq(cs.jobs.top2.got, 0, "already at the target")
  T.eq(env.world.placed_grid:count(STONE), 10, "the colony grid holds the target")
  T.eq(env.grid:count(STONE), 64, "the user's stone is untouched")
  T.eq(env.grid:count("minecraft:cobblestone"), 4, "6 cobblestone smelted instead")
end)

-- ------------------------------------------------------------------ planner only
T.test("planner: the generator tier chain is plain 3x3 crafting from metals, diamonds and redstone", function()
  local r = BOOK[GEN]
  T.truthy(r.grid, "diamond generator is a grid recipe")
  local seen, chain = {}, { GEN, "generatorgalore:gold_generator", "generatorgalore:iron_generator", "generatorgalore:copper_generator" }
  for _, g in ipairs(chain) do
    T.truthy(BOOK[g] and BOOK[g].grid, g .. " in the book")
    for _, c in ipairs(BOOK[g].grid) do if c then seen[first(c)] = true end end
  end
  for _, need in ipairs({ "minecraft:diamond", "minecraft:gold_ingot", IRON, "minecraft:copper_ingot",
    "minecraft:redstone_block", "minecraft:furnace" }) do
    T.truthy(seen[need], "uses " .. need)
  end
end)

-- ------------------------------------------------------------------ coordinator
local CLOCK = 1700000000000
local realEpoch = os.epoch
local ZONE = { box = { x1 = 643, y1 = 27, z1 = 434, x2 = 666, y2 = 44, z2 = 463 }, size = { x = 6, y = 9, z = 6 },
  lane = { y = 19, z = 444, x1 = 638, x2 = 648 }, lift = { x = 645, z = 444 },
  docks = { { x = 643, y = 19, z = 445 }, { x = 644, y = 19, z = 445 } },
  service = { x = 648, y = 19, z = 442 },
  nursery = { { x = 639, y = 20, z = 440 }, { x = 638, y = 20, z = 440 }, { x = 638, y = 19, z = 440 }, { x = 638, y = 19, z = 444 } } }
local function ccfg(extra)
  local z = {}
  for k, v in pairs(ZONE) do z[k] = v end
  local c = { role = "coordinator", sites = {}, zone = z, grid = { service = { x = 639, y = 19, z = 443 } } }
  for k, v in pairs(extra or {}) do c[k] = v end
  return c
end
local function server(c)
  local state = C.upgradeState(C.newState())
  C.syncTasks(state, c); C.syncZone(state, c)
  local log = { info = function() end, warn = function() end, error = function() end }
  return setmetatable({ cfg = c, state = state, log = log }, C.Server)
end
local function kinds(srv, kind)
  local r = {}
  for _, id in ipairs(srv.state.job_order) do
    local j = srv.state.jobs[id]
    if j.kind == kind then r[#r + 1] = j end
  end
  return r
end

T.test("config: machines and stock validated", function()
  T.eq(C.validate(ccfg({ machines = {}, stock = { items = { [STEEL] = 64 } } })), nil)
  T.truthy(C.validate(ccfg({ stock = { items = { [STEEL] = 0 } } })), "target 0")
  T.truthy(C.validate(ccfg({ stock = { items = { steel = 5 } } })), "not an id")
  T.truthy(C.validate(ccfg({ stock = { [STEEL] = 5 } })), "items missing")
  local c = ccfg({ machines = {} }); c.grid = nil
  T.truthy(C.validate(c), "machines without a grid")
  T.truthy(C.validate(ccfg({ jobs = { { id = "x", item = STONE, n = 1, topup = true } } })), "topup on a craft job")
end)

T.test("machine stages ordered after the grid, one at a time; a failure backs off", function()
  os.epoch = function() return CLOCK end
  local srv = server(ccfg({ machines = { backoff_s = 60 } }))
  T.eq(srv:machinesAutonomy(), false, "waits for the grid")
  srv.state.grid.built = CLOCK
  T.truthy(srv:machinesAutonomy())
  srv:machinesAutonomy()
  local js = kinds(srv, "build_machines")
  T.eq(#js, 1, "one at a time"); T.eq(js[1].stage, 1); T.eq(js[1].item, INFUSER)
  js[1].status = "failed"
  srv:machinesAutonomy(); srv:machinesAutonomy()
  T.eq(#kinds(srv, "build_machines"), 1, "backing off")
  CLOCK = CLOCK + 61000
  srv:machinesAutonomy()
  js = kinds(srv, "build_machines")
  T.eq(#js, 2); T.eq(js[2].stage, 1, "stage 1 again")
  js[2].status = "done"
  srv:machinesAutonomy(); srv:machinesAutonomy()
  js = kinds(srv, "build_machines")
  T.eq(#js, 3); T.eq(js[3].stage, 2); T.eq(js[3].item, CHAMBER)
  js[3].status = "done"
  srv:machinesAutonomy(); srv:machinesAutonomy()
  js = kinds(srv, "build_machines")
  T.eq(#js, 4); T.eq(js[4].stage, 3, "M6a: stage 3, the in-place upgrades")
  js[4].status = "done"
  srv:machinesAutonomy(); srv:machinesAutonomy()
  T.eq(#kinds(srv, "build_machines"), 4, "all stages built: nothing more")
  T.eq(srv.state.machines.stage, 3)
  T.truthy(C.statusText(srv.state, "x"):find("machines: stage 3/3 built"))
  -- machines.upgrades = false: two stages only
  local srv2 = server(ccfg({ machines = { upgrades = false } }))
  srv2.state.grid.built = CLOCK
  for _ = 1, 2 do
    srv2:machinesAutonomy(); srv2:machinesAutonomy()
    local j = kinds(srv2, "build_machines"); j[#j].status = "done"
  end
  srv2:machinesAutonomy(); srv2:machinesAutonomy()
  T.eq(#kinds(srv2, "build_machines"), 2, "no stage 3 when upgrades = false")
  T.truthy(C.statusText(srv2.state, "x"):find("machines: stage 2/2 built"))
  os.epoch = realEpoch
end)

T.test("stock: round-robin top-ups after the machines, waits every_s, backs off a failure, prunes old jobs", function()
  os.epoch = function() return CLOCK end
  local items = { [STEEL] = 64, ["mekanism:basic_control_circuit"] = 16 }
  local srv = server(ccfg({ machines = {}, stock = { items = items, every_s = 100, backoff_s = 500 } }))
  srv.state.grid.built = CLOCK
  T.eq(srv:stockAutonomy(), false, "waits for the machines")
  srv.state.machines.stage = 2
  T.truthy(srv:stockAutonomy())
  srv:stockAutonomy()
  local js = kinds(srv, "request")
  T.eq(#js, 1, "one stock job at a time")
  T.eq(js[1].item, STEEL); T.eq(js[1].n, 64); T.eq(js[1].topup, true)
  js[1].status, js[1].got = "done", 10
  srv:stockAutonomy()
  js = kinds(srv, "request")
  T.eq(#js, 2); T.eq(js[2].item, "mekanism:basic_control_circuit", "round robin")
  js[2].status, js[2].reason = "failed", "no osmium"
  srv:stockAutonomy()
  T.eq(#kinds(srv, "request"), 2, "both items wait (every_s / backoff_s)")
  CLOCK = CLOCK + 101000
  srv:stockAutonomy()
  js = kinds(srv, "request")
  T.eq(#js, 3); T.eq(js[3].item, STEEL, "steel again after every_s; circuits still backing off")
  -- a queued job of another kind goes first
  js[3].status = "done"
  srv:stockAutonomy()
  local other = C.addJob(srv.state, "b", "computercraft:turtle_normal", 1, "x"); other.kind = "birth"
  CLOCK = CLOCK + 1000000
  T.eq(srv:stockAutonomy(), false, "no stock job while other work is queued")
  other.status = "done"
  for _ = 1, 30 do
    srv:stockAutonomy()
    local last = srv.state.jobs[srv.state.stock.last or ""]
    if last then last.status = "done" end
    CLOCK = CLOCK + 1000000
  end
  T.truthy(#kinds(srv, "request") <= 11, "old stock jobs pruned (" .. #kinds(srv, "request") .. ")")
  local st = C.statusText(srv.state, "x")
  T.truthy(st:find("stock: ") and st:find(STEEL .. " last got"), "status lines")
  os.epoch = realEpoch
end)

return T
