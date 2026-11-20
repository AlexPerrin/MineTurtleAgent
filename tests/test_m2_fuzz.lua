-- M2 fuzz: crash any machine at sampled operations; lossy, duplicating,
-- delaying network with coordinator reboots. Every run must finish correctly or
-- halt SAFELY (no violation, no loss) with a reason. Hangs/timeouts are failures.
-- FUZZ=1 runs many more samples.
local T = require("tests.lib")
local W = require("tests.m2world")

print("m2 fuzz (crashes, lossy network)")

local BIG = os.getenv("FUZZ") ~= nil

-- classify one finished sim run
local function judge(env, outcome, label, stats)
  stats.runs = stats.runs + 1
  if outcome == "finished" then
    local bad = W.check(env)
    if #bad > 0 then
      stats.wrong[#stats.wrong + 1] = label .. ": " .. table.concat(bad, "; ")
    else
      stats.ok = stats.ok + 1
    end
  elseif outcome == "halted" then
    local bad = W.check(env, true)
    if #bad > 0 then
      stats.wrong[#stats.wrong + 1] = label .. " (halted UNSAFELY): " .. table.concat(bad, "; ")
    else
      stats.halts[#stats.halts + 1] = label .. ": " .. table.concat(W.halted(env), "; ")
    end
  else
    stats.wrong[#stats.wrong + 1] = label .. ": timeout (neither finished nor halted)"
  end
end

local function newStats() return { runs = 0, ok = 0, halts = {}, wrong = {} } end

local function report(name, stats)
  print(string.format("    (%s: %d runs, %d finished correctly, %d safe halts, %d WRONG)",
    name, stats.runs, stats.ok, #stats.halts, #stats.wrong))
  for i = 1, math.min(#stats.halts, 8) do print("      safe halt: " .. stats.halts[i]) end
  for i = 1, math.min(#stats.wrong, 8) do print("      WRONG: " .. stats.wrong[i]) end
end

-- op counts of a clean run per machine
local function cleanOps()
  local env = W.build({ seed = 1 })
  W.bootAll(env)
  assert(W.run(env) == "finished")
  return { env.workers[1].ops, env.workers[2].ops, env.coord.ops }
end

T.test("crash each machine (both workers, coordinator) at sampled operations, both phases", function()
  local ops = cleanOps()
  local K = BIG and 60 or 10
  local stats = newStats()
  local crashed = 0
  for mi = 1, 3 do
    for _, phase in ipairs({ "before", "after" }) do
      for i = 1, K do
        local k = math.max(1, math.floor(ops[mi] * (i - 0.5) / K) + (mi * 7 + i * 3) % 11)
        local env = W.build({ seed = 100 + i })
        local m = (mi == 3) and env.coord or env.workers[mi]
        m.crash_at, m.crash_phase = k, phase
        W.bootAll(env)
        local outcome = W.run(env)
        crashed = crashed + m.stats.crashes
        judge(env, outcome, string.format("%s op %d %s", mi == 3 and "coordinator" or ("worker " .. mi), k, phase), stats)
      end
    end
  end
  report("single crashes", stats)
  T.eq(crashed, stats.runs, "every run had its injected crash")
  T.eq(#stats.wrong, 0, "wrong outcomes")
  T.truthy(#stats.halts <= stats.runs * 0.05, "safe halts must be rare: " .. #stats.halts)
end)

T.test("lossy network (20% loss, 10% dup, delays) + coordinator reboot + a worker crash", function()
  local N = BIG and 60 or 8
  local stats = newStats()
  local rng = require("sim.mockcc").newRng(4242)
  for seed = 1, N do
    local env = W.build({ seed = seed, loss = 0.2, dup = 0.1, delay = { 0.05, 1.5 }, gps_loss = 0.02 })
    local victim = env.workers[1 + seed % 2]
    victim.crash_at = 200 + math.floor(rng() * 4500)
    victim.crash_phase = (seed % 3 == 0) and "after" or "before"
    W.bootAll(env)
    local t = 30 + math.floor(rng() * 250)
    env.sim:at(t, function() env.sim:reboot(env.coord) end)
    local outcome = W.run(env, 40000)
    judge(env, outcome, string.format("seed %d (worker %d crash op %d, coord reboot t=%d)", seed, victim.id,
      victim.crash_at or -1, t), stats)
    if seed == 1 then
      local s = env.sim.stats
      print(string.format("    (seed 1 network: %d sent, %d lost, %d duplicated)", s.sent, s.lost, s.dup))
    end
  end
  report("lossy network", stats)
  T.eq(#stats.wrong, 0, "wrong outcomes")
  T.truthy(#stats.halts <= math.max(1, stats.runs * 0.1), "safe halts must be rare: " .. #stats.halts)
end)

T.test("repeated crashes of every machine on a lossy network", function()
  local N = BIG and 20 or 4
  local stats = newStats()
  for seed = 1, N do
    local env = W.build({ seed = 500 + seed, loss = 0.1, dup = 0.05, delay = { 0.05, 1.0 } })
    W.bootAll(env)
    -- every 90 s of sim time, crash one machine (round robin incl. a GPS host)
    local victims = { env.workers[1], env.coord, env.workers[2], env.gps[1] }
    local n = 0
    local function tick()
      n = n + 1
      local m = victims[(n + seed) % #victims + 1]
      if m.on then env.sim:crash(m) end
      if n < 8 then env.sim:at(env.sim.now + 90, tick) end
    end
    env.sim:at(45 + seed * 7, tick)
    local outcome = W.run(env, 40000)
    judge(env, outcome, "seed " .. seed, stats)
  end
  report("repeated crashes", stats)
  T.eq(#stats.wrong, 0, "wrong outcomes")
end)

return T
