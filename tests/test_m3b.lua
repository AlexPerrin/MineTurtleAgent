-- M3b: the generated turtle recipe book, furnace smelting on the fabricator's furnace
-- route, ME-free turtle crafting (inventory first, tag alternatives).
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")

print("m3b (recipe book, furnace route, ME-free crafting)")

local BOOK = dofile("colony/lib/recipes.lua")
local TURTLE, PICK, MODEM = "computercraft:turtle_normal", "minecraft:diamond_pickaxe", "computercraft:wireless_modem_normal"
local IRON, RAW, COBBLE, STONE = "minecraft:iron_ingot", "minecraft:raw_iron", "minecraft:cobblestone", "minecraft:stone"
local SAND, GLASS, COAL = "minecraft:sand", "minecraft:glass", "minecraft:coal"

-- the sim crafts with the same book (cells may be alternative lists) and smelts
-- with its smelt entries
-- (M5: an item may hold a list of routes)
local function routes(b) if b.grid or b.smelt or b.mek then return { b } end return b end
local function simRecipes(book)
  local r = {}
  for out, bb in pairs(book) do
    for _, b in ipairs(routes(bb)) do
      if b.grid then r[#r + 1] = { grid = b.grid, out = out, n = b.n } end
    end
  end
  return r
end
local function simSmelts(book)
  local s = {}
  for out, bb in pairs(book) do
    for _, b in ipairs(routes(bb)) do
      if b.smelt then
        for _, i in ipairs(type(b.smelt) == "table" and b.smelt or { b.smelt }) do s[i] = out end
      end
    end
  end
  return s
end

-- raw materials for 1 turtle + 1 pickaxe + 1 modem (docs/M3_DESIGN.md bill of materials)
local RAW_KIT = {
  [RAW] = 7, [COBBLE] = 15, [SAND] = 6, ["minecraft:oak_log"] = 3, ["minecraft:redstone"] = 1,
  ["minecraft:diamond"] = 3, [COAL] = 10, ["minecraft:ender_pearl"] = 1,
}
local ACCEPT_JOBS = {
  { id = "m3b-turtle", item = TURTLE, n = 1, why = "M3b acceptance: turtle", no_me = true },
  { id = "m3b-pick", item = PICK, n = 1, why = "M3b acceptance: pickaxe", no_me = true },
  { id = "m3b-modem", item = MODEM, n = 1, why = "M3b acceptance: modem", no_me = true },
}

-- Layout (facing north = -z): bridge (0,63,0), fabricator home (0,64,0), buffer chest
-- (0,64,-1), furnace (0,66,-1); route cells (0,65,0) (0,65,-1) (0,66,0) (0,67,0) (0,67,-1).
local function build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world.recipes = simRecipes(BOOK)
  world.smelts = simSmelts(BOOK)
  local grid = mockcc.newMEGrid({ items = opts.me_items or { [IRON] = 64, [STONE] = 64, [TURTLE] = 2, [COAL] = 64 } })
  mockcc.placeBridge(world, 0, 63, 0, grid)
  world:set(0, 64, -1, "minecraft:chest")
  if not opts.no_furnace then mockcc.placeFurnace(world, 0, 66, -1) end
  for name, n in pairs(opts.kit or RAW_KIT) do mockcc.addItem(world:get(0, 64, -1).inv, name, n) end
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, grid = grid }
  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, "0.3.1-m3b")
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig({ jobs = opts.jobs or ACCEPT_JOBS })))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = opts.fuel or 0 })
  W.installCode(sim, f, "0.3.1-m3b")
  sim:writeFile(f, "/colony/config.cfg", store.serialise({
    role = "fabricator", net = { coordinator = 10 }, me = { target = "@up" },
    fabricator = { buffer = "front", poll_s = 2, timeout_s = opts.timeout_s or 900 },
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
    if env.coord.program_done and env.coord.on then outcome = "coordinator ended"; return true end
    return false
  end })
  return outcome
end

local function held(env)
  local r = {}
  for _, s in pairs(env.fab.turtle_state.inv.slots) do r[s.name] = (r[s.name] or 0) + s.count end
  for _, s in pairs(env.world:get(0, 64, -1).inv.slots) do r[s.name] = (r[s.name] or 0) + s.count end
  return r
end

local function at(env) local t = env.fab.turtle_state; return t.x .. "," .. t.y .. "," .. t.z .. "/" .. t.facing end

local function checkAcceptance(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  for _, j in ipairs(ACCEPT_JOBS) do
    T.eq(cs.jobs[j.id].status, "done", j.id .. " done (" .. tostring(cs.jobs[j.id].reason) .. ")")
  end
  local h = held(env)
  T.eq(h[TURTLE], 1, "1 turtle"); T.eq(h[PICK], 1, "1 diamond pickaxe"); T.eq(h[MODEM], 1, "1 wireless modem")
  -- nothing came from the ME, nothing was logged
  T.eq(env.grid:count(IRON), 64, "ME iron untouched"); T.eq(env.grid:count(STONE), 64, "ME stone untouched")
  T.eq(env.grid:count(TURTLE), 2, "ME turtles untouched"); T.eq(env.grid:count(COAL), 64, "ME coal untouched")
  T.eq(#cs.me.log, 0, "no ME withdrawals")
  -- all raw materials used up as planned: no raw iron, cobblestone or sand left
  T.eq(h[RAW] or 0, 0, "raw iron used"); T.eq(h[COBBLE] or 0, 0, "cobblestone used"); T.eq(h[SAND] or 0, 0, "sand used")
  T.eq(h["minecraft:glass_pane"], 15, "15 spare glass panes")
  T.eq(h["minecraft:ender_pearl"] or 0, 0, "the pearl went into the modem")
  -- the furnace holds no input; the fabricator is home, facing north
  local fu = env.world:get(0, 66, -1).inv.slots
  T.eq(fu[1], nil, "furnace input empty"); T.eq(fu[3], nil, "furnace output collected")
  T.eq(at(env), "0,64,0/0", "fabricator home")
end

-- ---------------------------------------------------------------- the book
T.test("generated book: turtle tree present, cells are ids or alternative lists", function()
  for _, item in ipairs({ TURTLE, "computercraft:computer_normal", MODEM, "computercraft:disk_drive", PICK,
    "minecraft:glass_pane", "minecraft:chest", "minecraft:stick", "minecraft:oak_planks", "minecraft:furnace" }) do
    T.truthy(BOOK[item] and BOOK[item].grid, item .. " has a grid recipe")
  end
  -- M5: iron has two routes, hammer dust first, then raw iron
  T.eq(BOOK[IRON][2].smelt, RAW, "iron from raw iron"); T.eq(BOOK[STONE].smelt, COBBLE, "stone from cobblestone")
  T.eq(BOOK[GLASS].smelt[1], SAND, "glass from sand first")
  T.eq(BOOK["minecraft:glass_pane"].n, 16, "16 panes per craft")
  T.eq(BOOK["minecraft:chest"].grid[1][1], "minecraft:oak_planks", "planks tag, oak first")
  for item, rr in pairs(BOOK) do
    for _, r in ipairs(routes(rr)) do
      T.truthy((r.grid and #r.grid == 9) or r.smelt or r.mek, item .. " well formed")
      for g = 1, 9 do
        local c = r.grid and r.grid[g]
        T.truthy(c == nil or c == false or type(c) == "string" or (type(c) == "table" and #c >= 1), item .. " cell " .. g)
      end
    end
  end
end)

T.test("planner: inventory first, alternatives, smelt steps with fuel", function()
  local env = build({ jobs = {} })
  local out = {}
  env.sim:boot(env.fab, function(e)
    local craft = e.require("colony.lib.craft")
    local c = craft.new({ book = BOOK, buffer = "front" })
    out.steps, out.err = c:plan(TURTLE, 1, { no_me = true })
  end)
  env.sim:run({ max_time = 30 })
  T.truthy(out.steps, "planned: " .. tostring(out.err))
  local ops, smelt = {}, {}
  for _, st in ipairs(out.steps) do
    ops[#ops + 1] = st.op .. ":" .. st.item .. "x" .. st.n
    if st.op == "smelt" then smelt[st.item] = st end
  end
  local s = table.concat(ops, " ")
  T.eq(smelt[IRON].n, 7, "7 iron smelted (" .. s .. ")"); T.eq(smelt[IRON].fuel, COAL, "with coal")
  T.eq(smelt[STONE].n, 7, "7 stone smelted"); T.eq(smelt[GLASS].n, 6, "6 glass smelted")
  T.eq(smelt[GLASS].input, SAND, "sand chosen")
  T.eq(out.steps[#out.steps].item, TURTLE, "the turtle last")
  for _, st in ipairs(out.steps) do T.truthy(st.op ~= "fetch", "no ME step") end
end)

T.test("planner: a tag picks the alternative on hand (spruce logs)", function()
  local kit = {}
  for k, v in pairs(RAW_KIT) do kit[k] = v end
  kit["minecraft:oak_log"] = nil
  kit["minecraft:spruce_log"] = 3
  local env = build({ kit = kit, jobs = { { id = "chest", item = "minecraft:chest", n = 1, why = "t", no_me = true } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.chest.status, "done", "done (" .. tostring(cs.jobs.chest.reason) .. ")")
  T.eq(held(env)["minecraft:chest"], 1, "1 chest")
  T.eq(held(env)["minecraft:spruce_log"], 1, "2 spruce logs used")
end)

-- ------------------------------------------------------------- furnace route
T.test("furnace route: 20 iron from raw iron, the fabricator ends home", function()
  local env = build({ kit = { [RAW] = 20, [COAL] = 5 },
    jobs = { { id = "iron", item = IRON, n = 20, why = "t", no_me = true } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.iron.status, "done", "done (" .. tostring(cs.jobs.iron.reason) .. ")")
  T.eq(held(env)[IRON], 20, "20 iron"); T.eq(held(env)[RAW] or 0, 0, "raw iron used")
  T.eq(at(env), "0,64,0/0", "home")
  T.truthy(env.sim.now < 20 * 10 + 200, "about 10 s per item (took " .. math.floor(env.sim.now) .. " s)")
end)

T.test("no furnace: the smelt step fails with a reason, the fabricator stays home", function()
  local env = build({ no_furnace = true, kit = { [RAW] = 2, [COAL] = 2 }, timeout_s = 60,
    jobs = { { id = "iron", item = IRON, n = 2, why = "t", no_me = true } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.iron.status, "failed", "failed")
  T.truthy(tostring(cs.jobs.iron.reason):find("furnace"), "reason names the furnace: " .. tostring(cs.jobs.iron.reason))
  T.eq(at(env), "0,64,0/0", "home")
end)

T.test("no fuel for the furnace: the job fails with a reason", function()
  local env = build({ kit = { [RAW] = 2 }, jobs = { { id = "iron", item = IRON, n = 2, why = "t", no_me = true } } })
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.iron.status, "failed", "failed")
  T.truthy(tostring(cs.jobs.iron.reason):find("coal"), "reason: " .. tostring(cs.jobs.iron.reason))
end)

T.test("ME-routed job still prefers the ME and logs it; ME offline at plan time waits", function()
  local env = build({ kit = {}, jobs = { { id = "stone", item = STONE, n = 5, why = "t" } } })
  env.grid.online = false
  env.sim:at(40, function() env.grid.online = true end)
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs.stone.status, "done", "done (" .. tostring(cs.jobs.stone.reason) .. ")")
  T.eq(cs.me.out[STONE], 5, "ledger 5 stone")
  T.eq(env.grid:count(STONE), 59, "ME stone 59")
end)

-- --------------------------------------------------------------- acceptance
T.test("M3b acceptance: raw materials in the chest -> turtle, pickaxe, modem; no ME", function()
  local env = build({ seed = 3 })
  boot(env)
  checkAcceptance(env, run(env))
end)

T.test("M3b acceptance on a lossy network with a coordinator reboot", function()
  local env = build({ seed = 4, loss = 0.2, dup = 0.1, delay = { 0.05, 1.5 } })
  env.sim:at(300, function() env.sim:crash(env.coord, false) end)
  env.sim:at(310, function() env.sim:boot(env.coord) end)
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then
    print(table.concat(env.fab.out, "\n", math.max(1, #env.fab.out - 15)))
    print(env.fab.files["colony/last_error.txt"] or env.fab.files["/colony/last_error.txt"])
  end
  checkAcceptance(env, outcome)
end)

-- --------------------------------------------------------------- crash sweep
local function crashSweep(label, opts, check, who)
  who = who or "fab"
  local clean = build(opts)
  boot(clean)
  T.eq(run(clean), "finished", "clean run")
  local total = clean[who].ops
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / (opts.samples or 60)))
  local bad, n = {}, 0
  for a = 1, total, step do
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env[who].crash_at, env[who].crash_phase = a, phase
      boot(env)
      local outcome = run(env, 9000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
  end
  print(string.format("    (%s: %d %s ops, %d crash scenarios, %d wrong)", label, total, who, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any fabricator operation (furnace route): exact iron, fabricator home", function()
  crashSweep("smelt", { seed = 12, samples = 150, kit = { [RAW] = 10, [COAL] = 4 },
    jobs = { { id = "iron", item = IRON, n = 10, why = "t", no_me = true } } }, function(env, outcome)
    T.eq(outcome, "finished", "outcome")
    local cs = W.load(env.coord, "coord")
    T.eq(cs.jobs.iron.status, "done", "done (" .. tostring(cs.jobs.iron.reason) .. ")")
    T.eq(held(env)[IRON], 10, "10 iron")
    T.eq(at(env), "0,64,0/0", "home")
    local fu = env.world:get(0, 66, -1).inv.slots
    T.eq(fu[1], nil, "furnace input empty")
  end)
end)

T.test("crash at any fabricator operation (M3b acceptance)", function()
  crashSweep("acceptance", { seed = 13, samples = 60 }, checkAcceptance)
end)

return T
