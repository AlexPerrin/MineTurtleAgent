-- M3c: birth. The fabricator places a turtle into the birth cell (from B, under the
-- furnace), gives it a pickaxe, a modem and coal, turns it on; the floppy
-- bootstrapper equips, gets its config and the code from the coordinator, installs,
-- reboots; the newborn runs as the worker of its site and mines its box.
local T = require("tests.lib")
local W = require("tests.m2world")
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")

print("m3c (birth: place, equip, bootstrap from floppy, register, mine)")

local BOOK = dofile("colony/lib/recipes.lua")
local TURTLE, PICK, MODEM, COAL = "computercraft:turtle_normal", "minecraft:diamond_pickaxe",
  "computercraft:wireless_modem_normal", "minecraft:coal"
local STONE = "minecraft:stone"

local HOME = { x = 0, y = 65, z = -2, f = 0, exits = { 2 } } -- the birth cell, open to B (south)
local BOX = { x1 = -1, y1 = 64, z1 = -5, x2 = 1, y2 = 66, z2 = -3 }
local SITE = { id = "N1", home = HOME, boxes = { BOX } }
local BIRTH_JOB = { id = "birth-1", kind = "birth", item = TURTLE, n = 1, site = "N1", why = "M3c acceptance", no_me = true }

local function simRecipes(book)
  local r = {}
  for out, b in pairs(book) do if b.grid then r[#r + 1] = { grid = b.grid, out = out, n = b.n } end end
  return r
end

local function floppy(coord)
  return { ["startup.lua"] = "local COORDINATOR = " .. coord .. "\n" .. W.readRepo("colony/bootstrap.lua") }
end

-- opts: kit (buffer chest), jobs, no_floppy, seed, loss, dup, delay, me_items
local function build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world.recipes = simRecipes(BOOK)
  local grid = mockcc.newMEGrid({ items = opts.me_items or { [STONE] = 64 } })
  mockcc.placeBridge(world, 0, 63, 0, grid)
  world:set(0, 64, -1, "minecraft:chest")                    -- buffer chest
  mockcc.placeFurnace(world, 0, 66, -1)
  world:set(0, 66, -2, "minecraft:chest")                    -- newborn's deposit chest (above home)
  world:set(0, 64, -2, "minecraft:chest")                    -- newborn's fuel chest (below home)
  mockcc.addItem(world:get(0, 64, -2).inv, COAL, 32)
  world:set(-1, 65, -2, "minecraft:stone")                   -- nook wall
  world:fillBox(BOX.x1, BOX.y1, BOX.z1, BOX.x2, BOX.y2, BOX.z2, STONE)
  mockcc.placeDiskDrive(world, 1, 65, -2, not opts.no_floppy and floppy(10) or nil)
  for name, n in pairs(opts.kit or { [TURTLE] = 1, [PICK] = 1, [MODEM] = 1, [COAL] = 20 }) do
    mockcc.addItem(world:get(0, 64, -1).inv, name, n)
  end
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup, delay = opts.delay })
  local env = { sim = sim, world = world, grid = grid }
  env.gps = { -- 4 GPS hosts, as around the real hub
    sim:addGpsHost({ id = 11, x = -10, y = 75, z = -10 }), sim:addGpsHost({ id = 12, x = 20, y = 75, z = -10 }),
    sim:addGpsHost({ id = 13, x = -10, y = 75, z = 30 }), sim:addGpsHost({ id = 14, x = 5, y = 95, z = 8 }),
  }
  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, "0.3.2-m3c")
  sim:writeFile(c, "/colony/config.cfg", store.serialise({ role = "coordinator", lease_s = 300,
    sites = { mockcc.deepcopy(SITE) }, jobs = opts.jobs or { BIRTH_JOB } }))
  env.coord = c
  local f = sim:addTurtle({ id = 20, x = 0, y = 64, z = 0, facing = 0, crafty = true, fuel = 200 })
  W.installCode(sim, f, "0.3.2-m3c")
  sim:writeFile(f, "/colony/config.cfg", store.serialise({
    role = "fabricator", net = { coordinator = 10 }, me = { target = "@up" },
    fabricator = { buffer = "front", poll_s = 2 },
  }))
  f.settings["shell.allow_disk_startup"] = false
  env.fab = f
  return env
end

local function newborn(env)
  for _, m in ipairs(env.sim.machines) do if m.born_from then return m end end
  return nil
end

local function boot(env)
  env.sim:boot(env.coord)
  env.sim:at(1, function() env.sim:boot(env.fab) end)
end

local function finished(env)
  local cs = W.load(env.coord, "coord")
  if not cs or not cs.jobs then return false end
  local j = cs.jobs["birth-1"]
  if not j or (j.status ~= "done" and j.status ~= "failed") then return false end
  if j.status == "failed" then return true end
  local t = cs.tasks and cs.tasks["N1#1"]
  return t ~= nil and t.status == "done"
end

