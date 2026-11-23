-- M3d: the shared mining zone. Miners live on docks, get zone boxes, travel only on
-- granted routes (one mover at a time), deposit/refuel at the one service cell.
-- A scaled-down copy of the real hub: lane along x, a lift up into the zone,
-- docks one step off the lane, the service cell with chests above/below.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")
local zone = require("colony.lib.zone")

print("m3d (zone, docks, travel leases, shared service)")

local STONE, COAL = "minecraft:stone", "minecraft:coal"

local Z = {
  box = { x1 = 3, y1 = 66, z1 = 7, x2 = 8, y2 = 71, z2 = 12 }, size = { x = 3, y = 3, z = 3 },
  lane = { y = 60, z = 10, x1 = 0, x2 = 10 }, lift = { x = 5, z = 10 },
  docks = { { x = 6, y = 60, z = 11 }, { x = 7, y = 60, z = 11 }, { x = 8, y = 60, z = 11 } },
  service = { x = 9, y = 60, z = 8 },
  nursery = { { x = 2, y = 61, z = 7 }, { x = 1, y = 61, z = 7 }, { x = 1, y = 60, z = 7 }, { x = 1, y = 60, z = 10 } },
}
local DEPOSIT, FUELC = { 9, 61, 8 }, { 9, 59, 8 }

-- opts: miners (n, default 3), seed, loss, dup, delay, fuel, coal, debris (gravel cells)
local function build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world:fillBox(-3, 55, 2, 13, 76, 16, STONE)
  for k in pairs(zone.hubCells(Z)) do
    local x, y, z = k:match("(-?%d+),(-?%d+),(-?%d+)")
    x, y, z = tonumber(x), tonumber(y), tonumber(z)
    if not zone.inBox(Z.box, x, y, z) then world:set(x, y, z, nil) end -- the lift's top cell is zone rock
  end
  world:set(DEPOSIT[1], DEPOSIT[2], DEPOSIT[3], "minecraft:chest")
  world:set(FUELC[1], FUELC[2], FUELC[3], "minecraft:chest")
  mockcc.addItem(world:get(FUELC[1], FUELC[2], FUELC[3]).inv, COAL, opts.coal or 128)
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, miners = {} }
  env.gps = {
    sim:addGpsHost({ id = 11, x = -10, y = 90, z = -10 }), sim:addGpsHost({ id = 12, x = 25, y = 90, z = -10 }),
    sim:addGpsHost({ id = 13, x = -10, y = 90, z = 30 }), sim:addGpsHost({ id = 14, x = 5, y = 110, z = 8 }),
  }
  local c = sim:addComputer({ id = 10, x = 5, y = 80, z = 5 })
  W.installCode(sim, c, "0.3.4-m3d")
  sim:writeFile(c, "/colony/config.cfg", store.serialise({ role = "coordinator", lease_s = 300, transit_s = 120,
    sites = {}, zone = Z, jobs = opts.jobs }))
  env.coord = c
  local minerCfg = store.serialise({ role = "miner", zone = Z, gps = { enabled = true }, net = { coordinator = 10 } })
  for i = 1, opts.miners or 3 do
    local d = Z.docks[i]
    local m = sim:addTurtle({ id = 20 + i, x = d.x, y = d.y, z = d.z, facing = (i % 4), fuel = opts.fuel or 100 })
    W.installCode(sim, m, "0.3.4-m3d")
    sim:writeFile(m, "/colony/config.cfg", minerCfg)
    env.miners[i] = m
  end
  for _, p in ipairs(opts.debris or {}) do env.debris = true end
  return env
end

local function boot(env)
  env.sim:boot(env.coord)
  for i, m in ipairs(env.miners) do env.sim:at(1 + i, function() env.sim:boot(m) end) end
end

