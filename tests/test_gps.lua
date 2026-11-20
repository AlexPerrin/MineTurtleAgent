-- GPS position/facing recovery in the M1 scenario (single machine).
local T = require("tests.lib")
local H = require("tests.helpers")
local mockcc = require("sim.mockcc")

print("gps recovery (M1 scenario with GPS)")

local GPS_ON = { gps = { enabled = true } }

local function boot(m, overrides)
  local result, why
  local ok, err = m:boot(function()
    local core = require("colony.core")
    local ctx = core.newContext(overrides)
    local res, w = core.boot(ctx)
    if res == "ok" then
      local t = m:truth()
      local p = ctx.state.pos
      assert(p.x == t.x and p.y == t.y and p.z == t.z, string.format(
        "position mismatch after recovery: believed %d,%d,%d truth %d,%d,%d", p.x, p.y, p.z, t.x, t.y, t.z))
      assert(p.f == t.facing, "facing mismatch after recovery: " .. tostring(p.f) .. " vs " .. t.facing)
      res, w = require("colony.skills.mine_region").run(ctx)
    end
    result, why = res, w
  end)
  return ok, err, result, why
end

local function build(gpsOn)
  local m, world = H.build()
  m.gps_enabled = gpsOn
  return m, world
end

local function runWithCrashAt(k, phase, gpsOn)
  local m, world = build(gpsOn)
  m.crash_at, m.crash_phase = k, phase
  for _ = 1, 6 do
    local ok, err, r, w = boot(m, gpsOn and GPS_ON or nil)
    if ok then return m, world, r, w end
    if err ~= mockcc.CRASH then error(tostring(err), 0) end
  end
  return m, world, "too many crashes"
end

-- op indices of an uninterrupted run, by kind
local function trace(gpsOn)
  local m = build(gpsOn)
  m.op_trace = {}
  local ok, err, result = boot(m, gpsOn and GPS_ON or nil)
  assert(ok and result == "done", tostring(err) .. " " .. tostring(result))
  return m.op_trace, m.ops
end

local function sweep(points, gpsOn, label)
  local halts, runs = {}, 0
  for _, phase in ipairs({ "before", "after" }) do
    for _, k in ipairs(points) do
      runs = runs + 1
      local _, world, result, why = runWithCrashAt(k, phase, gpsOn)
      if result ~= "done" then
        halts[#halts + 1] = string.format("op %d %s: %s %s", k, phase, tostring(result), tostring(why))
      else
        T.eq(H.regionBlocks(world), 0, label .. ": region not mined after crash at " .. k .. " " .. phase)
        T.eq(#world.lost, 0, label .. ": lost items after crash at " .. k .. " " .. phase)
        T.eq(#H.violations(world), 0, label .. ": violation after crash at " .. k .. " " .. phase)
      end
    end
  end
  print(string.format("    (%s: %d crash scenarios, %d safe halts)", label, runs, #halts))
  for i = 1, math.min(#halts, 10) do print("      halt: " .. halts[i]) end
  return halts, runs
end

T.test("with GPS, a crash at EVERY turn operation never ends in a facing/position halt", function()
  local tr = trace(true)
  local turns = {}
  for i, kind in ipairs(tr) do if kind == "turn" then turns[#turns + 1] = i end end
  T.truthy(#turns > 30, "expected many turns, got " .. #turns)
  local halts = sweep(turns, true, "gps on, every turn op")
  T.eq(#halts, 0, "halts with gps")
end)

T.test("without GPS the same turn crashes are recovered by the 2-candidate facing set (M1 fallback)", function()
  local tr = trace(false)
  local turns = {}
  for i, kind in ipairs(tr) do if kind == "turn" then turns[#turns + 1] = i end end
  local halts, runs = sweep(turns, false, "gps off, every turn op")
  -- safe halts are allowed here (no GPS), but must be rare
  T.truthy(#halts <= runs * 0.1, "too many safe halts without gps: " .. #halts)
  for _, h in ipairs(halts) do T.truthy(h:find("facing", 1, true), "only facing halts expected: " .. h) end
end)

T.test("with GPS, crashes at sampled operations of every kind always finish", function()
  local _, total = trace(true)
  local step = os.getenv("EXHAUSTIVE") and 1 or math.max(1, math.floor(total / 150))
  local pts = {}
  for k = 1, total, step do pts[#pts + 1] = k end
  local halts = sweep(pts, true, "gps on, every " .. step .. ". op")
  T.eq(#halts, 0)
end)

T.test("gps corrects a wrong believed position inside the allowed area and re-learns facing", function()
  local m = build(true)
  m:boot(function()
    local core = require("colony.core")
    local ctx = core.newContext(GPS_ON)
    core.boot(ctx)
    ctx.state.pos.x = 0 -- believe we are one cell east (inside the box); truth: home
    ctx.state.pos.f = 3
    ctx.save()
  end)
  local ok, err, result, why = boot(m, GPS_ON)
  T.truthy(ok, tostring(err))
  T.eq(result, "done", tostring(why))
  T.truthy(m.files["colony/log.txt"]:find("position corrected by gps", 1, true))
end)

T.test("gps position outside the allowed area halts permanently and nothing moves", function()
  local m = build(true)
  m:boot(function()
    local core = require("colony.core")
    local ctx = core.newContext(GPS_ON)
    core.boot(ctx)
  end)
  m.turtle_state.x = -3 -- carried outside the area by someone
  m.world:set(-3, 58, 0, nil)
  local moves = m.stats.moves
  local _, _, result, why = boot(m, GPS_ON)
  T.eq(result, "halted")
  T.truthy(tostring(why):find("outside the allowed area", 1, true), tostring(why))
  local _, _, result2 = boot(m, GPS_ON)
  T.eq(result2, "halted")
  T.eq(m.stats.moves, moves, "moved while halted")
end)

T.test("gps down at boot: the M1 recovery path runs unchanged", function()
  local m, world = build(false) -- config says gps enabled, but no fix
  local ok, err, result, why = boot(m, GPS_ON)
  T.truthy(ok, tostring(err))
  T.eq(result, "done", tostring(why))
  T.eq(H.regionBlocks(world), 0)
  T.truthy(m.files["colony/log.txt"]:find("gps unavailable", 1, true))
end)

return T
