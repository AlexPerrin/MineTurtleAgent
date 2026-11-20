local T = require("tests.lib")
local H = require("tests.helpers")
local mockcc = require("sim.mockcc")

print("recovery (crash injection)")

local function boot(m)
  local result, why, pos
  local ok, err = m:boot(function()
    local core = require("colony.core")
    local ctx = core.newContext()
    local res, w = core.boot(ctx)
    if res == "ok" then
      -- right after recovery the believed position must equal the truth
      local t = m:truth()
      local p = ctx.state.pos
      assert(p.x == t.x and p.y == t.y and p.z == t.z, string.format(
        "position mismatch after recovery: believed %d,%d,%d truth %d,%d,%d",
        p.x, p.y, p.z, t.x, t.y, t.z))
      if p.f ~= nil then
        assert(p.f == t.facing, "facing mismatch after recovery: " .. tostring(p.f) .. " vs " .. t.facing)
      end
      local mine = require("colony.skills.mine_region")
      res, w = mine.run(ctx)
    end
    result, why = res, w
  end)
  return ok, err, result, why
end

-- total number of operations of an uninterrupted run
local function totalOps()
  local m = H.build()
  local ok, err, result = boot(m)
  assert(ok and result == "done", tostring(err) .. tostring(result))
  return m.ops
end

local function runWithCrashAt(k, phase)
  local m, world = H.build()
  m.crash_at, m.crash_phase = k, phase
  local result, why
  local crashes = 0
  for attempt = 1, 6 do
    local ok, err, r, w = boot(m)
    if ok then result, why = r, w; break end
    if err == mockcc.CRASH then crashes = crashes + 1 else error(tostring(err), 0) end
  end
  return m, world, result, why, crashes
end

T.test("single crash at sampled points always recovers and finishes correctly", function()
  local total = totalOps()
  print("    (uninterrupted run = " .. total .. " operations)")
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / 260))
  local halted = {}
  local runs = 0
  for _, phase in ipairs({ "before", "after" }) do
    for k = 1, total, step do
      runs = runs + 1
      local m, world, result, why, crashes = runWithCrashAt(k, phase)
      if result ~= "done" then
        halted[#halted + 1] = string.format("op %d %s: %s %s", k, phase, tostring(result), tostring(why))
      else
        T.eq(H.regionBlocks(world), 0, "region not fully mined after crash at " .. k .. " " .. phase)
        T.eq(#world.lost, 0, "lost items after crash at " .. k .. " " .. phase)
        T.eq(#H.violations(world), 0, "region violation after crash at " .. k .. " " .. phase)
      end
    end
  end
  print("    (" .. runs .. " crash scenarios, " .. #halted .. " ended in a safe halt)")
  for _, h in ipairs(halted) do print("      halt: " .. h) end
  -- halts are allowed (safe failure) but must be rare
  T.truthy(#halted <= runs * 0.05, "too many safe halts: " .. #halted .. " of " .. runs)
end)

T.test("repeated crashes (every 37th operation) still finish", function()
  local m, world = H.build()
  local result
  local reboots = 0
  for attempt = 1, 400 do
    m.crash_at, m.crash_phase = m.ops + 37, (attempt % 2 == 0) and "after" or "before"
    local ok, err, r, w = boot(m)
    reboots = reboots + 1
    if ok then result = r; if r == "done" or r == "halted" then break end
    else T.eq(err, mockcc.CRASH, "unexpected error: " .. tostring(err)) end
  end
  T.eq(result, "done", "result after " .. reboots .. " boots")
  T.eq(H.regionBlocks(world), 0)
  T.eq(#world.lost, 0)
  T.eq(#H.violations(world), 0)
  print("    (finished after " .. reboots .. " boots)")
end)

T.test("a permanent halt survives reboot and nothing moves", function()
  local m = H.build()
  -- corrupt the position bookkeeping so recovery cannot be certain
  m:boot(function()
    local core = require("colony.core")
    local ctx = core.newContext()
    core.boot(ctx)
    ctx.state.intent = { kind = "move", to = { x = 0, y = 58, z = 0 }, fuel = 9999 }
    ctx.save()
  end)
  local ok, err, result = boot(m)
  T.eq(result, "halted")
  local before = m.stats.moves
  local ok2, err2, result2 = boot(m)
  T.eq(result2, "halted")
  T.eq(m.stats.moves, before, "turtle moved while halted")
end)

return T
