local T = require("tests.lib")
local mockcc = require("sim.mockcc")

print("store")

T.test("round trip of nested data", function()
  local m = mockcc.newMachine()
  local ok, err = m:boot(function()
    local store = require("colony.lib.store")
    local s = store.open("/d", "state")
    assert(s:load() == nil)
    local data = { a = 1, b = "x\ny\"z", c = { 1, 2, 3, { d = true } }, [5] = 0.5, neg = -7 }
    s:save(data)
    local s2 = store.open("/d", "state")
    local got = s2:load()
    T.eq(got.a, 1); T.eq(got.b, "x\ny\"z"); T.eq(got.c[4].d, true)
    T.eq(got[5], 0.5); T.eq(got.neg, -7); T.eq(s2.seq, 1)
  end)
  assert(ok, tostring(err))
end)

T.test("rejects NaN and functions", function()
  local m = mockcc.newMachine()
  local ok, err = m:boot(function()
    local store = require("colony.lib.store")
    assert(not pcall(store.serialise, { x = 0 / 0 }))
    assert(not pcall(store.serialise, { f = print }))
  end)
  assert(ok, tostring(err))
end)

T.test("crash at every operation of a save never loses the last good state", function()
  -- first measure how many operations one save takes
  local probe = mockcc.newMachine()
  local ops
  probe:boot(function()
    local s = require("colony.lib.store").open("/d", "state")
    s:save({ v = 1 })
    local before = probe.ops
    s:save({ v = 2 })
    ops = probe.ops - before
  end)
  T.truthy(ops and ops > 0)

  for _, phase in ipairs({ "before", "after" }) do
    for k = 1, ops do
      local m = mockcc.newMachine()
      m:boot(function()
        require("colony.lib.store").open("/d", "state"):save({ v = 1 })
        require("colony.lib.store").open("/d", "state"):save({ v = 1.5 })
      end)
      m.crash_phase = phase
      m.crash_at = m.ops + k
      local ok, err = m:boot(function()
        local s = require("colony.lib.store").open("/d", "state")
        s:load()
        s:save({ v = 2 })
      end)
      T.truthy(not ok and err == mockcc.CRASH, "expected injected crash at op " .. k)
      -- reboot: must be able to load v=1.5 or v=2, never nil/garbage
      local seen
      m:boot(function()
        local s = require("colony.lib.store").open("/d", "state")
        local d = s:load()
        T.truthy(d, "state lost after crash at op " .. k .. " (" .. phase .. ")")
        seen = d.v
        -- and it must be possible to keep saving afterwards
        s:save({ v = 3 })
        T.eq(require("colony.lib.store").open("/d", "state"):load().v, 3)
      end)
      T.truthy(seen == 1.5 or seen == 2, "unexpected state " .. tostring(seen))
    end
  end
end)

T.test("a corrupted newest slot falls back to the older one", function()
  local m = mockcc.newMachine()
  m:boot(function()
    local s = require("colony.lib.store").open("/d", "state")
    s:save({ v = 1 }); s:save({ v = 2 })
  end)
  -- damage the newest slot (seq 2 -> slot 0)
  m.files["d/state.0"] = m.files["d/state.0"]:sub(1, -4) .. "XXX"
  m:boot(function()
    local d = require("colony.lib.store").open("/d", "state"):load()
    T.eq(d.v, 1)
  end)
end)

return T