local function zoneState(env)
  local cs = W.load(env.coord, "coord")
  if not cs or not cs.tasks then return nil end
  local n, done = 0, 0
  for id, t in pairs(cs.tasks) do
    if t.site == "zone" then n = n + 1; if t.status == "done" then done = done + 1 end end
  end
  return cs, n, done
end

local function allHome(env)
  for _, m in ipairs(env.miners) do
    local s = W.load(m, "state")
    if not (s and s.dock and s.pos and zone.same(s.pos, s.dock) and not s.assigned and not s.trip) then return false end
    if #(s.outbox or {}) > 0 then return false end
  end
  return true
end

local function run(env, maxTime)
  local outcome = "timeout"
  env.sim:run({ max_time = maxTime or 20000, check_every = 10, ["until"] = function()
    local cs, n, done = zoneState(env)
    if cs and n > 0 and done == n and allHome(env) then outcome = "finished"; return true end
    for _, m in ipairs(env.miners) do
      if m.program_done and m.on then outcome = "miner " .. m.id .. " ended: " .. tostring(m.error); return true end
    end
    return false
  end })
  return outcome
end

local function dump(env)
  for _, m in ipairs(env.miners) do
    print("  miner " .. m.id .. " at " .. m.turtle_state.x .. "," .. m.turtle_state.y .. "," .. m.turtle_state.z ..
      " fuel " .. tostring(m.turtle_state.fuel))
    print("    " .. ((m.files["colony/log.txt"] or ""):sub(-700)):gsub("\n", "\n    "))
  end
  local cs = W.load(env.coord, "coord")
  print("  coord status:\n" .. tostring(env.coord.files["colony/status.txt"]):sub(1, 1500))
end

local function inHub(x, y, z) return zone.hubCells(Z)[x .. "," .. y .. "," .. z] end

