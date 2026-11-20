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

T.test("no GPS hosts at all: workers fall back to the M1 path and still finish", function()
  local env = W.build({ seed = 7, no_gps = true })
  W.bootAll(env)
  local outcome = W.run(env)
  assertClean(env, outcome)
end)

return T
