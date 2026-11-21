-- M2 scenarios: coordinator + two workers + 4 GPS hosts, two disjoint sites.
local T = require("tests.lib")
local W = require("tests.m2world")
local store = require("colony.lib.store")

print("m2 scenario (coordinator, two workers, gps)")

local function assertClean(env, outcome)
  T.eq(outcome, "finished", "outcome (halts: " .. table.concat(W.halted(env), "; ") .. ")")
  local bad = W.check(env)
  T.eq(#bad, 0, "problems: " .. table.concat(bad, "; "))
end

T.test("two workers mine both sites; ledger, region, tasks, dig log all correct", function()
  local env = W.build({ seed = 1 })
  W.bootAll(env)
  local outcome = W.run(env)
  assertClean(env, outcome)
  print(string.format("    (finished at sim time %.0f s; worker ops %d/%d, coordinator ops %d)",
    env.sim.now, env.workers[1].ops, env.workers[2].ops, env.coord.ops))
  local st = env.coord.files["colony/status.txt"]
  T.truthy(st and st:find("A#2 done 54/54", 1, true), "status file shows the tasks")
end)

T.test("coordinator reboots mid-run (twice) and honours existing leases", function()
  local env = W.build({ seed = 2 })
  W.bootAll(env)
  env.sim:at(60, function() env.sim:reboot(env.coord) end)
  env.sim:at(200, function() env.sim:crash(env.coord) end)
  local outcome = W.run(env)
  assertClean(env, outcome)
  T.truthy(env.coord.boots >= 3)
end)

T.test("coordinator down for 10 minutes: workers keep mining their box and catch up later", function()
  local env = W.build({ seed = 3 })
  W.bootAll(env)
  env.sim:at(30, function() env.sim:crash(env.coord, false) end)
  local mid
  env.sim:at(600, function()
    mid = {}
    for i, t in ipairs(env.workers) do
      local ws = W.load(t, "state")
      mid[i] = { done = ws.task and ws.task.done or 0, outbox = #(ws.outbox or {}) }
    end
    env.sim:boot(env.coord)
  end)
  local outcome = W.run(env)
  assertClean(env, outcome)
  for i = 1, 2 do
    T.truthy(mid[i].done > 0, "worker " .. i .. " kept mining while the coordinator was down")
    T.truthy(mid[i].outbox <= 32, "outbox stays bounded")
  end
end)

T.test("no inventory peripheral: ledger falls back to deposited deltas (audited=false) and still matches", function()
  local env = W.build({ seed = 4 })
  for _, t in ipairs(env.workers) do t.no_inventory_peripheral = true end
  W.bootAll(env)
  local outcome = W.run(env)
  T.eq(outcome, "finished")
  local cs = W.load(env.coord, "coord")
  local led = cs.chests["-1,59,0"]
  T.truthy(led and led.audited == false, "unaudited ledger")
  local chest = W.chestItems(env.world, -1, 59, 0)
  for n, c in pairs(chest) do T.eq(led.items[n] or 0, c, "delta ledger " .. n) end
end)

T.test("a second turtle configured with an occupied site halts with the reason and does nothing", function()
  local env = W.build({ seed = 5 })
  -- worker 2 is (mis)configured for site A as well, at site B's place
  local cfg = W.workerConfig(W.SITES[1])
  env.sim:writeFile(env.workers[2], "/colony/config.cfg", store.serialise(cfg))
  env.workers[2].turtle_state.x, env.workers[2].turtle_state.z = 20, 20 -- somewhere else entirely
  env.world:set(20, 58, 20, nil)
  W.bootAll(env)
  env.sim:run({ max_time = 400 })
  local ws = W.load(env.workers[2], "state")
  T.truthy(env.workers[2].program_done, "worker 2 stopped")
  T.truthy(ws.halt and ws.halt.reason:find("belongs to worker 1", 1, true) or
    tostring(ws.halt and ws.halt.reason):find("outside the allowed area", 1, true),
    "reason: " .. tostring(ws.halt and ws.halt.reason))
  for _, e in ipairs(env.world.log) do T.truthy(e.who ~= 2 or e.op ~= "dig", "worker 2 dug something") end
end)

T.test("an assignment outside the worker's approved region is refused (halt, nothing dug)", function()
  local env = W.build({ seed = 6 })
  -- the coordinator's site A box reaches outside worker 1's approved region
  local ccfg = W.coordConfig()
  ccfg.sites[1].boxes[1] = { x1 = 0, y1 = 50, z1 = 0, x2 = 2, y2 = 60, z2 = 5 }
  env.sim:writeFile(env.coord, "/colony/config.cfg", store.serialise(ccfg))
  W.bootAll(env)
  env.sim:run({ max_time = 300 })
  local ws = W.load(env.workers[1], "state")
  T.truthy(ws.halt and ws.halt.reason:find("outside my approved region", 1, true), tostring(ws.halt and ws.halt.reason))
  for _, e in ipairs(env.world.log) do T.truthy(e.who ~= 1 or e.op ~= "dig", "worker 1 dug something") end
  local cs = W.load(env.coord, "coord")
  T.truthy(cs.workers["1"].halt, "coordinator knows worker 1 halted")
end)

-- The in-game path for turtle 5: an M1 turtle that finished its box gets the
-- worker bundle (code + overwritten config); its old M1 state stays on disk. The
-- coordinator's first box for the site is that same, already empty box.
T.test("an M1 turtle with a finished box (real state shape) becomes a worker and mines on", function()
  local env = W.build({ seed = 8 })
  local s, b1 = W.SITES[1], W.SITES[1].boxes[1]
  local h = s.home
  -- M1 already mined box 1: its drops are in the deposit chest
  local chest = env.world:get(h.x, h.y + 1, h.z).inv.slots
  for x = b1.x1, b1.x2 do for y = b1.y1, b1.y2 do for z = b1.z1, b1.z2 do
    local blk = env.world:get(x, y, z)
    if blk then
      local drop = ({ ["minecraft:stone"] = "minecraft:cobblestone", ["minecraft:coal_ore"] = "minecraft:coal",
        ["minecraft:diamond_ore"] = "minecraft:diamond", ["minecraft:iron_ore"] = "minecraft:raw_iron" })[blk.name]
      local placed = false
      for _, sl in pairs(chest) do
        if sl.name == drop and sl.count < 64 then sl.count = sl.count + 1; placed = true; break end
      end
      if not placed then chest[#chest + 1] = { name = drop, count = 1 } end
      env.world:set(x, y, z, nil)
    end
  end end end
  -- the M1 state as found on turtle 5 (task without id, finished, facing west at home)
  local total = require("colony.skills.mine_region").plan(b1).total
  local m1 = {
    pos = { x = h.x, y = h.y, z = h.z, f = 3 },
    task = { kind = "mine", box = { x1 = b1.x1, y1 = b1.y1, z1 = b1.z1, x2 = b1.x2, y2 = b1.y2, z2 = b1.z2 },
      done = total, total = total, finished = true, fail_streak = 0, skipped = {}, skips = 0 },
    visited = { { b1.x1, h.y, h.z }, { h.x, h.y, h.z } },
  }
  local payload = store.serialise(m1)
  local t = env.workers[1]
  t.turtle_state.facing = 3
  for i = 0, 1 do
    env.sim:writeFile(t, "/colony/data/state." .. i, string.format("COLONY1 %d %d %d\n", 1840 + i, #payload,
      store.checksum(payload)) .. payload)
  end
  W.bootAll(env)
  local outcome = W.run(env)
  assertClean(env, outcome)
  for _, e in ipairs(env.world.log) do
    T.truthy(not (e.who == 1 and e.op == "dig" and e.x <= b1.x2), "dug in the already empty box")
  end
end)

T.test("no GPS hosts at all: workers fall back to the M1 path and still finish", function()
  local env = W.build({ seed = 7, no_gps = true })
  W.bootAll(env)
  local outcome = W.run(env)
  assertClean(env, outcome)
end)

return T
