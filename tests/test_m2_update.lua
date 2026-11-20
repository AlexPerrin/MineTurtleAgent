-- Self-update: the coordinator serves a newer version; workers fetch, verify,
-- install and reboot. Corrupted chunks never install; a crash at any point of
-- an install leaves old or new code, never a mix.
local T = require("tests.lib")
local W = require("tests.m2world")

print("m2 self-update")

local NEW = "0.2.1-test"
local PIN = { net = { coordinator = 10 } } -- self-update needs a pinned coordinator id

-- give the coordinator a newer code set: one changed file, one new file
local function newerCoordinator(env)
  local c = env.coord
  c.files["colony/VERSION"] = NEW
  c.files["colony/lib/log.lua"] = c.files["colony/lib/log.lua"] .. "-- updated in " .. NEW .. "\n"
  -- a new module larger than one chunk (checks multi-chunk transfer)
  c.files["colony/lib/extra.lua"] = "return {\n" .. string.rep("  'padding padding padding',\n", 400) .. "}\n"
end

-- worker files vs coordinator files: "new", "old" or "mixed"
local function codeState(env, w, old)
  local nNew, nOld, n = 0, 0, 0
  for p, data in pairs(env.coord.files) do
    if p:match("^colony/.*%.lua$") and not p:match("^colony/data/") then
      n = n + 1
      if w.files[p] == data then nNew = nNew + 1 end
      if w.files[p] == old[p] then nOld = nOld + 1 end
    end
  end
  for p in pairs(w.files) do
    if p:sub(-4) == ".new" then return "stray .new file " .. p end
  end
  if w.files["colony/update.commit"] then return "commit file left" end
  if nNew == n and w.files["colony/VERSION"] == NEW then return "new" end
  -- old: every file the old version had is unchanged and the new file is absent
  local allOld = w.files["colony/VERSION"] ~= NEW and w.files["colony/lib/extra.lua"] == nil
  for p, data in pairs(old) do if w.files[p] ~= data then allOld = false end end
  if allOld then return "old" end
  return "mixed"
end

local function snapshot(w)
  local r = {}
  for p, d in pairs(w.files) do if p:match("^colony/.*%.lua$") then r[p] = d end end
  return r
end

T.test("workers update from the coordinator, reboot into the new code and finish the job", function()
  local env = W.build({ seed = 11, worker_cfg = PIN })
  newerCoordinator(env)
  local old = snapshot(env.workers[1])
  W.bootAll(env)
  local outcome = W.run(env)
  T.eq(outcome, "finished", table.concat(W.halted(env), "; "))
  T.eq(#W.check(env), 0, table.concat(W.check(env), "; "))
  for _, w in ipairs(env.workers) do
    T.eq(codeState(env, w, old), "new")
    T.truthy(w.boots >= 2, "worker rebooted after the update")
    T.truthy(w.files["colony/log.txt"]:find("updated to " .. NEW, 1, true))
  end
end)

T.test("a corrupted chunk never installs; the worker keeps mining on the old code", function()
  local env = W.build({ seed = 12, worker_cfg = PIN })
  newerCoordinator(env)
  local old = snapshot(env.workers[1])
  local tampered = 0
  env.sim.net.tamper = function(msg)
    if type(msg) == "table" and msg.t == "file" and type(msg.data) == "string" and #msg.data > 100 then
      local b = msg.data:byte(50)
      msg.data = msg.data:sub(1, 49) .. string.char((b + 1) % 256) .. msg.data:sub(51)
      tampered = tampered + 1
    end
    return msg
  end
  W.bootAll(env)
  local outcome = W.run(env)
  T.eq(outcome, "finished", table.concat(W.halted(env), "; "))
  T.truthy(tampered > 0, "chunks were corrupted in transit")
  for _, w in ipairs(env.workers) do
    T.eq(codeState(env, w, old), "old")
    T.truthy(w.files["colony/log.txt"]:find("checksum mismatch", 1, true), "logged the mismatch")
  end
end)

T.test("a crash at any operation of the update leaves old or new code, never a mix", function()
  -- find the operation window of worker 1's update (boot .. its update reboot)
  local probe = W.build({ seed = 13, worker_cfg = PIN })
  newerCoordinator(probe)
  W.bootAll(probe)
  probe.sim:run({ max_time = 120 })
  local w1 = probe.workers[1]
  T.truthy(w1.kills and w1.kills[1], "worker rebooted for the update")
  local endOp = w1.kills[1].ops
  local step = 1
  local counts = { new = 0 }
  local runs = 0
  for _, phase in ipairs({ "before", "after" }) do
    for k = math.max(1, endOp - 150), endOp, step do
      runs = runs + 1
      local env = W.build({ seed = 13, worker_cfg = PIN })
      newerCoordinator(env)
      local old = snapshot(env.workers[1])
      local w = env.workers[1]
      w.crash_at, w.crash_phase = k, phase
      W.bootAll(env)
      env.sim:run({ max_time = 400 })
      local st = codeState(env, w, old)
      counts[st] = (counts[st] or 0) + 1
      T.eq(st, "new", "after a crash at op " .. k .. " " .. phase .. " (and a reboot)")
      T.eq(#env.sim.errors, 0, tostring(env.sim.errors[1] and env.sim.errors[1].err))
    end
  end
  print(string.format("    (%d crash points in the update window, all ended on the new code)", runs))
end)

T.test("without a pinned coordinator id the worker never updates", function()
  local env = W.build({ seed = 14 })
  newerCoordinator(env)
  local old = snapshot(env.workers[1])
  W.bootAll(env)
  T.eq(W.run(env), "finished")
  T.eq(codeState(env, env.workers[1], old), "old")
  T.truthy(env.workers[1].files["colony/log.txt"]:find("self-update off", 1, true))
end)

return T
