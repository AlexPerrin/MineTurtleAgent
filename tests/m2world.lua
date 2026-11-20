-- M2 test world: one coordinator, two workers on two disjoint sites, 4 GPS hosts.
--
-- Site A: home (-1,58,0) exit east, boxes A#1 x0..2 and A#2 x3..5 (y50..58, z0..5)
-- Site B: the same shifted by z+12.
-- Chests above (deposit) and below (fuel) each home. Stone everywhere else.
local mockcc = require("sim.mockcc")
local store = require("colony.lib.store")

local W = {}

W.FUEL_ITEMS = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true, ["minecraft:coal_block"] = true }

local function site(id, dz)
  return {
    id = id,
    home = { x = -1, y = 58, z = dz, f = 1 },
    region = { x1 = 0, y1 = 50, z1 = dz, x2 = 5, y2 = 58, z2 = dz + 5 },
    boxes = {
      { x1 = 0, y1 = 50, z1 = dz, x2 = 2, y2 = 58, z2 = dz + 5 },
      { x1 = 3, y1 = 50, z1 = dz, x2 = 5, y2 = 58, z2 = dz + 5 },
    },
  }
end
W.SITES = { site("A", 0), site("B", 12) }

-- every .lua file under colony/ in the repo
function W.colonyFiles()
  local list = {}
  local p = io.popen and io.popen("find colony -name '*.lua' | sort")
  if p then
    for line in p:lines() do list[#list + 1] = line end
    p:close()
  end
  assert(#list > 5, "cannot list colony files")
  return list
end

local function readRepo(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
W.readRepo = readRepo

function W.installCode(sim, m, version)
  sim:install(m, W.colonyFiles())
  sim:writeFile(m, "/colony/VERSION", version or "0.2.0-m2")
  sim:writeFile(m, "/startup.lua", readRepo("tools/root_startup.lua"))
  m.program = "/startup.lua"
end

function W.workerConfig(s, extra)
  local cfg = { site = s.id, region = mockcc.deepcopy(s.region), home = mockcc.deepcopy(s.home),
    gps = { enabled = true } }
  for k, v in pairs(extra or {}) do cfg[k] = v end
  return cfg
end

function W.coordConfig(extra)
  local sites = {}
  for _, s in ipairs(W.SITES) do
    sites[#sites + 1] = { id = s.id, home = { x = s.home.x, y = s.home.y, z = s.home.z },
      boxes = mockcc.deepcopy(s.boxes) }
  end
  local cfg = { role = "coordinator", sites = sites, lease_s = 300 }
  for k, v in pairs(extra or {}) do cfg[k] = v end
  return cfg
end

-- opts: seed, loss, dup, delay, gps_loss, no_gps, worker_cfg, coord_cfg, version
function W.build(opts)
  opts = opts or {}
  local world = mockcc.newWorld()
  world:fillBox(-4, 46, -4, 10, 62, 24, "minecraft:stone")
  for i, s in ipairs(W.SITES) do
    local dz = s.home.z
    world:set(2, 55, dz + 2, "minecraft:coal_ore")
    world:set(3, 52, dz + 4, "minecraft:coal_ore")
    world:set(4, 56, dz + 1, "minecraft:iron_ore")
    world:set(1, 51, dz + 5, "minecraft:diamond_ore")
    world:set(-1, 58, dz, nil)
    world:set(0, 58, dz, nil)
    world:set(-1, 59, dz, "minecraft:chest")
    world:set(-1, 57, dz, "minecraft:chest")
    world:get(-1, 57, dz).inv.slots[1] = { name = "minecraft:coal", count = opts.coal or 64 }
  end
  local sim = mockcc.newSim({ world = world, seed = opts.seed, loss = opts.loss, dup = opts.dup,
    delay = opts.delay, gps_loss = opts.gps_loss })
  local env = { sim = sim, world = world, workers = {} }

  -- snapshot of what each site's boxes contain (for item accounting)
  env.expected = {}
  for _, s in ipairs(W.SITES) do
    local exp = {}
    for _, b in ipairs(s.boxes) do
      for x = b.x1, b.x2 do for y = b.y1, b.y2 do for z = b.z1, b.z2 do
        local blk = world:get(x, y, z)
        if blk then
          local drop = ({ ["minecraft:stone"] = "minecraft:cobblestone", ["minecraft:coal_ore"] = "minecraft:coal",
            ["minecraft:iron_ore"] = "minecraft:raw_iron", ["minecraft:diamond_ore"] = "minecraft:diamond" })[blk.name] or blk.name
          exp[drop] = (exp[drop] or 0) + 1
        end
      end end end
    end
    env.expected[s.id] = exp
  end

  local c = sim:addComputer({ id = 10, x = 8, y = 63, z = 8 })
  W.installCode(sim, c, opts.coord_version or opts.version)
  sim:writeFile(c, "/colony/config.cfg", store.serialise(W.coordConfig(opts.coord_cfg)))
  env.coord = c
  if not opts.no_gps then
    env.gps = {
      sim:addGpsHost({ id = 11, x = -10, y = 70, z = -10 }),
      sim:addGpsHost({ id = 12, x = 20, y = 70, z = -10 }),
      sim:addGpsHost({ id = 13, x = -10, y = 70, z = 30 }),
      sim:addGpsHost({ id = 14, x = 5, y = 90, z = 8 }),
    }
  end
  for i, s in ipairs(W.SITES) do
    local t = sim:addTurtle({ id = i, x = s.home.x, y = s.home.y, z = s.home.z, facing = (i == 1) and 2 or 0,
      fuel = opts.fuel or 120 })
    W.installCode(sim, t, opts.version)
    sim:writeFile(t, "/colony/config.cfg", store.serialise(W.workerConfig(s, opts.worker_cfg)))
    env.workers[i] = t
    t.site = s
  end
  return env
end

function W.bootAll(env, startDelay)
  local sim = env.sim
  sim:boot(env.coord)
  for i, t in ipairs(env.workers) do
    sim:at((startDelay or 1) * i, function() sim:boot(t) end)
  end
end

-- Load a store (two-slot) straight from a machine's disk, like Store:load.
function W.load(m, name, dir)
  dir = dir or "colony/data"
  local best, bestSeq
  for i = 0, 1 do
    local raw = m.files[dir .. "/" .. name .. "." .. i]
    if raw then
      local nl = raw:find("\n", 1, true)
      if nl then
        local magic, seq, len, sum = raw:sub(1, nl - 1):match("^(%S+) (%d+) (%d+) (%d+)$")
        local payload = raw:sub(nl + 1)
        if magic == "COLONY1" and #payload == tonumber(len) and store.checksum(payload) == tonumber(sum) then
          local data = store.unserialise(payload)
          if type(data) == "table" and (not bestSeq or tonumber(seq) > bestSeq) then best, bestSeq = data, tonumber(seq) end
        end
      end
    end
  end
  return best
end

-- Is everything finished? (all tasks done, workers idle with empty outboxes)
function W.finished(env)
  local cs = W.load(env.coord, "coord")
  if not cs then return false end
  for _, id in ipairs(cs.order or {}) do
    if cs.tasks[id].status ~= "done" then return false end
  end
  for _, t in ipairs(env.workers) do
    local ws = W.load(t, "state")
    if not ws or ws.assigned or (ws.outbox and #ws.outbox > 0) then return false end
  end
  return true
end

-- Has some worker stopped for good (program ended with a halt)?
function W.halted(env)
  local r = {}
  for _, t in ipairs(env.workers) do
    local ws = W.load(t, "state")
    if t.program_done and t.on then
      r[#r + 1] = string.format("worker %d: %s", t.id, tostring(ws and ws.halt and ws.halt.reason or t.error or "ended"))
    end
  end
  if env.coord.program_done and env.coord.on then
    r[#r + 1] = "coordinator ended: " .. tostring(env.coord.error or env.coord.files["colony/last_error.txt"])
  end
  return r
end

-- Run until finished, a halt, or the time limit. Returns "finished" | "halted" | "timeout".
function W.run(env, maxTime)
  local outcome = "timeout"
  env.sim:run({ max_time = maxTime or 20000, check_every = 20, ["until"] = function()
    if W.finished(env) then outcome = "finished"; return true end
    if #W.halted(env) > 0 then outcome = "halted"; return true end
    return false
  end })
  return outcome
end

local function chestItems(world, x, y, z)
  local r = {}
  local b = world:get(x, y, z)
  if b and b.inv then
    for _, s in pairs(b.inv.slots) do r[s.name] = (r[s.name] or 0) + s.count end
  end
  return r
end
W.chestItems = chestItems

-- All correctness checks of a finished run. Returns a list of problems (empty = ok).
-- safetyOnly: only what must hold even for a run that halted (no region
-- violations, no collisions, no lost items, no program errors, dig log complete).
function W.check(env, safetyOnly)
  local bad = {}
  local function fail(s) bad[#bad + 1] = s end
  local world = env.world
  if #env.sim.errors > 0 then fail("program error: " .. env.sim.errors[1].err) end
  for _, m in ipairs(env.sim.machines) do
    if m.files["colony/last_error.txt"] then fail("machine " .. m.id .. " last_error: " .. m.files["colony/last_error.txt"]) end
  end
  -- boxes fully mined
  for _, s in ipairs(safetyOnly and {} or W.SITES) do
    for j, b in ipairs(s.boxes) do
      local n = 0
      for x = b.x1, b.x2 do for y = b.y1, b.y2 do for z = b.z1, b.z2 do
        if world:get(x, y, z) then n = n + 1 end
      end end end
      if n > 0 then fail(string.format("box %s#%d has %d blocks left", s.id, j, n)) end
    end
  end
  -- region: every dig/move of a turtle inside its own site's boxes (moves: or home)
  for _, t in ipairs(env.workers) do
    local s = t.site
    for _, e in ipairs(world.log) do
      if e.who == t.id then
        local inBox = false
        for _, b in ipairs(s.boxes) do
          if e.x >= b.x1 and e.x <= b.x2 and e.y >= b.y1 and e.y <= b.y2 and e.z >= b.z1 and e.z <= b.z2 then inBox = true end
        end
        local home = e.x == s.home.x and e.y == s.home.y and e.z == s.home.z
        if e.op == "place" or (e.op == "dig" and not inBox) or (e.op == "move" and not (inBox or home)) then
          fail(string.format("turtle %d %s at %d,%d,%d outside its site", t.id, e.op, e.x, e.y, e.z))
        end
      end
    end
  end
  if world.bumps > 0 then fail("turtles bumped into each other " .. world.bumps .. " times") end
  if #world.lost > 0 then fail("items lost: " .. #world.lost) end
  if safetyOnly then
    W.checkDigLog(env, fail)
    return bad
  end
  -- tasks: each completed exactly once
  local cs = W.load(env.coord, "coord")
  for _, id in ipairs(cs.order) do
    local t = cs.tasks[id]
    if t.status ~= "done" or t.completions ~= 1 then
      fail(string.format("task %s status %s completions %s", id, t.status, tostring(t.completions)))
    end
  end
  -- ledger == audited chest contents == world truth (non-fuel items)
  for i, s in ipairs(W.SITES) do
    local h = s.home
    local key = string.format("%d,%d,%d", h.x, h.y + 1, h.z)
    local chest = chestItems(world, h.x, h.y + 1, h.z)
    local led = cs.chests[key]
    if not led then fail("no ledger for chest " .. key)
    else
      if not led.audited then fail("ledger for " .. key .. " not audited") end
      local names = {}
      for n in pairs(chest) do names[n] = true end
      for n in pairs(led.items) do names[n] = true end
      for n in pairs(names) do
        if (chest[n] or 0) ~= (led.items[n] or 0) then
          fail(string.format("ledger %s: %s ledger %d chest %d", key, n, led.items[n] or 0, chest[n] or 0))
        end
      end
    end
    local t = env.workers[i]
    local have = {}
    for n, c in pairs(chest) do have[n] = (have[n] or 0) + c end
    for _, sl in pairs(t.turtle_state.inv.slots) do have[sl.name] = (have[sl.name] or 0) + sl.count end
    for n, c in pairs(env.expected[s.id]) do
      if not W.FUEL_ITEMS[n] and (have[n] or 0) ~= c then
        fail(string.format("site %s: %s mined %d accounted %d", s.id, n, c, have[n] or 0))
      end
    end
  end
  W.checkDigLog(env, fail)
  return bad
end

-- dig log covers every real dig of each turtle
function W.checkDigLog(env, fail)
  local world = env.world
  local diglog = require("colony.lib.diglog")
  for _, t in ipairs(env.workers) do
    local logged = {}
    for _, d in ipairs(diglog.parse((t.files["colony/digs.log.old"] or "") .. (t.files["colony/digs.log"] or ""))) do
      logged[d[1] .. "," .. d[2] .. "," .. d[3]] = true
    end
    for _, e in ipairs(world.log) do
      if e.who == t.id and e.op == "dig" and not logged[e.x .. "," .. e.y .. "," .. e.z] then
        fail(string.format("turtle %d dug %d,%d,%d without a dig log entry", t.id, e.x, e.y, e.z))
        break
      end
    end
  end
end

return W
