-- fabricator.lua: the hub's crafting turtle (M3). Crafting table + wireless modem,
-- an AP ME bridge next to it, a buffer chest for turtle crafting. It never moves
-- and never digs.
--
-- Loop: flush reports -> (no job) job_request -> craft(item, n) through
-- colony/lib/craft.lua -> me_ledger entries + job_done. The job (with its plan and
-- step progress) is persisted, so a reboot resumes it; the coordinator hands a
-- rebooted fabricator the job it already owns. Every item taken out of the ME is
-- reported as one me_ledger entry (numbered per fabricator; counted once).
local store = require("colony.lib.store")
local config = require("colony.lib.config")
local logmod = require("colony.lib.log")
local netmod = require("colony.lib.net")
local update = require("colony.lib.update")
local craft = require("colony.lib.craft")
local mebridge = require("colony.lib.mebridge")
local furnace = require("colony.lib.furnace")
local birth = require("colony.lib.birth")
local column = require("colony.lib.column")
local W = require("colony.worker")

local F = {}
local Fab = setmetatable({}, { __index = W.Worker }) -- reuses request/flush/self-update
Fab.__index = Fab

local OUTBOX_MAX = 1000 -- ledger entries and job_done are never dropped in practice

function F.validate(cfg)
  local me = cfg.me or {}
  local _, err = mebridge.normTarget(me.target or "@up")
  if err then return err end
  local fb = cfg.fabricator or {}
  if fb.buffer ~= nil and fb.buffer ~= "front" and fb.buffer ~= "up" and fb.buffer ~= "down" then
    return "fabricator.buffer must be front, up or down"
  end
  return nil
end

function F.new(cfg, opts)
  opts = opts or {}
  local log = logmod.new("/colony/log.txt", cfg.log_max_bytes)
  local st = store.open("/colony/data", "fab")
  local state = st:load() or {}
  state.outbox = state.outbox or {}
  state.me_seq = state.me_seq or 0
  state.done_ids = state.done_ids or {}
  local ctx = { cfg = cfg, state = state, log = log, save = function() st:save(state) end }
  local self = setmetatable({ ctx = ctx, cfg = cfg, s = state }, Fab)
  local n = cfg.net
  self.net = netmod.new({ timeout = n.timeout, tries = n.tries, backoff_max = n.backoff_max, log = log })
  self.silent_until, self.silent_wait, self.lookups = 0, 0, 0
  self.coord = n.coordinator
  local me, err = mebridge.new({ side = cfg.me.side, target = cfg.me.target, log = log })
  if not me then error(err, 0) end
  self.me = me
  local fb = cfg.fabricator
  if fb.furnace and fb.buffer == "front" then
    self.station = furnace.new({ state = state, save = ctx.save, log = log,
      furnace_block = fb.furnace_block, home_block = fb.home_block })
  end
  if fb.grid then -- M4: the grid column behind the fabricator (docs/M4_DESIGN.md)
    self.column = column.new({ state = state, save = ctx.save, log = log, home_block = fb.home_block })
  end
  self.crafter = craft.new({
    me = me, book = opts.book or require("colony.lib.recipes"), buffer = fb.buffer, log = log,
    save = ctx.save, poll_s = fb.poll_s, timeout_s = fb.timeout_s, attempts = fb.attempts,
    furnace = self.station, cook_s = fb.cook_s, column = self.column, grid = fb.grid,
    colony = self.column and column.colonySource(self.column, nil) or nil,
    grid_built = function() return self.s.grid_built == true end,
    machines = fb.machines, -- M5: the machine column (colony/lib/mek.lua)
    has_machine = function(k) return type(self.s.machines) == "table" and self.s.machines[k] == true end,
    birth = function(st, job) return birth.step(st, job, self.crafter, self.station) end,
    report = function(entry) self:ledger(entry) end,
  })
  if self.crafter.colony then self.crafter.colony.crafter = self.crafter end -- fuel top-ups on its trips
  return self
end

-- one ME ledger entry; the caller saves (together with its own progress)
function Fab:ledger(entry)
  self.s.me_seq = self.s.me_seq + 1
  self.net:enqueue(self.s.outbox, { t = "me_ledger", seq = self.s.me_seq, entry = entry }, OUTBOX_MAX)
  self.ctx.log:info(string.format("ME %s %d x %s via %s (job %s)", entry.dir, entry.n, entry.item,
    tostring(entry.route), tostring(entry.job)))
end

function Fab:enqueue(msg)
  self.net:enqueue(self.s.outbox, msg, OUTBOX_MAX)
  self:save()
end