local function run(env, maxTime)
  local outcome = "timeout"
  env.sim:run({ max_time = maxTime or 4000, check_every = 5, ["until"] = function()
    if finished(env) then outcome = "finished"; return true end
    if env.fab.program_done and env.fab.on then outcome = "fabricator ended: " .. tostring(env.fab.error); return true end
    return false
  end })
  return outcome
end

local function at(m) local t = m.turtle_state; return t.x .. "," .. t.y .. "," .. t.z end

local function dump(env)
  local nb = newborn(env)
  if nb then
    print("  newborn " .. nb.id .. " out:\n    " .. table.concat(nb.out, "\n    ", math.max(1, #nb.out - 12)))
    print("  newborn files: bootstrap.log=" .. tostring(nb.files["bootstrap.log"]))
    print("  newborn last_error: " .. tostring(nb.files["colony/last_error.txt"]))
  end
  print("  fab out:\n    " .. table.concat(env.fab.out, "\n    ", math.max(1, #env.fab.out - 8)))
end

local function checkBirth(env, outcome)
  T.eq(outcome, "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  local j = cs.jobs["birth-1"]
  T.eq(j.status, "done", "birth job done (" .. tostring(j.reason) .. ")")
  local nb = newborn(env)
  T.truthy(nb, "a newborn exists")
  T.eq(#(function() local r = {}; for _, m in ipairs(env.sim.machines) do if m.born_from then r[#r + 1] = m end end; return r end)(), 1,
    "exactly one turtle placed")
  T.eq(cs.births[nb.id] and cs.births[nb.id].site, "N1", "coordinator knows the newborn as N1")
  -- installed and running the worker code
  T.truthy(nb.files["colony/config.cfg"], "config installed")
  T.eq(nb.files["startup.lua"], W.readRepo("tools/root_startup.lua"), "/startup.lua is the colony hook")
  T.truthy(nb.files["colony/worker.lua"] == W.readRepo("colony/worker.lua"), "code installed")
  local cfg = store.unserialise(nb.files["colony/config.cfg"])
  T.eq(cfg.site, "N1", "config site"); T.eq(cfg.net.coordinator, 10, "config coordinator")
  T.eq(cfg.home.x .. "," .. cfg.home.y .. "," .. cfg.home.z, "0,65,-2", "config home = birth cell")
  T.eq(cs.sites.N1 and cs.sites.N1.owner, nb.id, "the newborn claimed site N1")
  -- equipped, mined its box, back home
  T.truthy(nb.turtle_state.tool, "pickaxe equipped"); T.truthy(nb.modem_side, "modem equipped")
  T.eq(cs.tasks["N1#1"].status, "done", "box N1#1 mined")
  for x = BOX.x1, BOX.x2 do for y = BOX.y1, BOX.y2 do for z = BOX.z1, BOX.z2 do
    T.eq(env.world:get(x, y, z), nil, "box cell " .. x .. "," .. y .. "," .. z .. " mined")
  end end end
  T.eq(at(nb), "0,65,-2", "newborn home")
  -- nothing else touched; the fabricator is home; the parts are gone from it
  T.eq(env.world:get(1, 65, -2).name, "computercraft:disk_drive", "drive intact")
  T.eq(env.world:get(0, 66, -1).name, "minecraft:furnace", "furnace intact")
  T.eq(at(env.fab) .. "/" .. env.fab.turtle_state.facing, "0,64,0/0", "fabricator home")
  local fab = {}
  for _, s_ in pairs(env.fab.turtle_state.inv.slots) do fab[s_.name] = (fab[s_.name] or 0) + s_.count end
  for _, s_ in pairs(env.world:get(0, 64, -1).inv.slots) do fab[s_.name] = (fab[s_.name] or 0) + s_.count end
  T.eq(fab[TURTLE] or 0, 0, "no turtle left at the fabricator")
  T.eq(fab[PICK] or 0, 0, "pickaxe given"); T.eq(fab[MODEM] or 0, 0, "modem given")
end

-- ------------------------------------------------------------------- tests
T.test("bootstrapper on an installed machine only hands over to /startup.lua", function()
  local env = build({ jobs = {} })
  -- the fabricator with disk startup allowed (worst case) still runs its own code
  env.fab.settings["shell.allow_disk_startup"] = nil
  env.fab.program = "rom"
  env.world:set(1, 64, 0, "minecraft:stone")
  mockcc.placeDiskDrive(env.world, 1, 64, 0, floppy(10)) -- a floppy right next to the fabricator
  boot(env)
  env.sim:run({ max_time = 60 })
  T.truthy(tostring(env.fab.files["colony/log.txt"]):find("fabricator boot", 1, true), "the fabricator ran its own code")
  T.eq(env.fab.files["bootstrap.log"], nil, "the bootstrapper did nothing")
end)

T.test("M3c acceptance: birth -> newborn installs, registers as N1 and mines its box", function()
  local env = build({ seed = 1 })
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then dump(env) end
  checkBirth(env, outcome)
end)

T.test("birth from raw materials (no ME): parts crafted, then the birth", function()
  local kit = { ["minecraft:raw_iron"] = 7, ["minecraft:cobblestone"] = 15, ["minecraft:sand"] = 6,
    ["minecraft:oak_log"] = 3, ["minecraft:redstone"] = 1, ["minecraft:diamond"] = 3, [COAL] = 30,
    ["minecraft:ender_pearl"] = 1 }
  local env = build({ seed = 2, kit = kit })
  env.world.smelts = mockcc.SMELT
  boot(env)
  local outcome = run(env, 6000)
  if outcome ~= "finished" then dump(env) end
  checkBirth(env, outcome)
end)

T.test("no floppy: the newborn stays idle, the birth job still reports it; a floppy later finishes it", function()
  local env = build({ seed = 3, no_floppy = true })
  boot(env)
  env.sim:run({ max_time = 200 })
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs["birth-1"].status, "done", "birth job done")
  local nb = newborn(env)
  T.truthy(nb, "newborn placed")
  T.eq(nb.files["colony/config.cfg"], nil, "not installed without the floppy")
  -- the user brings the floppy and reboots the newborn
  env.world:get(1, 65, -2).drive.disk = { files = floppy(10) }
  env.sim:reboot(nb)
  local outcome = run(env)
  checkBirth(env, outcome)
end)

T.test("birth cell occupied: the job fails with a reason, nothing placed", function()
  local env = build({ seed = 4 })
  env.world:set(0, 65, -2, "minecraft:cobblestone")
  boot(env)
  T.eq(run(env), "finished", "outcome")
  local cs = W.load(env.coord, "coord")
  T.eq(cs.jobs["birth-1"].status, "failed", "failed")
  T.truthy(tostring(cs.jobs["birth-1"].reason):find("not empty"), "reason: " .. tostring(cs.jobs["birth-1"].reason))
  T.eq(newborn(env), nil, "no newborn")
end)

T.test("a stranger turtle next to the floppy is not taken in (coordinator does not know it)", function()
  local env = build({ seed = 5, jobs = {} })
  local st = env.sim:addTurtle({ id = 77, x = 0, y = 65, z = -2, facing = 0, modem = false, no_tool = true, fuel = 0 })
  st.program = "rom"
  mockcc.addItem(st.turtle_state.inv, PICK, 1); mockcc.addItem(st.turtle_state.inv, MODEM, 1)
  boot(env)
  env.sim:boot(st)
  env.sim:run({ max_time = 300 })
  T.eq(st.files["colony/config.cfg"], nil, "not installed")
  T.truthy(tostring(st.files["bootstrap.log"]):find("who I am"), "it keeps asking")
end)

T.test("a fabricator on older code gets no job until it has updated (then the birth runs)", function()
  local env = build({ seed = 9 })
  env.fab.files["colony/VERSION"] = "0.3.1-m3b"
  boot(env)
  local outcome = run(env)
  if outcome ~= "finished" then dump(env) end
  checkBirth(env, outcome)
  T.eq(env.fab.files["colony/VERSION"], "0.3.2-m3c", "the fabricator updated first")
  T.truthy(env.fab.files["colony/log.txt"]:find("update 0.3.1-m3b -> 0.3.2-m3c", 1, true), "logged the update")
end)

T.test("lossy network: birth and first box still complete", function()
  local env = build({ seed = 6, loss = 0.2, dup = 0.1, delay = { 0.05, 1.5 } })
  boot(env)
  local outcome = run(env, 8000)
  if outcome ~= "finished" then dump(env) end
  checkBirth(env, outcome)
end)

-- ------------------------------------------------------------- crash sweeps
local function sweep(label, who, samples, mkopts)
  local clean = build(mkopts())
  boot(clean)
  T.eq(run(clean), "finished", "clean run")
  local total = who == "fab" and clean.fab.ops or newborn(clean).ops
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / samples))
  local bad, n = {}, 0
  for a = 1, total, step do
    for _, phase in ipairs({ "before", "after" }) do
      local env = build(mkopts())
      if who == "fab" then
        env.fab.crash_at, env.fab.crash_phase = a, phase
      else
        env.sim.on_new_turtle = function(m) m.crash_at, m.crash_phase = a, phase end
      end
      boot(env)
      local outcome = run(env, 8000)
      n = n + 1
      local ok, err = pcall(checkBirth, env, outcome)
      if not ok then bad[#bad + 1] = string.format("%s@%d: %s", phase, a, tostring(err)) end
    end
  end
  print(string.format("    (%s: %d %s ops, %d crash scenarios, %d wrong)", label, total, who, n, #bad))
  T.eq(#bad, 0, table.concat(bad, "\n      ", 1, math.min(#bad, 5)))
end

T.test("crash at any fabricator operation during a birth: one newborn, installed, mining", function()
  sweep("fabricator", "fab", 120, function() return { seed = 7 } end)
end)

T.test("crash at any newborn operation (bootstrap, first boot, first box): installed once, mining", function()
  sweep("newborn", "newborn", 150, function() return { seed = 8 } end)
end)

return T
