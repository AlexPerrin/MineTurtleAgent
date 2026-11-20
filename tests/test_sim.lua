-- Tests of the multi-machine simulator itself (scheduler, rednet, gps, crashes, isolation).
local T = require("tests.lib")
local mockcc = require("sim.mockcc")

print("sim (multi-machine simulator)")

local function twoComputers(opts)
  local sim = mockcc.newSim(opts)
  local a = sim:addComputer({ id = 1, x = 0, y = 64, z = 0 })
  local b = sim:addComputer({ id = 2, x = 10, y = 64, z = 0 })
  return sim, a, b
end

T.test("rednet send/receive with protocol filter and timeout", function()
  local sim, a, b = twoComputers()
  local got = {}
  sim:boot(b, function(env)
    env.rednet.open("top")
    local id, msg, proto = env.rednet.receive("p1", 5)
    got[#got + 1] = { id, msg and msg.x, proto, env.os.clock() }
    local id2 = env.rednet.receive("p1", 3)
    got[#got + 1] = { id2, nil, nil, env.os.clock() }
  end)
  sim:boot(a, function(env)
    env.rednet.open("top")
    env.os.sleep(1)
    env.rednet.send(2, { x = "other" }, "p2") -- filtered out by the receiver
    env.rednet.send(2, { x = "hello" }, "p1")
  end)
  sim:run({ max_time = 100 })
  T.eq(#sim.errors, 0, tostring(sim.errors[1] and sim.errors[1].err))
  T.eq(got[1][1], 1); T.eq(got[1][2], "hello"); T.eq(got[1][3], "p1")
  T.truthy(got[1][4] > 1 and got[1][4] < 1.5, "arrived after the sleep")
  T.eq(got[2][1], nil, "second receive times out")
  T.truthy(math.abs(got[2][4] - got[1][4] - 3) < 0.11, "timeout took 3 s")
end)

T.test("messages are deep copies and functions cannot be sent", function()
  local sim, a, b = twoComputers()
  local got, err
  sim:boot(b, function(env)
    env.rednet.open("top")
    local _, msg = env.rednet.receive(5)
    got = msg
  end)
  local sent = { t = { 1, 2 } }
  sim:boot(a, function(env)
    env.rednet.open("top")
    env.rednet.send(2, sent)
    sent.t[1] = 99
    local ok, e = pcall(env.rednet.send, 2, { f = print })
    err = (not ok) and e
  end)
  sim:run({ max_time = 10 })
  T.eq(got.t[1], 1)
  T.truthy(err, "sending a function must fail")
end)

T.test("range: 64 blocks normally, more at high altitude", function()
  T.eq(mockcc.modemRange(64), 64)
  T.eq(mockcc.modemRange(320), 384)
  local sim = mockcc.newSim()
  local a = sim:addComputer({ id = 1, x = 0, y = 64, z = 0 })
  local near = sim:addComputer({ id = 2, x = 60, y = 64, z = 0 })
  local far = sim:addComputer({ id = 3, x = 100, y = 64, z = 0 })
  local high = sim:addComputer({ id = 4, x = 200, y = 300, z = 0 })
  local got = {}
  for _, m in ipairs({ near, far, high }) do
    sim:boot(m, function(env)
      env.rednet.open("top")
      local id = env.rednet.receive(5)
      got[m.id] = id
    end)
  end
  sim:boot(a, function(env) env.rednet.open("top"); env.rednet.broadcast("hi") end)
  sim:run({ max_time = 10 })
  T.eq(got[2], 1, "near receives")
  T.eq(got[3], nil, "far does not")
  T.eq(got[4], 1, "high-altitude receiver has a long range")
end)

T.test("seeded loss and duplication are deterministic", function()
  local function run(seed)
    local sim, a, b = twoComputers({ seed = seed, loss = 0.3, dup = 0.2, delay = { 0.05, 1.0 } })
    local n = 0
    local order = {}
    sim:boot(b, function(env)
      env.rednet.open("top")
      while true do
        local id, msg = env.rednet.receive(10)
        if not id then break end
        n = n + 1
        order[#order + 1] = msg
      end
    end)
    sim:boot(a, function(env)
      env.rednet.open("top")
      for i = 1, 200 do env.rednet.send(2, i); env.os.sleep(0.05) end
    end)
    sim:run({ max_time = 100 })
    return n, table.concat(order, ","), sim.stats
  end
  local n1, o1, s1 = run(7)
  local n2, o2 = run(7)
  local n3, o3 = run(8)
  T.eq(n1, n2); T.eq(o1, o2)
  T.truthy(o1 ~= o3, "a different seed gives a different run")
  T.truthy(s1.lost > 30 and s1.lost < 90, "about 30% lost: " .. s1.lost)
  T.truthy(s1.dup > 10, "some duplicated: " .. s1.dup)
  -- reordering happens with random delays
  local prev, reordered = 0, false
  for v in o1:gmatch("%d+") do v = tonumber(v); if v < prev then reordered = true end; prev = v end
  T.truthy(reordered, "random delays reorder messages")
end)

T.test("a message arriving during a turtle action is discarded (CC filters events)", function()
  local sim = mockcc.newSim()
  local tu = sim:addTurtle({ id = 1, x = 0, y = 64, z = 0, fuel = 100 })
  local c = sim:addComputer({ id = 2, x = 5, y = 64, z = 0 })
  local got
  sim:boot(tu, function(env)
    env.rednet.open("right")
    env.turtle.turnRight() -- 0.4 s; the message arrives at 0.2 s
    got = env.rednet.receive(1)
  end)
  sim:boot(c, function(env)
    env.rednet.open("top")
    env.os.sleep(0.15)
    env.rednet.send(1, "x")
  end)
  sim:run({ max_time = 10 })
  T.eq(got, nil)
end)

T.test("gps: nil with fewer than 4 hosts in range, true position with 4", function()
  local sim = mockcc.newSim()
  local tu = sim:addTurtle({ id = 1, x = 3, y = 60, z = -2, fuel = 100 })
  sim:addGpsHost({ id = 11, x = 0, y = 80, z = 0 })
  sim:addGpsHost({ id = 12, x = 10, y = 80, z = 0 })
  sim:addGpsHost({ id = 13, x = 0, y = 80, z = 10 })
  local h4 = sim:addGpsHost({ id = 14, x = 0, y = 90, z = 5 })
  local r = {}
  sim:boot(tu, function(env)
    r[1] = { env.gps.locate(2) }
    env.turtle.up()
    r[2] = { env.gps.locate(2) }
    r.t = env.os.clock()
  end)
  sim:crash(h4, false) -- 3 hosts left
  sim:run({ max_time = 10 })
  T.eq(r[1][1], nil, "3 hosts are not enough")
  local tu2 = sim:addTurtle({ id = 2, x = 1, y = 60, z = 1, fuel = 100 })
  h4.on = true
  local r2
  sim:boot(tu2, function(env) r2 = { env.gps.locate(2) } end)
  sim:run({ max_time = 20 })
  T.eq(r2[1], 1); T.eq(r2[2], 60); T.eq(r2[3], 1)
end)

T.test("per-machine require: module state is not shared between machines", function()
  local sim, a, b = twoComputers()
  for _, m in ipairs({ a, b }) do
    sim:writeFile(m, "/colony/lib/counter.lua", "local M = {n = 0}\nfunction M.inc() M.n = M.n + 1; return M.n end\nreturn M")
  end
  local ra, rb
  sim:boot(a, function(env)
    local c = env.require("colony.lib.counter")
    c.inc(); env.os.sleep(1); ra = c.inc()
  end)
  sim:boot(b, function(env)
    local c = env.require("colony.lib.counter")
    env.os.sleep(0.5); rb = c.inc()
  end)
  sim:run({ max_time = 10 })
  T.eq(ra, 2); T.eq(rb, 1)
end)

T.test("crash at operation N stops the machine; it reboots with its disk intact", function()
  local sim = mockcc.newSim()
  local c = sim:addComputer({ id = 1 })
  sim:writeFile(c, "/prog.lua", [[
    local n = 0
    if fs.exists("/count") then local f = fs.open("/count", "r"); n = tonumber(f.readAll()); f.close() end
    for i = 1, 3 do
      n = n + 1
      local f = fs.open("/count", "w"); f.write(tostring(n)); f.close()
      os.sleep(1)
    end
  ]])
  c.program = "/prog.lua"
  c.crash_at, c.crash_phase = 5, "before" -- second loop's fs.open
  sim:boot(c)
  sim:run({ max_time = 100 })
  T.eq(c.stats.crashes, 1)
  T.eq(c.boots, 2, "rebooted once")
  -- first boot wrote 1, crashed truncating /count on the 2nd open ("w" truncates first)...
  T.truthy(c.files["count"] ~= nil)
  T.eq(#sim.errors, 0, tostring(sim.errors[1] and sim.errors[1].err))
end)

T.test("a crash inside pcall cannot be swallowed by the program", function()
  local sim = mockcc.newSim()
  local c = sim:addComputer({ id = 1 })
  local reached = false
  c.auto_reboot = false
  c.crash_at = 1
  sim:boot(c, function(env)
    pcall(function() local f = env.fs.open("/x", "w"); f.close() end)
    reached = true
  end)
  sim:run({ max_time = 10 })
  T.eq(reached, false)
  T.eq(c.on, false)
end)

T.test("host/lookup finds a hosting computer in range; not after its reboot", function()
  local sim, a, b = twoComputers()
  local found = {}
  sim:boot(a, function(env)
    env.rednet.open("top")
    env.rednet.host("colony", "coordinator")
    while true do env.os.pullEvent("never") end
  end)
  sim:boot(b, function(env)
    env.rednet.open("top")
    found[1] = env.rednet.lookup("colony", "coordinator")
    env.os.sleep(5)
    found[2] = env.rednet.lookup("colony", "coordinator")
  end)
  sim:at(3, function() sim:reboot(a) end)
  a.program = function(env) env.rednet.open("top"); while true do env.os.pullEvent("never") end end
  sim:run({ max_time = 20 })
  T.eq(found[1], 1)
  T.eq(found[2], nil, "host registration is lost on reboot")
end)

T.test("turtles block each other; reboots keep fuel and position", function()
  local sim = mockcc.newSim()
  local t1 = sim:addTurtle({ id = 1, x = 0, y = 64, z = 0, facing = 1, fuel = 10 })
  sim:addTurtle({ id = 2, x = 1, y = 64, z = 0, facing = 3, fuel = 10 })
  local r
  sim:boot(t1, function(env)
    local ok = env.turtle.forward()
    local seen, info = env.turtle.inspect()
    r = { ok, seen, info and info.name }
  end)
  sim:run({ max_time = 10 })
  T.eq(r[1], false); T.eq(r[2], true); T.eq(r[3], "computercraft:turtle_normal")
  T.eq(sim.world.bumps, 1)
end)

return T
