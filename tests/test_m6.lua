-- M6a (docs/M6_DESIGN.md): machine stage 3 upgrades the M5 column in place: Iron Furnaces kits
-- turn the fabricator's furnace into a diamond furnace (from E, placeDown), Mekanism basic tier
-- installers turn the infuser and the chamber into 3-process factories (from the shaft, place);
-- machine rounds then use the factory API. Machine waits are in game time (os.clock).
-- The scene and helpers are M5's (tests/test_m5.lua), copied.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")
local C = require("colony.coordinator")

print("m6a (in-place upgrades: diamond furnace kits, Mekanism basic factories; game-time waits)")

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
  W.installCode(sim, c, "0.6.0-m6a")
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig({ jobs = opts.jobs })))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = 500 })
  W.installCode(sim, f, "0.6.0-m6a")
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


local MACH1 = { id = "mach1", item = INFUSER, n = 1, kind = "build_machines", stage = 1, why = "test" }
local MACH3 = { id = "mach3", item = "mekanism:basic_infusing_factory", n = 1, kind = "build_machines", stage = 3, why = "test" }
local STEELREQ = { id = "steel", item = STEEL, n = 6, kind = "request", why = "test" }
local IFAC, EFAC, DFURN = "mekanism:basic_infusing_factory", "mekanism:basic_enriching_factory", "ironfurnaces:diamond_furnace"
-- plain materials only: the colony crafts the kits, installers, circuits, casing, steel
local ME = { [GEN] = 1, [IRON] = 40, ["minecraft:cobblestone"] = 24, ["minecraft:redstone"] = 40,
  ["alltheores:osmium_ingot"] = 8, ["minecraft:sand"] = 8, ["minecraft:gold_ingot"] = 17, ["minecraft:diamond"] = 6,
  ["minecraft:oak_planks"] = 4 }
local MADE = { ["ironfurnaces:upgrade_iron"] = true, ["ironfurnaces:upgrade_gold"] = true, ["ironfurnaces:upgrade_diamond"] = true,
  ["mekanism:basic_tier_installer"] = true, ["mekanism:basic_control_circuit"] = true, [STEEL] = true, [INFUSER] = true,
  [CHAMBER] = true }

local function checkUpgraded(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  for _, id in ipairs({ "grid", "mach1", "mach2", "mach3", "steel" }) do
    T.eq(cs.jobs[id].status, "done", id .. " done (" .. tostring(cs.jobs[id].reason) .. ")")
  end
  T.eq(name(env, 66), DFURN, "the furnace is a diamond furnace")
  T.eq(blk(env, 66).furnace.cook_s, 4, "4 s per item")
  T.eq(name(env, 68), IFAC, "infuser upgraded in place"); T.truthy(blk(env, 68).mek.procs, "3 processes")
  T.eq(blk(env, 68).mek.facing, 0, "still faces north")
  T.eq(name(env, 70), EFAC, "chamber upgraded in place")
  T.eq(name(env, 67), nil, "E still air"); T.eq(name(env, 71), nil, "nothing above the column")
  T.eq(env.world.placed_grid:count(STEEL), 6, "6 steel in the colony grid")
  T.eq(blk(env, 68).mek.autosort, true, "auto-sort switched on")
  T.eq(W.load(env.fab, "fab").machines.upgrades, true, "fabricator knows stage 3 is done")
  T.eq(at(env), "0,64,0/0", "fabricator home, facing north")
  for _, e in ipairs(cs.me.log) do T.truthy(not MADE[e.item], "made by the colony, not taken from the ME: " .. e.item) end
end

local JOBS = { BUILD, MACH1, MACH2, MACH3, STEELREQ }

T.test("stage 3: kits and installers upgrade furnace, infuser and chamber in place; steel through the factories", function()
  local env = build({ seed = 3, loss = 0.1, dup = 0.05, delay = { 0.05, 1.0 }, me = ME, jobs = JOBS })
  boot(env)
  local outcome = run(env, 30000)
  diagnose(env, outcome)
  checkUpgraded(env, outcome)
  -- the steel ran through the factories in parallel: some ops overlapped (made counts per factory)
  T.truthy(blk(env, 68).mek.made > 0, "infusing factory worked")
end)

T.test("stage 3 before the machines exist fails for good (nothing placed, kits kept)", function()
  local kits = { ["mekanism:basic_tier_installer"] = 2, ["ironfurnaces:upgrade_iron"] = 1, ["ironfurnaces:upgrade_gold"] = 1,
    ["ironfurnaces:upgrade_diamond"] = 1 }
  local env = build({ seed = 5, me = kits, jobs = { BUILD, MACH3 } })
  boot(env)
  T.eq(run(env), "finished")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.mach3.status, "failed")
  T.truthy(tostring(cs.jobs.mach3.reason):find("expected mekanism:metallurgic_infuser, found nil"), cs.jobs.mach3.reason)
  T.eq(name(env, 68), nil, "nothing placed at the infuser cell")
  T.eq(name(env, 66), "minecraft:furnace", "the furnace not touched (machines come first)")
  T.eq(at(env), "0,64,0/0", "home")
end)

T.test("game-time waits: due after the time, and at once after a reboot (the clock restarts)", function()
  local craft = require("colony.lib.craft")
  local real = os.clock
  local clk = 100
  os.clock = function() return clk end
  local st = {}
  T.eq(craft.waiting(st), false, "nothing set")
  craft.waitFor(st, 30)
  T.eq(craft.waiting(st), true, "waiting")
  clk = 129; T.eq(craft.waiting(st), true, "still waiting at 29 s")
  clk = 130; T.eq(craft.waiting(st), false, "due at 30 s")
  craft.waitFor(st, 30)
  clk = 5; T.eq(craft.waiting(st), false, "rebooted (clock restarted): due at once")
  os.clock = real
end)

local function crashSweep(label, opts, check)
  local clean = build(opts)
  boot(clean)
  local o = run(clean, 30000)
  diagnose(clean, o)
  T.eq(o, "finished", "clean run")
  local total = clean.fab.ops
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / (opts.samples or 60)))
  local bad, n = {}, 0
  local si, sk = (os.getenv("SHARD") or ""):match("^(%d+)/(%d+)$")
  si, sk = tonumber(si), tonumber(sk)
  for a = 1, total, step do
    if sk and math.floor((a - 1) / step) % sk ~= si then goto continue end
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env.fab.crash_at, env.fab.crash_phase = a, phase
      boot(env)
      local outcome = run(env, 40000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
    ::continue::
  end
  print(string.format("    (%s: %d fab ops, %d crash scenarios, %d wrong)", label, total, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any fabricator operation (column, stage 3 upgrades, steel through the factories)", function()
  crashSweep("m6a upgrades", { seed = 7, samples = tonumber(os.getenv("SAMPLES") or "") or 60, me = ME, jobs = JOBS },
    checkUpgraded)
end)

return T