local function check(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs, n, done = zoneState(env)
  T.eq(done, n, "all zone boxes done")
  -- the zone is empty, nothing outside zone + hub + chests changed
  for x = -3, 13 do for y = 55, 76 do for z = 2, 16 do
    local b = env.world:get(x, y, z)
    local inZone = zone.inBox(Z.box, x, y, z)
    if inZone then
      T.eq(b, nil, "zone cell " .. x .. "," .. y .. "," .. z .. " mined")
    elseif not inHub(x, y, z) and not ((x == 9 and z == 8) and (y == 61 or y == 59)) then
      T.eq(b and b.name, STONE, "cell outside zone/hub untouched " .. x .. "," .. y .. "," .. z)
    end
  end end end
  -- every block went into the deposit chest (no loss), the turtles kept only fuel
  local dep = 0 -- stone drops cobblestone; count every mined item (not the coal)
  for _, s_ in pairs(env.world:get(DEPOSIT[1], DEPOSIT[2], DEPOSIT[3]).inv.slots) do
    if s_.name ~= COAL then dep = dep + s_.count end
  end
  local held = 0
  for _, m in ipairs(env.miners) do
    for _, s_ in pairs(m.turtle_state.inv.slots) do if s_.name ~= COAL then held = held + s_.count end end
  end
  T.eq(dep + held, (Z.box.x2 - Z.box.x1 + 1) * (Z.box.y2 - Z.box.y1 + 1) * (Z.box.z2 - Z.box.z1 + 1),
    "every mined block accounted for (deposit " .. dep .. ", held " .. held .. ")")
  T.eq(#env.world.lost, 0, "nothing dropped on the ground")
  T.eq(cs.zone.transit, nil, "travel lease free at the end")
  for i, m in ipairs(env.miners) do
    local s = W.load(m, "state")
    T.truthy(s.dock and zone.same(s.pos, s.dock), "miner " .. m.id .. " on its dock")
  end
end

-- ------------------------------------------------------------------- tests
T.test("zone geometry: test zone and the real zone validate; routes keep single-axis legs", function()
  T.eq(zone.validate(Z), nil, "test zone")
  local f = io.open("deploy/coordinator.cfg")
  local real = store.unserialise(f:read("*a")).zone
  f:close()
  T.truthy(real, "deploy config has a zone")
  T.eq(zone.validate(real), nil, "real zone")
  local n = 0
  for _ in pairs(zone.boxes(real)) do n = n + 1 end
  T.eq(n, 40, "40 real boxes")
  T.eq(zone.entryId(real), "Z1.2.1", "real entry box above the hub")
  local mf = io.open("deploy/miner.cfg")
  local mtext = mf:read("*a"):gsub("^%-%-[^\n]*\n", ""):gsub("^%-%-[^\n]*\n", "")
  mf:close()
  local mcfg = store.unserialise(mtext)
  T.eq(store.serialise(mcfg.zone), store.serialise(real), "deploy/miner.cfg zone = coordinator zone")
  T.eq(mcfg.role, "miner", "miner role")
  local pts = zone.route(real, {}, zone.P(643, 19, 445), { kind = "box", id = "Z1.2.1" })
  T.truthy(pts, "dock 1 -> entry box")
  T.eq(zone.checkLegs(zone.P(643, 19, 445), pts), nil, "single-axis legs")
end)

T.test("M3d acceptance: 3 miners clear the zone together, everything deposited, back on their docks", function()
  local env = build({ seed = os.getenv("SEED") and tonumber(os.getenv("SEED")) or 1 })
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then dump(env) end
  check(env, outcome)
  print(string.format("    (sim time %d s, blocked moves by turtles: %d)", math.floor(env.sim.now), env.world.bumps))
end)

T.test("one miner alone clears the zone", function()
  local env = build({ seed = 2, miners = 1 })
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then dump(env) end
  check(env, outcome)
end)

T.test("lossy network and a coordinator reboot: same result", function()
  local env = build({ seed = 3, loss = 0.2, dup = 0.1, delay = { 0.05, 1.5 } })
  env.sim:at(400, function() env.sim:crash(env.coord, false) end)
  env.sim:at(420, function() env.sim:boot(env.coord) end)
  boot(env)
  local outcome = run(env, 40000)
  if outcome ~= "finished" then dump(env) end
  check(env, outcome)
end)

T.test("a miner dies in the lane: others wait at it (never dig it); after its reboot all finish", function()
  local env = build({ seed = 4 })
  local victim = env.miners[2]
  local killed = false
  env.sim:at(5, function() end)
  boot(env)
  -- kill miner 2 the first time it stands on the lift
  env.sim:run({ max_time = 3000, check_every = 1, ["until"] = function()
    local t = victim.turtle_state
    if t.x == Z.lift.x and t.z == Z.lift.z and t.y > Z.lane.y and t.y < Z.box.y1 then
      env.sim:crash(victim, false); killed = true; return true
    end
    return false
  end })
  T.truthy(killed, "miner 2 was caught on the lift")
  env.sim:run({ max_time = env.sim.now + 400 })
  -- nobody dug through it, it is still there
  T.eq(victim.turtle_state.x == Z.lift.x and victim.turtle_state.z == Z.lift.z, true, "the dead miner is still on the lift")
  env.sim:boot(victim)
  local outcome = run(env, 40000)
  if outcome ~= "finished" then dump(env) end
  check(env, outcome)
end)

T.test("fallen gravel in a passage is cleared by the mover", function()
  local env = build({ seed = 5, miners = 1 })
  boot(env)
  -- once the entry box is done, drop gravel into its centre (the passage)
  env.sim:run({ max_time = 20000, check_every = 5, ["until"] = function()
    local cs = W.load(env.coord, "coord")
    return cs and cs.tasks and cs.tasks["Z1.2.1"] and cs.tasks["Z1.2.1"].status == "done"
  end })
  local c = zone.center(zone.boxes(Z)["Z1.2.1"])
  env.world:set(c.x, c.y, c.z, "minecraft:gravel")
  local outcome = run(env, 40000)
  if outcome ~= "finished" then dump(env) end
  T.eq(outcome, "finished", "outcome")
  T.eq(env.world:get(c.x, c.y, c.z), nil, "gravel cleared")
end)

T.test("a newborn on the birth cell walks the nursery path to a free dock and joins", function()
  local env = build({ seed = 7, miners = 1 })
  local n = Z.nursery[1]
  local nb = env.sim:addTurtle({ id = 40, x = n.x, y = n.y, z = n.z, facing = 0, fuel = 100 })
  W.installCode(env.sim, nb, "0.3.4-m3d")
  env.sim:writeFile(nb, "/colony/config.cfg", store.serialise({ role = "miner", zone = Z, gps = { enabled = true },
    net = { coordinator = 10 } }))
  env.world:set(n.x - 1, n.y, n.z - 1, STONE)
  env.miners[#env.miners + 1] = nb
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then dump(env) end
  check(env, outcome)
  local s = W.load(nb, "state")
  T.eq(s.dock.i, 3, "the newborn got the far free dock (3)")
  T.truthy(nb.files["colony/log.txt"]:find("assigned Z", 1, true), "the newborn mined zone boxes too")
end)

T.test("random crashes of miners and the coordinator (6 seeds): zone cleared, nothing lost", function()
  local bad = {}
  for seed = 1, 6 do
    local env = build({ seed = 100 + seed, loss = 0.05, delay = { 0.05, 0.6 } })
    local rng = math.random
    math.randomseed(seed)
    local machines = { env.coord, env.miners[1], env.miners[2], env.miners[3] }
    for k = 1, 8 do
      local at = 20 + math.random(0, 500)
      local m = machines[math.random(1, #machines)]
      env.sim:at(at, function() if m.on then env.sim:crash(m) end end)
    end
    boot(env)
    local outcome = run(env, 40000)
    local ok, err = pcall(check, env, outcome)
    if not ok then bad[#bad + 1] = "seed " .. seed .. ": " .. tostring(err) end
  end
  T.eq(#bad, 0, table.concat(bad, "\n      "))
end)

-- ------------------------------------------------------------ crash sweeps
local function sweep(label, idx, samples, opts)
  local clean = build(opts)
  boot(clean)
  T.eq(run(clean), "finished", "clean run")
  local total = clean.miners[idx].ops
  -- CRASH=<phase>@<op>: run just that scenario and print the logs (debugging)
  local cph, cop = (os.getenv("CRASH") or ""):match("^(%a+)@(%d+)$")
  if cph then
    local env = build(opts)
    env.miners[idx].crash_at, env.miners[idx].crash_phase = tonumber(cop), cph
    boot(env)
    local outcome = run(env, 40000)
    print("    outcome: " .. outcome)
    dump(env)
    return
  end
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / samples))
  -- SHARD=i/N (0 <= i < N): this process takes the ops a with a % N == i, so an
  -- EXHAUSTIVE sweep can run as N processes; progress goes to stderr
  local si, sn = (os.getenv("SHARD") or ""):match("^(%d+)/(%d+)$")
  si, sn = tonumber(si) or 0, tonumber(sn) or 1
  local bad, n = {}, 0
  for a = 1, total, step do
    if a % sn == si then
    if os.getenv("EXHAUSTIVE") and n % 50 == 0 then
      io.stderr:write(string.format("[shard %d/%d] op %d of %d, %d scenarios, %d wrong\n", si, sn, a, total, n, #bad))
    end
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(opts)
      env.miners[idx].crash_at, env.miners[idx].crash_phase = a, phase
      boot(env)
      local outcome = run(env, 40000)
      n = n + 1
      local ok, err = pcall(check, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
    end
  end
  print(string.format("    (%s: %d ops, %d crash scenarios, %d wrong)", label, total, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any operation of one miner (of 3): zone cleared, nothing lost, all docked", function()
  sweep("miner 1 of 3", 1, 120, { seed = 6 })
end)

return T