function Fab:onAck(e, reply)
  if reply and reply.ok == false and reply.reason then
    self.ctx.log:warn("coordinator refused " .. e.t .. ": " .. tostring(reply.reason))
  end
end

local KINDS = { birth = true, build_grid = true, request = true, build_machines = true }

local function validJob(j)
  return type(j) == "table" and type(j.id) == "string" and type(j.item) == "string"
    and type(j.n) == "number" and j.n >= 1 and j.n <= 4096
end

function Fab:finishJob(res, why)
  local j = self.s.job
  self.ctx.log:info(string.format("job %s %s: got %s%s", j.id, res, tostring(j.got), why and (" (" .. why .. ")") or ""))
  local d = self.s.done_ids
  d[#d + 1] = j.id
  while #d > 20 do table.remove(d, 1) end
  if j.kind == "build_grid" and res == "done" then self.s.grid_built = true end
  if j.kind == "build_machines" and res == "done" then -- M5: these machines now exist
    self.s.machines = self.s.machines or {}
    for _, k in ipairs(require("colony.lib.mek").STAGES[j.stage or 1] or {}) do self.s.machines[k] = true end
  end
  self.s.job = nil
  self:enqueue({ t = "job_done", id = j.id, ok = (res == "done"), got = j.got or 0, reason = why, newborn = j.newborn })
end

-- M4 stopgap: keep the grid column's fuel chest (next to the user's ME bridge) topped up
-- with the user's coal. Every item is an ME ledger entry.
function Fab:refillFuel()
  local g = self.cfg.fabricator.grid
  if not (g and self.s.grid_built and g.fuel_target) then return end
  if os.clock() - (self.last_refill or -1e9) < (g.refill_s or 120) then return end
  self.last_refill = os.clock()
  local moved = self.me:call("exportItem", g.fuel_target, { name = column.COAL, count = g.refill_n or 64 })
  if type(moved) == "number" and moved > 0 then
    self:ledger({ dir = "out", item = column.COAL, n = moved, route = "fuel chest", why = "M4 miners' fuel (stopgap)" })
    self:save()
  end
end

function Fab:step()
  local fb = self.cfg.fabricator
  if self.s.job then
    local res, why = self.crafter:run(self.s.job)
    if res == "done" or res == "failed" then
      self:finishJob(res, why)
      self:flush(true)
    else
      self.ctx.log:warn("job " .. self.s.job.id .. " waiting: " .. tostring(why))
      os.sleep(fb.poll_s or 3)
    end
    return
  end
  -- reports first: never ask for work while a job_done is still unsent, or the
  -- coordinator would hand the same job back
  if not self:flush() then os.sleep(2); return end
  if os.clock() - (self.last_update_check or -1e9) > self.cfg.update.check_s then self:checkUpdate() end
  self:refillFuel()
  local r = self:request({ t = "job_request", version = update.version() })
  if r and r.t == "job" and validJob(r.job) then
    for _, id in ipairs(self.s.done_ids) do
      if id == r.job.id then os.sleep(5); return end -- already finished; its job_done is on its way
    end
    self.s.job = { id = r.job.id, item = r.job.item, n = r.job.n, why = r.job.why, no_me = r.job.no_me == true or nil,
      kind = KINDS[r.job.kind] and r.job.kind or nil, site = type(r.job.site) == "string" and r.job.site or nil,
      stage = type(r.job.stage) == "number" and r.job.stage or nil, topup = r.job.topup == true or nil }
    self:save()
    self.ctx.log:info(string.format("job %s: %d x %s (%s)", r.job.id, r.job.n, r.job.item, tostring(r.job.why)))
    return
  end
  if r and r.update then self.last_update_check = nil end -- the coordinator has newer code: fetch it now
  os.sleep(math.min((r and r.retry_after) or 10, 30))
end

function F.main(overrides)
  local cfg = config.load()
  if overrides then for k, v in pairs(overrides) do cfg[k] = v end end
  local bad = F.validate(cfg)
  if bad then return "halted", "bad fabricator config: " .. bad end
  -- the fabricator sits next to the birth disk drive: never run a disk's startup
  pcall(function() settings.set("shell.allow_disk_startup", false); settings.save() end)
  local self = F.new(cfg)
  self.ctx.log:info("fabricator boot, version " .. update.version())
  if (self.station or self.column) and self.s.away then -- killed on the furnace route or in the column
    local st = self.column or self.station
    local ok, err = st:home()
    if not ok and self.column and self.station then ok, err = self.station:home() end
    if not ok then return "halted", "fabricator: " .. tostring(err) end
  end
  local ok, err = self:openNet()
  if not ok then return "halted", "fabricator: " .. tostring(err) end
  while true do self:step() end
end

return F
