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
  return ctx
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
  if ctx.fresh then
    -- Bootstrap: the turtle is placed in the home nook; learn which way it faces.
    s.pos = { x = h.x, y = h.y, z = h.z, f = nil }
    ctx.save()
    ctx.log:info("fresh start at home; calibrating facing")
  else
    local res, why = ctx.nav:reconcile()
    local t = s.task
    local p = s.pos
    ctx.log:info(string.format("boot: resuming at %s,%s,%s facing %s, cell %s/%s, recovery=%s",
      tostring(p and p.x), tostring(p and p.y), tostring(p and p.z), tostring(p and p.f),
      tostring(t and t.done), tostring(t and t.total), tostring(res)))
    if res == "lost" then
      return mine.halt(ctx, "position lost: " .. tostring(why), true)
    end
  end

  if s.pos.f == nil then
    local ok, err = ctx.nav:calibrate(mine.knownAirFn(ctx))
    if not ok then
      return mine.halt(ctx, "cannot learn facing: " .. tostring(err), true)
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
