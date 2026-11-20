-- colony/lib/net.lua on the multi-machine simulator.
local T = require("tests.lib")
local mockcc = require("sim.mockcc")

print("net (protocol library)")

local LIBS = { "colony/lib/store.lua", "colony/lib/net.lua" }

local function setup(opts)
  local sim = mockcc.newSim(opts)
  local srv = sim:addComputer({ id = 1, x = 0, y = 64, z = 0 })
  local cli = sim:addComputer({ id = 2, x = 20, y = 64, z = 0 })
  sim:install(srv, LIBS)
  sim:install(cli, LIBS)
  return sim, srv, cli
end

-- an idempotent echo/counter server using the reply cache
local function server(stats)
  return function(env)
    local net = env.require("colony.lib.net")
    local n = net.new()
    assert(n:open())
    local cache = {}
    while true do
      local from, msg = n:receive(1000)
      if from then
        local cached = net.cacheGet(cache, from, msg.rid)
        if cached then
          stats.cached = stats.cached + 1
          n:send(from, cached)
        else
          stats.handled = stats.handled + 1
          stats.sum = stats.sum + (msg.add or 0)
          local reply = { t = "ack", rid = msg.rid, sum = stats.sum }
          net.cachePut(cache, from, msg.rid, reply, 8)
          n:send(from, reply)
        end
      end
    end
  end
end

T.test("request/response survives 30% loss, duplication and reordering; effects happen once", function()
  local sim, srv, cli = setup({ seed = 3, loss = 0.3, dup = 0.2, delay = { 0.05, 0.8 } })
  local stats = { handled = 0, cached = 0, sum = 0 }
  local replies, failures = 0, 0
  sim:boot(srv, server(stats))
  sim:boot(cli, function(env)
    local net = env.require("colony.lib.net")
    local n = net.new({ timeout = 1, tries = 12, backoff_max = 4 })
    assert(n:open())
    for i = 1, 40 do
      local r = n:request(1, { t = "add", add = 1 })
      if r then replies = replies + 1 else failures = failures + 1 end
    end
  end)
  sim:run({ max_time = 3000 })
  T.eq(#sim.errors, 0, tostring(sim.errors[1] and sim.errors[1].err))
  T.eq(failures, 0, "every request eventually answered")
  T.eq(replies, 40)
  T.eq(stats.sum, 40, "each request applied exactly once")
  T.truthy(stats.cached > 0, "retries/duplicates hit the cache")
end)

T.test("request gives up after its tries with exponential backoff", function()
  local sim, srv, cli = setup()
  local res, err, took
  sim:boot(cli, function(env)
    local n = env.require("colony.lib.net").new({ timeout = 1, tries = 4, backoff_max = 4 })
    assert(n:open())
    local t0 = env.os.clock()
    res, err = n:request(1, { t = "add" })
    took = env.os.clock() - t0
  end)
  sim:run({ max_time = 100 })
  T.eq(res, nil); T.eq(err, "timeout")
  T.truthy(took >= 1 + 2 + 4 + 4 - 0.01 and took < 12, "1+2+4+4 s of waiting, took " .. tostring(took))
end)

T.test("malformed, spoofed and oversized messages are dropped", function()
  local sim, srv, cli = setup()
  local got = {}
  local sendErr
  sim:boot(srv, function(env)
    local n = env.require("colony.lib.net").new()
    assert(n:open())
    while true do
      local from, msg = n:receive(20)
      if not from then break end
      got[#got + 1] = msg.t
    end
  end)
  sim:boot(cli, function(env)
    local net = env.require("colony.lib.net")
    local n = net.new()
    assert(n:open())
    env.rednet.send(1, "just a string", net.PROTOCOL)
    env.rednet.send(1, { v = 1, t = "x", from = 99 }, net.PROTOCOL) -- spoofed sender
    env.rednet.send(1, { v = 2, t = "x", from = 2 }, net.PROTOCOL)  -- wrong version
    env.rednet.send(1, { v = 1, t = "big", from = 2, pad = string.rep("a", 20000) }, net.PROTOCOL)
    local ok, e = n:send(1, { t = "big2", pad = string.rep("a", 20000) })
    sendErr = (not ok) and e
    n:send(1, { t = "good" })
  end)
  sim:run({ max_time = 100 })
  T.eq(#got, 1); T.eq(got[1], "good")
  T.truthy(sendErr and sendErr:find("too large"), "send refuses an oversized message")
end)

T.test("outbox is bounded and coalesces progress and audited snapshots", function()
  local sim, srv, cli = setup()
  local list
  sim:boot(cli, function(env)
    local n = env.require("colony.lib.net").new()
    local l = {}
    n:enqueue(l, { t = "progress", task = "A1", done = 1 }, 5)
    n:enqueue(l, { t = "ledger", audited = true, chest_key = "c1", items = { a = 1 } }, 5)
    n:enqueue(l, { t = "progress", task = "A1", done = 2 }, 5)  -- replaces done=1
    n:enqueue(l, { t = "ledger", audited = true, chest_key = "c1", items = { a = 2 } }, 5) -- replaces
    n:enqueue(l, { t = "task_done", task = "A1" }, 5)
    n:enqueue(l, { t = "halt", reason = "x" }, 5)
    n:enqueue(l, { t = "ledger", audited = false, chest_key = "c1", items = { a = 1 } }, 5)
    n:enqueue(l, { t = "progress", task = "A2", done = 1 }, 5)  -- full: drops progress A1
    n:enqueue(l, { t = "hello" }, 5) -- full: drops progress A2 (progress goes first)
    n:enqueue(l, { t = "hello2" }, 5) -- full, no progress left: drops the audited snapshot
    list = l
  end)
  sim:run({ max_time = 10 })
  local kinds = {}
  for _, e in ipairs(list) do kinds[#kinds + 1] = e.t .. (e.task and (":" .. e.task) or "") end
  T.eq(table.concat(kinds, " "), "task_done:A1 halt ledger hello hello2")
  local rids = {}
  for _, e in ipairs(list) do T.truthy(e.rid and not rids[e.rid], "unique rid"); rids[e.rid] = true end
end)

T.test("reply cache is bounded per sender", function()
  local sim, srv = setup()
  local ok
  sim:boot(srv, function(env)
    local net = env.require("colony.lib.net")
    local c = {}
    for i = 1, 20 do net.cachePut(c, 5, "r" .. i, { n = i }, 8) end
    ok = net.cacheGet(c, 5, "r20").n == 20 and net.cacheGet(c, 5, "r12") == nil
      and net.cacheGet(c, 5, "r13").n == 13 and #c["5"] == 8
  end)
  sim:run({ max_time = 10 })
  T.truthy(ok)
end)

return T
