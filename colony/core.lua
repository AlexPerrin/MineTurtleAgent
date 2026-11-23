-- core.lua: boot, recover, run. This is what startup.lua calls on every boot.
--
-- Rules for unattended running:
--   * Any doubt about position or facing => halt (stand still) and say why.
--   * A permanent halt survives reboots until a human clears state.halt.
--   * Nothing here prompts for input.
local config = require("colony.lib.config")
local store = require("colony.lib.store")
local logmod = require("colony.lib.log")
local regionmod = require("colony.lib.region")
local navmod = require("colony.lib.nav")
local mine = require("colony.skills.mine_region")
local diglog = require("colony.lib.diglog")

local M = {}

local function deepMerge(dst, src)
  for k, v in pairs(src or {}) do
    if type(v) == "table" and type(dst[k]) == "table" then deepMerge(dst[k], v) else dst[k] = v end
  end
end

-- overrides: optional table merged over the loaded config (tests, bootstrap).
function M.newContext(overrides)
  local cfg = config.load()
  deepMerge(cfg, overrides)
  local bad = config.validate(cfg)
  local ctx = { cfg = cfg }
  ctx.log = logmod.new("/colony/log.txt", cfg.log_max_bytes)
  if bad then ctx.config_error = bad end
  local st = store.open("/colony/data", "state")
  local state = st:load()
  ctx.fresh = (state == nil)
  ctx.state = state or { visited = {} }
  ctx.save = function() st:save(ctx.state) end
  ctx.region = regionmod.new(cfg)
  ctx.nav = navmod.new(ctx)
  if cfg.dig_log ~= false then
    ctx.diglog = diglog.new("/colony/digs.log", cfg.dig_log_max_bytes)
    ctx.onDig = function(x, y, z, name, cands)
      ctx.diglog:add(x, y, z, name, cands)
      local t = ctx.state.task
      if t then t.digs = (t.digs or 0) + 1 end -- saved with the next cell
    end
  end
  return ctx
end

-- GPS fix in config coordinates (rounded), or nil. cfg.gps.offset is added.
function M.locate(ctx)
  local g = ctx.cfg.gps
  if not (g and g.enabled) or not gps then return nil end
  local ok, x, y, z = pcall(gps.locate, g.timeout or 2)
  if not ok or not x then return nil end
  local off = g.offset or { 0, 0, 0 }
  local function r(v) return math.floor(v + 0.5) end
  -- trilateration gives floats; anything far from a block centre is not trusted
  if math.abs(x - r(x)) > 0.1 or math.abs(y - r(y)) > 0.1 or math.abs(z - r(z)) > 0.1 then return nil end
  return r(x) + (off[1] or 0), r(y) + (off[2] or 0), r(z) + (off[3] or 0)
end

-- Returns "ok" or "halted", reason.
function M.boot(ctx)
  if ctx.config_error then
    return mine.halt(ctx, "bad config: " .. ctx.config_error, false)
  end
  local s = ctx.state
  if s.halt and s.halt.permanent then
    return "halted", s.halt.reason
  end
  s.halt = nil

  local h = ctx.cfg.home
  local res, why = "ok", nil
  if ctx.fresh then
    -- Bootstrap: the turtle is placed in the home nook; learn which way it faces.
    s.pos = { x = h.x, y = h.y, z = h.z, f = nil }
    ctx.save()
    ctx.log:info("fresh start at home; calibrating facing")
  else
    res, why = ctx.nav:reconcile()
    local t = s.task
    local p = s.pos
    ctx.log:info(string.format("boot: resuming at %s,%s,%s facing %s, cell %s/%s, recovery=%s",
      tostring(p and p.x), tostring(p and p.y), tostring(p and p.z), tostring(p and p.f),
      tostring(t and t.done), tostring(t and t.total), tostring(res)))
  end

  -- GPS: check (and if needed correct) the believed position
  local gpsOn = ctx.cfg.gps and ctx.cfg.gps.enabled
  local locate = nil
  if gpsOn then
    local gx, gy, gz = M.locate(ctx)
    if gx then
      locate = function() return M.locate(ctx) end
      local p = s.pos
      if p.x ~= gx or p.y ~= gy or p.z ~= gz or res == "lost" or res == "need_gps" then
        if not ctx.region:canEnter(gx, gy, gz) then
          return mine.halt(ctx, string.format("gps says %d,%d,%d (believed %d,%d,%d): outside the allowed area",
            gx, gy, gz, p.x, p.y, p.z), true)
        end
        if p.x ~= gx or p.y ~= gy or p.z ~= gz then
          ctx.log:warn(string.format("position corrected by gps: %d,%d,%d -> %d,%d,%d (%s)",
            p.x, p.y, p.z, gx, gy, gz, tostring(why or res)))
          -- an unexplained move: the facing cannot be trusted either
          p.f, p.fs = nil, nil
        elseif res == "lost" then
          -- position confirmed, but the facing after an unclear move is not
          p.f, p.fs = nil, nil
        end
        p.x, p.y, p.z = gx, gy, gz
        s.intent = nil
        ctx.save()
        res = "ok"
      end
    else
      ctx.log:warn("gps unavailable; using dead reckoning")
    end
  end
  if res == "lost" then
    return mine.halt(ctx, "position lost: " .. tostring(why), true)
  end
  if res == "need_gps" then
    -- not permanent: a reboot with GPS back fixes it
    return mine.halt(ctx, "position uncertain and no gps: " .. tostring(why), false)
  end

  if s.pos.f == nil then
    local ok, err = ctx.nav:calibrate((ctx.knownAirFn or mine.knownAirFn)(ctx), locate)
    if not ok then
      local permanent = not tostring(err):find("gps lost", 1, true)
      return mine.halt(ctx, "cannot learn facing: " .. tostring(err), permanent)
    end
    ctx.log:info("facing recovered: " .. s.pos.f)
  end
  return "ok"
end

-- One full boot + work cycle. Returns "done" or "halted", reason.
function M.main(overrides)
  local ctx = M.newContext(overrides)
  local res, why = M.boot(ctx)
  if res ~= "ok" then return res, why, ctx end
  res, why = mine.run(ctx)
  return res, why, ctx
end

return M
