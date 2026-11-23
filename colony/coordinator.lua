-- coordinator.lua: the colony's fixed coordinator computer.
--
-- Holds the task queue (one task per mining box, grouped by site), the worker
-- registry, the item ledger and the reply cache, all in one two-slot store
-- (colony/data/coord.*). Every state change and the reply that reports it are
-- saved together BEFORE the reply is sent, so a crash at any point either
-- loses the whole request (the worker retries it) or keeps it (the retry is
-- answered from the cache). Handlers are also idempotent by meaning (a second
-- task_done changes nothing, progress only moves forward, ledger snapshots
-- carry a per-worker sequence number), so evicted cache entries are harmless.
-- It never moves anything; it only answers.
local store = require("colony.lib.store")
local config = require("colony.lib.config")
local logmod = require("colony.lib.log")
local netmod = require("colony.lib.net")
local update = require("colony.lib.update")
local regionmod = require("colony.lib.region")
local mine = require("colony.skills.mine_region")
local zonemod = require("colony.lib.zone")

local C = {}

local function now() return os.epoch("utc") end

local function boxStr(b)
  return string.format("%d,%d,%d..%d,%d,%d", b.x1, b.y1, b.z1, b.x2, b.y2, b.z2)
end

local function copyBox(b) return { x1 = b.x1, y1 = b.y1, z1 = b.z1, x2 = b.x2, y2 = b.y2, z2 = b.z2 } end

-- --------------------------------------------------------------------- config
function C.validate(cfg)
  local sites = cfg.sites
  if cfg.zone ~= nil then
    local zb = zonemod.validate(cfg.zone)
    if zb then return "zone: " .. zb end
  end
  if type(sites) ~= "table" or (#sites == 0 and cfg.zone == nil) then return "sites must be a non-empty list" end
  local ids, all = {}, {}
  for i, s in ipairs(sites) do
    if type(s.id) ~= "string" or s.id == "" or s.id:find("[^%w_%-]") then return "site " .. i .. ": bad id" end
    if ids[s.id] then return "duplicate site id " .. s.id end
    ids[s.id] = true
    local h = s.home
    if type(h) ~= "table" or type(h.x) ~= "number" or type(h.y) ~= "number" or type(h.z) ~= "number" then
      return "site " .. s.id .. ": home needs x,y,z"
    end
    -- an empty list is allowed: a nursery site whose worker waits for boxes (M3c)
    if type(s.boxes) ~= "table" then return "site " .. s.id .. ": boxes must be a list" end
    for j, b in ipairs(s.boxes) do
      for _, k in ipairs({ "x1", "y1", "z1", "x2", "y2", "z2" }) do
        if type(b[k]) ~= "number" then return "site " .. s.id .. " box " .. j .. ": " .. k .. " must be a number" end
      end
      if b.x1 > b.x2 or b.y1 > b.y2 or b.z1 > b.z2 then return "site " .. s.id .. " box " .. j .. ": corners out of order" end
      for _, o in ipairs(all) do
        if regionmod.overlaps(o.box, b) then
          return "boxes overlap: " .. s.id .. "#" .. j .. " and " .. o.name
        end
      end
      all[#all + 1] = { box = b, name = s.id .. "#" .. j }
    end
  end
  local bad = C.validateJobs(cfg.jobs, cfg)
  if bad then return bad end
  bad = C.validateBirths(cfg.births, cfg)
  if bad then return bad end
  bad = C.validateGrid(cfg.grid, cfg)
  if bad then return bad end
  bad = C.validateMachines(cfg.machines, cfg)
  if bad then return bad end
  bad = C.validateStock(cfg.stock, cfg)
  if bad then return bad end
  -- a home (and its chests) must not be inside any box
  for _, s in ipairs(sites) do
    local h = s.home
    for _, o in ipairs(all) do
      -- a retired box (finished, now hub space) may hold homes
      for dy = -1, 1 do
        if not o.box.retired and regionmod.inBox(o.box, h.x, h.y + dy, h.z) then
          return "home of " .. s.id .. " is inside box " .. o.name
        end
      end
    end
  end
  return nil
end

-- craft jobs from the config: { {id = "m3a-iron", item = "minecraft:iron_ingot", n = 4, why = "..."}, ... }
-- The id is stable, so a coordinator reboot never adds a job twice.
function C.validateJobs(jobs, cfg)
  if jobs == nil then return nil end
  if type(jobs) ~= "table" then return "jobs must be a list" end
  local ids = {}
  for i, j in ipairs(jobs) do
    if type(j) ~= "table" then return "job " .. i .. ": not a table" end
    if type(j.id) ~= "string" or j.id == "" or j.id:find("[^%w_%-%.#]") then return "job " .. i .. ": bad id" end
    if ids[j.id] then return "duplicate job id " .. j.id end
    ids[j.id] = true
    if type(j.item) ~= "string" or not j.item:find("^[%w_%-%.]+:[%w_%-%./]+$") then
      return "job " .. j.id .. ": item must be a registry id like minecraft:iron_ingot"
    end
    if type(j.n) ~= "number" or j.n < 1 or j.n > 4096 or j.n ~= math.floor(j.n) then
      return "job " .. j.id .. ": n must be a whole number 1..4096"
    end
    if j.why ~= nil and type(j.why) ~= "string" then return "job " .. j.id .. ": why must be a string" end
    if j.no_me ~= nil and type(j.no_me) ~= "boolean" then return "job " .. j.id .. ": no_me must be true or false" end
    if j.topup ~= nil and (j.topup ~= true or j.kind ~= "request") then return "job " .. j.id .. ": topup = true is for request jobs" end
    if j.stage ~= nil and (j.kind ~= "build_machines" or type(j.stage) ~= "number" or j.stage < 1 or j.stage > #C.MACHINE_STAGES) then
      return "job " .. j.id .. ": stage is 1.." .. #C.MACHINE_STAGES .. " for build_machines jobs"
    end
    if j.kind ~= nil and j.kind ~= "birth" and j.kind ~= "request" and j.kind ~= "build_grid"
      and j.kind ~= "build_machines" then
      return "job " .. j.id .. ": kind must be nil, \"birth\", \"request\", \"build_grid\" or \"build_machines\""
    end
    if j.kind == "birth" then
      if j.item ~= "computercraft:turtle_normal" or j.n ~= 1 then
        return "job " .. j.id .. ": a birth job is item = \"computercraft:turtle_normal\", n = 1"
      end
      local site
      for _, s in ipairs((cfg and cfg.sites) or {}) do if s.id == j.site then site = s end end
      if j.site == "zone" and cfg and cfg.zone then site = { id = "zone", home = { f = 0 } } end
      if not site then return "job " .. j.id .. ": birth site " .. tostring(j.site) .. " is not in sites (or \"zone\")" end
      local h = site.home
      if type(h.f) ~= "number" or h.f < 0 or h.f > 3 then return "birth site " .. site.id .. ": home needs f (0..3)" end
      if h.exits ~= nil and (type(h.exits) ~= "table" or #h.exits == 0) then return "birth site " .. site.id .. ": bad home.exits" end
    end
  end
  return nil
end

-- M3e: births = { cap = 6, no_me = false, backoff_s = 120, max_failures = 3, stuck_s = 900, warmup_s = 60 }
-- The coordinator orders zone births by itself until `cap` turtles (miners, M2 workers and
-- newborns) exist. Needs a zone (the newborns become miners).
function C.validateBirths(b, cfg)
  if b == nil then return nil end
  if type(b) ~= "table" then return "births must be a table" end
  if not (cfg and cfg.zone) then return "births needs a zone (newborns become miners)" end
  if type(b.cap) ~= "number" or b.cap < 1 or b.cap ~= math.floor(b.cap) then return "births.cap must be a whole number >= 1" end
  if b.no_me ~= nil and type(b.no_me) ~= "boolean" then return "births.no_me must be true or false" end
  for _, k in ipairs({ "backoff_s", "max_failures", "stuck_s", "warmup_s" }) do
    if b[k] ~= nil and (type(b[k]) ~= "number" or b[k] < 0) then return "births." .. k .. " must be a number >= 0" end
  end
  return nil
end

-- M4: grid = { service = {x,y,z}, backoff_s = 300, max_failures = 3 }
-- The coordinator orders one "build_grid" job (the fabricator builds the colony's AE2
-- column, docs/M4_DESIGN.md); when it is done the zone's service cell moves to
-- grid.service (the old one stays a hub leg as service_old, so nobody is stranded).
function C.validateGrid(g, cfg)
  if g == nil then return nil end
  if type(g) ~= "table" then return "grid must be a table" end
  if not (cfg and cfg.zone) then return "grid needs a zone (the service cell moves)" end
  local sv = g.service
  if type(sv) ~= "table" or type(sv.x) ~= "number" or type(sv.y) ~= "number" or type(sv.z) ~= "number" then
    return "grid.service needs x, y, z"
  end
  local z2 = {}
  for k, v in pairs(cfg.zone) do z2[k] = v end
  z2.service = sv
  local bad = zonemod.validate(z2)
  if bad then return "grid.service: " .. bad end
  for _, k in ipairs({ "backoff_s", "max_failures" }) do
    if g[k] ~= nil and (type(g[k]) ~= "number" or g[k] < 0) then return "grid." .. k .. " must be a number >= 0" end
  end
  return nil
end

-- M5: machines = { backoff_s = 300, max_failures = 3 }
-- The coordinator orders the machine column (docs/M5_DESIGN.md) after the grid, one
-- "build_machines" job per stage: 1 = infuser + generator, 2 = enrichment chamber (its
-- casing and circuits come from the infuser).
-- M6a: stage 3 upgrades both machines in place (tier installers) and the furnace (Iron Furnaces
-- kits); `machines.upgrades = false` leaves it out. Standing orders start after stage 2.
C.MACHINE_STAGES = { "mekanism:metallurgic_infuser", "mekanism:enrichment_chamber", "mekanism:basic_infusing_factory" }
C.STOCK_AFTER_STAGE = 2
function C.machineStages(m)
  if type(m) == "table" and m.upgrades == false then return 2 end
  return #C.MACHINE_STAGES
end
function C.validateMachines(m, cfg)
  if m == nil then return nil end
  if type(m) ~= "table" then return "machines must be a table" end
  if not (cfg and cfg.grid) then return "machines needs grid (the fabricator builds them after the grid column)" end
  for _, k in ipairs({ "backoff_s", "max_failures" }) do
    if m[k] ~= nil and (type(m[k]) ~= "number" or m[k] < 0) then return "machines." .. k .. " must be a number >= 0" end
  end
  if m.upgrades ~= nil and type(m.upgrades) ~= "boolean" then return "machines.upgrades must be true or false" end
  return nil
end

-- M5: stock = { items = { ["alltheores:steel_ingot"] = 64, ... }, every_s = 300, backoff_s = 600 }
-- Standing orders: while the fabricator is free, top the colony grid's stock of each item
-- up to its target with a "request" job (topup: the fabricator subtracts what the colony
-- grid holds). One stock job at a time, round robin; an item waits every_s after its last
-- job and backoff_s after a failure.
function C.validateStock(st, cfg)
  if st == nil then return nil end
  if type(st) ~= "table" or type(st.items) ~= "table" then return "stock must be { items = { [item] = target } }" end
  if not (cfg and cfg.grid) then return "stock needs grid (items are delivered into the colony grid)" end
  for item, n in pairs(st.items) do
    if type(item) ~= "string" or not item:find("^[%w_%-%.]+:[%w_%-%./]+$") then return "stock: bad item " .. tostring(item) end
    if type(n) ~= "number" or n < 1 or n > 4096 or n ~= math.floor(n) then return "stock: " .. item .. " target must be 1..4096" end
  end
  for _, k in ipairs({ "every_s", "backoff_s" }) do
    if st[k] ~= nil and (type(st[k]) ~= "number" or st[k] < 0) then return "stock." .. k .. " must be a number >= 0" end
  end
  return nil
end

-- ---------------------------------------------------------------------- state
local ME_LOG_MAX = 200

function C.newState()
  return { tasks = {}, order = {}, sites = {}, workers = {}, chests = {}, cache = {}, failures = {},
    jobs = {}, job_order = {}, me = C.newMe(), births = {}, zone = { docks = {}, grant = 0 },
    auto = { seq = 0, fails = 0 }, grid = { seq = 0, fails = 0 }, machines = { seq = 0, fails = 0, stage = 0 },
    stock = { seq = 0, items = {} } }
end

-- the ME withdrawal ledger: every item the colony took out of (or put into) the
-- user's ME system, with the job and the reason. Totals are kept forever, the
-- itemised log keeps the last ME_LOG_MAX entries.
function C.newMe() return { seq = {}, out = {}, inn = {}, log = {} } end

-- older saved states (M2) have no jobs/me tables
function C.upgradeState(state)
  state.jobs = state.jobs or {}
  state.job_order = state.job_order or {}
  state.me = state.me or C.newMe()
  state.births = state.births or {}
  state.zone = state.zone or { docks = {}, grant = 0 }
  state.auto = state.auto or { seq = 0, fails = 0 }
  state.grid = state.grid or { seq = 0, fails = 0 }
  state.machines = state.machines or { seq = 0, fails = 0, stage = 0 }
  state.stock = state.stock or { seq = 0, items = {} }
  return state
end

function C.syncJobs(state, cfg)
  for _, j in ipairs(cfg.jobs or {}) do
    if not state.jobs[j.id] then
      local nj = C.addJob(state, j.id, j.item, j.n, j.why or ("config job " .. j.id))
      nj.no_me, nj.kind, nj.site, nj.stage, nj.topup = j.no_me or nil, j.kind, j.site, j.stage, j.topup or nil
    end
  end
end

-- queue a craft job; returns the job (an existing job with that id is kept)
function C.addJob(state, id, item, n, why)
  if state.jobs[id] then return state.jobs[id] end
  local j = { id = id, item = item, n = n, why = why, status = "queued", at = now() }
  state.jobs[id] = j
  state.job_order[#state.job_order + 1] = id
  return j
end

-- Make sure every configured box has a task. Existing tasks are kept (their
-- progress survives a coordinator reboot); a changed box of a task nobody
-- has started is updated.
-- M3d: one task per zone box (id "Z<c>.<r>.<l>", site "zone"), kept across reboots
function C.syncZone(state, cfg)
  if not cfg.zone then return end
  local boxes = zonemod.boxes(cfg.zone)
  local ids = {}
  for id in pairs(boxes) do ids[#ids + 1] = id end
  table.sort(ids)
  local inOrder = {}
  for _, id in ipairs(state.order) do inOrder[id] = true end
  for _, id in ipairs(ids) do
    if not state.tasks[id] then
      local b = boxes[id]
      state.tasks[id] = { id = id, site = "zone", idx = 0, box = copyBox(b), status = "open", done = 0,
        total = mine.plan(b).total, completions = 0 }
    end
    -- syncTasks rebuilds the order from the sites only: put the zone boxes back
    if not inOrder[id] then state.order[#state.order + 1] = id; inOrder[id] = true end
  end
end

function C.syncTasks(state, cfg)
  local order = {}
  for _, s in ipairs(cfg.sites) do
    for j, b in ipairs(s.boxes) do
      local id = s.id .. "#" .. j
      local t = state.tasks[id]
      if not t then
        t = { id = id, site = s.id, idx = j, box = copyBox(b), status = "open", done = 0,
          total = mine.plan(b).total, completions = 0 }
        state.tasks[id] = t
      elseif boxStr(t.box) ~= boxStr(b) and t.status == "open" and t.done == 0 then
        t.box = copyBox(b)
        t.total = mine.plan(b).total
      end
      order[#order + 1] = id
    end
  end
  state.order = order
end

local function failure(state, text)
  local f = state.failures
  f[#f + 1] = { at = now(), text = text }
  while #f > 20 do table.remove(f, 1) end
end

local function siteCfg(cfg, id)
  for _, s in ipairs(cfg.sites) do if s.id == id then return s end end
  return nil
end

-- --------------------------------------------------------------------- server
local Server = {}
Server.__index = Server

function C.new(cfg, opts)
  opts = opts or {}
  local self = setmetatable({ cfg = cfg }, Server)
  self.log = logmod.new("/colony/log.txt", cfg.log_max_bytes)
  self.st = store.open("/colony/data", "coord")
  self.state = C.upgradeState(self.st:load() or C.newState())
  C.syncTasks(self.state, cfg)
  C.syncZone(self.state, cfg)
  C.syncJobs(self.state, cfg)
  C.applyGrid(self.state, cfg)
  self.st:save(self.state)
  self.lease_ms = (cfg.lease_s or 300) * 1000
  self.manifest, self.contents = update.manifest()
  self.nextStatus = 0
  self.started = now()
  return self
end

function Server:save() self.st:save(self.state) end

function Server:worker(from)
  local k = tostring(from)
  local w = self.state.workers[k]
  if not w then
    w = { id = from }
    self.state.workers[k] = w
  end
  return w
end

-- Does `from` own `site` (or may take it over)? Returns ok, reason.
function Server:claimSite(from, site)
  if not siteCfg(self.cfg, site) then return false, "unknown site " .. tostring(site) end
  local s = self.state.sites[site]
  if not s or s.owner == from then
    self.state.sites[site] = { owner = from, since = (s and s.since) or now() }
    return true
  end
  local other = self.state.workers[tostring(s.owner)]
  local quiet = not other or not other.last_seen or (now() - other.last_seen > self.lease_ms)
  local leased = false
  for _, t in pairs(self.state.tasks) do
    if t.site == site and t.status == "leased" and t.owner == s.owner and t.lease_until > now() then leased = true end
  end
  if quiet and not leased then
    failure(self.state, string.format("site %s taken over by %d from silent worker %d", site, from, s.owner))
    self.state.sites[site] = { owner = from, since = now() }
    return true
  end
  return false, string.format("site %s belongs to worker %d", site, s.owner)
end

-- release expired leases. Returns true if anything changed.
function Server:expireLeases()
  local changed = false
  local t0 = now()
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.status == "leased" and t.lease_until <= t0 then
      t.status = "open"
      failure(self.state, string.format("lease of %s (worker %s) expired at %d/%d", id, tostring(t.owner), t.done, t.total))
      t.last_owner, t.owner = t.owner, nil
      changed = true
    end
  end
  return changed
end

function Server:taskMsg(t)
  local s = siteCfg(self.cfg, t.site)
  local pass = {}
  for _, id in ipairs(self.state.order) do
    local o = self.state.tasks[id]
    if o.site == t.site and o.status == "done" and o.id ~= t.id then pass[#pass + 1] = copyBox(o.box) end
  end
  return { id = t.id, site = t.site, box = copyBox(t.box), pass = pass, done = t.done, total = t.total,
    home = { x = s.home.x, y = s.home.y, z = s.home.z } }
end

-- Handlers: return reply, pure. pure = no state change (not cached, not saved).
local H = {}

function H.hello(self, from, m)
  if m.role == "miner" then return self:minerHello(from, m) end
  local w = self:worker(from)
  w.site, w.version, w.fuel, w.pos, w.task = m.site, m.version, m.fuel, m.pos, m.task
  w.halt = nil
  w.boots = (w.boots or 0) + 1
  local ok, why = self:claimSite(from, m.site)
  return { t = "ack", site_ok = ok, reason = why, version = self.manifest.version }
end

function H.task_request(self, from, m)
  if m.zone then return self:zoneTask(from, m) end
  local w = self:worker(from)
  w.site = m.site or w.site
  local ok, why = self:claimSite(from, w.site)
  if not ok then return { t = "none", retry_after = 60, reason = why, site_conflict = true } end
  self:expireLeases()
  local t0 = now()
  -- the worker's own lease first (it may have rebooted and lost the reply)
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.status == "leased" and t.owner == from then
      t.lease_until = t0 + self.lease_ms
      w.task = t.id
      return { t = "assign", task = self:taskMsg(t) }
    end
  end
  -- boxes of a site are mined in order (later boxes may be reached through earlier ones)
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.site == w.site and t.status ~= "done" then
      if t.status == "leased" then
        return { t = "none", retry_after = 30, reason = "next box is leased by " .. tostring(t.owner) }
      end
      t.status, t.owner, t.lease_until = "leased", from, t0 + self.lease_ms
      t.assigned = (t.assigned or 0) + 1
      w.task = t.id
      return { t = "assign", task = self:taskMsg(t) }
    end
  end
  w.task = nil
  return { t = "none", retry_after = 60, reason = "site complete" }
end

-- A worker whose lease expired while it kept working (e.g. the coordinator was
-- down) gets it back if nobody else took the task meanwhile.
function Server:reclaim(t, from)
  if t.status == "open" and t.owner == nil and t.last_owner == from then
    t.status, t.owner, t.lease_until = "leased", from, now() + self.lease_ms
  end
end

function H.progress(self, from, m)
  local w = self:worker(from)
  w.fuel, w.pos, w.task = m.fuel or w.fuel, m.pos or w.pos, m.task
  local t = self.state.tasks[m.task or ""]
  if t then self:reclaim(t, from) end
  if not t or t.status ~= "leased" or t.owner ~= from then
    return { t = "ack", ok = false, reason = "not your task" }
  end
  if type(m.done) == "number" and m.done > t.done then t.done = math.min(m.done, t.total) end
  if type(m.digs) == "number" then t.digs = math.max(t.digs or 0, m.digs) end
  t.lease_until = now() + self.lease_ms
  return { t = "ack", ok = true }
end

function H.task_done(self, from, m)
  local t = self.state.tasks[m.task or ""]
  if not t then return { t = "ack", ok = false, reason = "unknown task" } end
  if t.status == "done" then return { t = "ack", ok = true, dup = true } end
  self:reclaim(t, from)
  if t.owner ~= from then return { t = "ack", ok = false, reason = "not your task" } end
  t.status, t.done, t.finished_at = "done", t.total, now()
  t.completions = (t.completions or 0) + 1
  if type(m.digs) == "number" then t.digs = math.max(t.digs or 0, m.digs) end
  local w = self:worker(from)
  w.task = nil
  w.completed = (w.completed or 0) + 1
  self.log:info("task " .. t.id .. " done by " .. from)
  return { t = "ack", ok = true }
end

function H.task_failed(self, from, m)
  local t = self.state.tasks[m.task or ""]
  failure(self.state, string.format("worker %d failed %s: %s", from, tostring(m.task), tostring(m.reason)))
  if t and t.status == "leased" and t.owner == from then t.status, t.owner = "open", nil end
  return { t = "ack", ok = true }
end

function H.ledger(self, from, m)
  local c = m.chest
  if type(c) ~= "table" or type(c.x) ~= "number" or type(c.y) ~= "number" or type(c.z) ~= "number"
      or type(m.items) ~= "table" or type(m.seq) ~= "number" then
    return { t = "ack", ok = false, reason = "bad ledger report" }
  end
  local key = string.format("%d,%d,%d", c.x, c.y, c.z)
  local e = self.state.chests[key]
  if e and e.by == from and m.seq <= e.seq then return { t = "ack", ok = true, stale = true } end
  local items = {}
  for name, n in pairs(m.items) do
    if type(name) == "string" and type(n) == "number" and n >= 0 then items[name] = math.floor(n) end
  end
  if not e then e = { pos = { x = c.x, y = c.y, z = c.z }, items = {} }; self.state.chests[key] = e end
  if m.audited then
    e.items = items
    e.audited = true
  else
    for name, n in pairs(items) do e.items[name] = (e.items[name] or 0) + n end
    e.audited = false
  end
  e.by, e.seq, e.at = from, m.seq, now()
  return { t = "ack", ok = true }
end

-- A newborn turtle (running the floppy bootstrapper) asks who it is. It is known once
-- the fabricator's birth job reported its id.
function H.born(self, from, m)
  local b = self.state.births[from]
  if not b then return { t = "none", retry_after = 5, reason = "not a known newborn (yet)" } end
  if b.site == "zone" and self.cfg.zone then
    b.asked = now()
    self.log:info(string.format("born: turtle %d gets a miner config", from))
    return { t = "you_are", site = "zone", cfg = C.minerConfig(self.cfg, os.getComputerID()), version = self.manifest.version }
  end
  local site
  for _, s in ipairs(self.cfg.sites) do if s.id == b.site then site = s end end
  if not site then return { t = "none", retry_after = 60, reason = "site " .. tostring(b.site) .. " is gone" } end
  b.asked = now()
  self.log:info(string.format("born: turtle %d gets the config of site %s", from, site.id))
  return { t = "you_are", site = site.id, cfg = C.workerConfig(site, os.getComputerID()), version = self.manifest.version }
end

-- ----------------------------------------------------------------- M3d zone
local function validPos(p)
  return type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" and type(p.z) == "number"
end

function Server:minerHello(from, m)
  local w = self:worker(from)
  w.role, w.site, w.version, w.fuel, w.pos, w.task = "miner", "zone", m.version, m.fuel, m.pos, m.task
  w.halt = nil
  w.boots = (w.boots or 0) + 1
  local z = self.cfg.zone
  if not z then return { t = "ack", site_ok = false, reason = "this coordinator has no zone", version = self.manifest.version } end
  local docks = self.state.zone.docks
  local mine_i
  for i = 1, #z.docks do if docks[i] == from then mine_i = i end end
  if not mine_i and validPos(m.pos) then -- standing on a free dock: take it
    for i, d in ipairs(z.docks) do
      if docks[i] == nil and zonemod.same(d, m.pos) then mine_i = i end
    end
  end
  if not mine_i then -- not standing on a dock (a newborn): the far end first, the user fills docks from the start
    for i = #z.docks, 1, -1 do if docks[i] == nil then mine_i = i; break end end
  end
  if not mine_i then return { t = "ack", site_ok = false, reason = "no free dock", version = self.manifest.version } end
  docks[mine_i] = from
  local d = z.docks[mine_i]
  return { t = "ack", site_ok = true, dock = { i = mine_i, x = d.x, y = d.y, z = d.z }, version = self.manifest.version }
end

function Server:zoneDone()
  local fin = {}
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.site == "zone" and t.status == "done" then fin[id] = true end
  end
  return fin
end

function Server:zoneTask(from, m)
  local z = self.cfg.zone
  if not z then return { t = "none", retry_after = 120, reason = "no zone" } end
  local w = self:worker(from)
  w.role, w.site = "miner", "zone"
  if validPos(m.pos) then w.pos = m.pos end
  self:expireLeases()
  local t0 = now()
  local function msg(t)
    w.task = t.id
    return { t = "assign", task = { id = t.id, site = "zone", box = copyBox(t.box), done = t.done, total = t.total } }
  end
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.site == "zone" and t.status == "leased" and t.owner == from then
      t.lease_until = t0 + self.lease_ms
      return msg(t)
    end
  end
  -- reachable open boxes: the entry box, or next to a finished one; nearest first
  local boxes, fin, entry = zonemod.boxes(z), self:zoneDone(), zonemod.entryId(z)
  local hops = { [entry] = 0 }
  local queue, qi = { entry }, 1
  while queue[qi] do
    local id = queue[qi]; qi = qi + 1
    for _, nb in ipairs(zonemod.neighbours(boxes, boxes[id])) do
      if hops[nb.id] == nil then hops[nb.id] = hops[id] + 1; queue[#queue + 1] = nb.id end
    end
  end
  local best
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.site == "zone" and t.status == "open" then
      local reachable = (id == entry)
      if not reachable then
        for _, nb in ipairs(zonemod.neighbours(boxes, boxes[id])) do if fin[nb.id] then reachable = true end end
      end
      local mineFirst = (t.last_owner == from) and 0 or 1 -- a box we had: back to it first
      if reachable then
        local rank = mineFirst * 1000 + (hops[id] or 999)
        if not best or rank < best.rank or (rank == best.rank and id < best.id) then best = { id = id, rank = rank } end
      end
    end
  end
  if not best then return { t = "none", retry_after = 30, reason = "no reachable zone box free" } end
  local t = self.state.tasks[best.id]
  t.status, t.owner, t.lease_until, t.assigned = "leased", from, t0 + self.lease_ms, t0
  self.log:info(string.format("zone box %s -> miner %d", t.id, from))
  return msg(t)
end

-- One turtle in shared space at a time (the travel lease). A turtle that asks while
-- standing in shared space (not on its dock, not in its own box) is "stranded": it is
-- remembered with its position, routes never go through it, and it gets the lease
-- first. A lease owner that reports a turtle in its way for a while (`blocked`) gives
-- the lease up while somebody is stranded; a stranded turtle whose way is blocked gets
-- a detour to its own dock.
function H.travel(self, from, m)
  local z = self.cfg.zone
  if not z then return { t = "none", retry_after = 120, reason = "no zone" } end
  if not validPos(m.pos) or type(m.to) ~= "table" then return { t = "none", retry_after = 10, reason = "bad travel request" } end
  local zs = self.state.zone
  zs.waiting = zs.waiting or {}
  local t0 = now()
  if m.to.kind == "box" then -- back after a long outage: take our open box back
    local t = self.state.tasks[m.to.id or ""]
    if t and t.site == "zone" then self:reclaim(t, from) end
  end
  -- a mover waiting or travelling keeps its box
  local work, workBox
  for _, id in ipairs(self.state.order) do
    local t = self.state.tasks[id]
    if t.site == "zone" and t.status == "leased" and t.owner == from then
      t.lease_until = t0 + self.lease_ms
      work, workBox = id, t.box
    end
  end
  local myDock
  for i = 1, #z.docks do if zs.docks[i] == from then myDock = i end end
  local p = m.pos
  local atDock = myDock and zonemod.same(z.docks[myDock], p)
  local inBox = workBox and zonemod.inBox(workBox, p.x, p.y, p.z)
  local shared = not atDock and not inBox
  local w = self:worker(from)
  w.pos = p
  -- fresh stranded turtles other than the asker
  local stranded = {}
  for id, e in pairs(zs.waiting) do
    if tonumber(id) ~= from and t0 - e.at < 30000 then stranded[#stranded + 1] = { id = tonumber(id), pos = e.pos } end
  end
  table.sort(stranded, function(a, b) return a.id < b.id end)
  -- whatever the answer, a turtle standing in shared space is known (until it gets a route)
  if shared then zs.waiting[tostring(from)] = { pos = { x = p.x, y = p.y, z = p.z }, at = t0 } end
  local function wait(reason, retry)
    return { t = "none", retry_after = retry or 3, reason = reason }
  end
  local tr = zs.transit
  if tr and tr.owner ~= from and tr.expires > t0 then
    return wait("travel busy: turtle " .. tostring(tr.owner) .. " is moving")
  end
  if tr and tr.owner == from and m.blocked and #stranded > 0 then
    zs.transit = nil
    zs.blocked = { by = from, at = t0 }
    self.log:info(string.format("travel: turtle %d steps aside for stranded turtle %d", from, stranded[1].id))
    return wait("yielding to stranded turtle " .. stranded[1].id)
  end
  if not shared and #stranded > 0 then
    return wait("waiting for stranded turtle " .. stranded[1].id .. " to clear the way", 5)
  end
  local dest
  if m.to.kind == "dock" then
    if not myDock then return { t = "none", retry_after = 30, reason = "no dock for you (send hello)" } end
    dest = { kind = "dock", i = myDock }
  elseif m.to.kind == "service" then
    dest = { kind = "service" }
  elseif m.to.kind == "box" then
    local t = self.state.tasks[m.to.id or ""]
    if not t or t.site ~= "zone" or t.owner ~= from then
      return { t = "none", retry_after = 3, reason = "not your box", drop = true }
    end
    dest = { kind = "box", id = t.id }
  else
    return { t = "none", retry_after = 10, reason = "bad destination" }
  end
  local avoid = {}
  for _, e in ipairs(stranded) do avoid[e.pos.x .. "," .. e.pos.y .. "," .. e.pos.z] = e.id end
  local function plan(d)
    local pts, err = zonemod.route(z, { finished = self:zoneDone(), work = work }, p, d)
    if not pts then return nil, err end
    for k in pairs(zonemod.routeCells(p, pts)) do
      if avoid[k] then return nil, "turtle " .. avoid[k] .. " stands at " .. k end
    end
    return pts
  end
  local pts, err = plan(dest)
  if not pts and shared and myDock and dest.kind ~= "dock" then
    local p2 = plan({ kind = "dock", i = myDock })
    if p2 then pts, dest = p2, { kind = "dock", i = myDock, detour = true } end
  end
  if not pts then
    if m.blocked then zs.blocked = { by = from, at = t0 } end
    return wait("no route: " .. tostring(err), 5)
  end
  zs.waiting[tostring(from)] = nil
  zs.grant = (zs.grant or 0) + 1
  zs.transit = { owner = from, grant = zs.grant, expires = t0 + (self.cfg.transit_s or 120) * 1000, dest = dest.kind }
  self.log:info(string.format("travel %d: turtle %d %d,%d,%d -> %s%s%s (%d legs)", zs.grant, from, p.x, p.y, p.z,
    dest.kind, dest.id and (" " .. dest.id) or "", dest.detour and " (detour)" or "", #pts))
  return { t = "route", grant = zs.grant, points = pts, dest = dest.kind }
end

function H.travel_renew(self, from, m)
  local tr = self.state.zone.transit
  if tr and tr.owner == from and tr.grant == m.grant then
    tr.expires = now() + (self.cfg.transit_s or 120) * 1000
    return { t = "ack", ok = true }
  end
  return { t = "ack", ok = false, reason = "not your grant" }
end

function H.arrived(self, from, m)
  local tr = self.state.zone.transit
  if tr and tr.owner == from and tr.grant == m.grant then
    self.state.zone.transit = nil
    self.log:info(string.format("travel %d: turtle %d arrived", m.grant, from))
  end
  return { t = "ack", ok = true }
end

function H.halt(self, from, m)
  local w = self:worker(from)
  w.halt = tostring(m.reason)
  failure(self.state, string.format("worker %d halted: %s", from, tostring(m.reason)))
  return { t = "ack", ok = true }
end

-- ---------------------------------------------------------------- craft jobs
local function jobMsg(j)
  return { id = j.id, item = j.item, n = j.n, why = j.why, no_me = j.no_me or nil, kind = j.kind, site = j.site,
    stage = j.stage, topup = j.topup or nil }
end

-- The config of an M3d miner (newborns of the zone, and the miner bundle)
function C.minerConfig(cfg, coordId)
  return store.serialise({ role = "miner", zone = cfg.zone, gps = { enabled = true }, net = { coordinator = coordId } })
end

-- The worker config a newborn of `site` gets (a store-serialised table literal): its
-- home is the birth cell, its region the home plus the site's boxes.
function C.workerConfig(site, coordId)
  local h = site.home
  local r = { x1 = h.x, y1 = h.y, z1 = h.z, x2 = h.x, y2 = h.y, z2 = h.z }
  for _, b in ipairs(site.boxes) do
    r.x1, r.y1, r.z1 = math.min(r.x1, b.x1), math.min(r.y1, b.y1), math.min(r.z1, b.z1)
    r.x2, r.y2, r.z2 = math.max(r.x2, b.x2), math.max(r.y2, b.y2), math.max(r.z2, b.z2)
  end
  local exits
  if h.exits then exits = {}; for i, d in ipairs(h.exits) do exits[i] = d end end
  return store.serialise({
    site = site.id,
    home = { x = h.x, y = h.y, z = h.z, f = h.f, exits = exits },
    region = site.region or r,
    gps = { enabled = true },
    net = { coordinator = coordId },
  })
end

-- A fabricator asks for work. It always gets back the job it already owns (so a
-- fabricator that rebooted resumes it); otherwise the oldest queued job.
-- M3 has one fabricator, so jobs have no lease expiry.
function H.job_request(self, from, m)
  local w = self:worker(from)
  w.role = "fabricator"
  if m.version then w.version = m.version end
  -- a job only goes to a fabricator running the coordinator's code: older code may not
  -- know the job kind (in game an M3b fabricator took a birth job as "craft a turtle")
  if m.version ~= self.manifest.version then
    return { t = "none", retry_after = 10, update = true,
      reason = "update to " .. tostring(self.manifest.version) .. " first (you run " .. tostring(m.version) .. ")" }
  end
  for _, id in ipairs(self.state.job_order) do
    local j = self.state.jobs[id]
    if j.status == "active" and j.owner == from then return { t = "job", job = jobMsg(j) } end
  end
  local gridReady = not self.cfg.grid or (self.state.grid and self.state.grid.built)
  for _, id in ipairs(self.state.job_order) do
    local j = self.state.jobs[id]
    -- M4: a request goes into the colony grid, so it waits until the grid is built (M5:
    -- the machine column is built from the shaft, after the grid as well)
    if j.status == "queued" and ((j.kind ~= "request" and j.kind ~= "build_machines") or gridReady) then
      j.status, j.owner, j.started = "active", from, now()
      self.log:info(string.format("job %s (%d x %s) -> fabricator %d", j.id, j.n, j.item, from))
      return { t = "job", job = jobMsg(j) }
    end
  end
  return { t = "none", retry_after = 30 }
end

function H.job_done(self, from, m)
  local j = self.state.jobs[m.id or ""]
  if not j then return { t = "ack", ok = false, reason = "unknown job" } end
  if j.owner ~= from then return { t = "ack", ok = false, reason = "not your job" } end
  if j.status ~= "active" then return { t = "ack", ok = true, stale = true } end
  j.status = m.ok and "done" or "failed"
  j.got = type(m.got) == "number" and m.got or 0
  j.reason = m.reason and tostring(m.reason) or nil
  j.finished = now()
  if j.kind == "birth" and type(m.newborn) == "number" then
    self.state.births[m.newborn] = { site = j.site, job = j.id, at = now() }
    self.log:info(string.format("birth: turtle %d is the worker of site %s", m.newborn, tostring(j.site)))
  end
  if m.ok then
    self.log:info(string.format("job %s done: %d x %s", j.id, j.got, j.item))
  else
    failure(self.state, string.format("job %s failed on %d: %s", j.id, from, tostring(j.reason)))
  end
  return { t = "ack", ok = true }
end

-- one ME ledger entry, numbered per sender (a resent entry is counted once)
function H.me_ledger(self, from, m)
  local e = m.entry
  if type(m.seq) ~= "number" or type(e) ~= "table" or type(e.item) ~= "string" or type(e.n) ~= "number"
      or e.n < 0 or (e.dir ~= "out" and e.dir ~= "in") then
    return { t = "ack", ok = false, reason = "bad me_ledger" }
  end
  local me = self.state.me
  local k = tostring(from)
  if m.seq <= (me.seq[k] or 0) then return { t = "ack", ok = true, stale = true } end
  me.seq[k] = m.seq
  local n = math.floor(e.n)
  local tot = (e.dir == "out") and me.out or me.inn
  tot[e.item] = (tot[e.item] or 0) + n
  me.log[#me.log + 1] = { at = now(), by = from, seq = m.seq, dir = e.dir, item = e.item, n = n,
    route = e.route and tostring(e.route) or nil, job = e.job and tostring(e.job) or nil,
    why = e.why and tostring(e.why) or nil }
  while #me.log > ME_LOG_MAX do table.remove(me.log, 1) end
  return { t = "ack", ok = true }
end

local PURE = {}
function PURE.version(self) -- "version?"
  return { t = "version", version = self.manifest.version, files = self.manifest.files }
end

function PURE.file_get(self, from, m)
  local data = self.contents[m.path or ""]
  if not data or type(m.offset) ~= "number" or m.offset < 0 or m.offset > #data then
    return { t = "file", path = m.path, offset = m.offset, error = "no such file" }
  end
  local chunk = data:sub(m.offset + 1, m.offset + netmod.CHUNK)
  return { t = "file", path = m.path, offset = m.offset, data = chunk,
    eof = m.offset + #chunk >= #data, size = #data }
end

function Server:handle(from, m)
  local w = self.state.workers[tostring(from)]
  if w then w.last_seen = now() end
  if m.t == "version?" or m.t == "file_get" then
    local fn = (m.t == "version?") and PURE.version or PURE.file_get
    local ok, reply = pcall(fn, self, from, m)
    if not ok then reply = { t = "error", reason = "internal error" }; self.log:error(tostring(reply)) end
    self.net:reply(from, m, reply)
    return
  end
  local cached = netmod.cacheGet(self.state.cache, from, m.rid)
  if cached then
    self.net:send(from, cached)
    return
  end
  -- the turtle holding the travel lease is alive: keep its lease (any message)
  local zs = self.state.zone
  if zs and zs.transit and zs.transit.owner == from then
    zs.transit.expires = now() + (self.cfg.transit_s or 120) * 1000
  end
  local h = H[m.t]
  local reply
  if not h then
    reply = { t = "error", reason = "unknown message type " .. m.t }
  else
    local ok, r = pcall(h, self, from, m)
    if ok then reply = r else
      self.log:error("handler " .. m.t .. ": " .. tostring(r))
      reply = { t = "error", reason = "internal error" }
    end
  end
  self:worker(from).last_seen = now()
  local z = self.cfg.zone
  if z and z.service_old and type(reply) == "table" then
    reply.service = z.service
    reply.service_old = z.service_old
  end
  reply.rid = m.rid
  netmod.cachePut(self.state.cache, from, m.rid, reply, 16)
  self:save() -- state change + cached reply in one save, BEFORE replying
  self.net:send(from, reply)
end

-- --------------------------------------------------------------------- status
function C.statusText(state, version)
  local L = {}
  local t0 = now()
  L[#L + 1] = "colony coordinator " .. tostring(version) .. "  (epoch " .. t0 .. ")"
  L[#L + 1] = "workers:"
  local ids = {}
  for k in pairs(state.workers) do ids[#ids + 1] = k end
  table.sort(ids)
  for _, k in ipairs(ids) do
    local w = state.workers[k]
    local p = w.pos
    L[#L + 1] = string.format("  %s site %s seen %ss ago fuel %s pos %s task %s%s", k, tostring(w.site),
      w.last_seen and math.floor((t0 - w.last_seen) / 1000) or "?", tostring(w.fuel),
      p and (p.x .. "," .. p.y .. "," .. p.z) or "?", tostring(w.task), w.halt and ("  HALTED: " .. w.halt) or "")
  end
  L[#L + 1] = "tasks:"
  for _, id in ipairs(state.order) do
    local t = state.tasks[id]
    if t.site ~= "zone" or t.status ~= "open" or t.done > 0 then -- untouched zone boxes: in the zone summary
      L[#L + 1] = string.format("  %s %s %d/%d owner %s", id, t.status, t.done, t.total, tostring(t.owner))
    end
  end
  L[#L + 1] = "ledger:"
  local totals = C.totals(state)
  local names = {}
  for n in pairs(totals) do names[#names + 1] = n end
  table.sort(names)
  for _, n in ipairs(names) do L[#L + 1] = string.format("  %s %d", n, totals[n]) end
  local bl = {}
  for id, b in pairs(state.births or {}) do bl[#bl + 1] = { id = id, b = b } end
  table.sort(bl, function(a, b) return a.id < b.id end)
  local gs = state.grid
  if gs and (gs.seq > 0 or gs.built) then
    L[#L + 1] = string.format("grid: %s (%d ordered, %d failed in a row)", gs.built and "built" or
      (gs.last and ("building " .. gs.last) or "not built"), gs.seq, gs.fails)
  end
  local ms = state.machines
  if ms and ms.seq > 0 then
    L[#L + 1] = string.format("machines: stage %d/%d built%s (%d ordered, %d failed in a row)", ms.stage,
      ms.n or #C.MACHINE_STAGES, ms.last and (", building " .. ms.last) or "", ms.seq, ms.fails)
  end
  local ss = state.stock
  if ss and ss.seq > 0 then
    local sl = {}
    for item, it in pairs(ss.items) do
      sl[#sl + 1] = string.format("%s last got %s%s", item, tostring(it.got or "-"),
        (it.fails or 0) > 0 and (", " .. it.fails .. " failed: " .. tostring(it.reason)) or "")
    end
    table.sort(sl)
    L[#L + 1] = string.format("stock: %d ordered%s", ss.seq, ss.last and (", running " .. ss.last) or "")
    for _, x in ipairs(sl) do L[#L + 1] = "  " .. x end
  end
  local a = state.auto
  if a and (a.seq > 0 or a.why) then
    L[#L + 1] = string.format("autonomy: %d ordered, %d failed in a row, %s", a.seq, a.fails,
      a.why and ("waiting: " .. a.why) or "ordering")
  end
  if #bl > 0 then
    L[#L + 1] = "births:"
    for _, e in ipairs(bl) do
      L[#L + 1] = string.format("  turtle %d -> site %s (job %s)%s", e.id, tostring(e.b.site), tostring(e.b.job),
        e.b.asked and ", config sent" or "")
    end
  end
  local zs = state.zone
  if zs and (next(zs.docks) or zs.transit) then
    L[#L + 1] = "zone:"
    local dl = {}
    for i, id in pairs(zs.docks) do dl[#dl + 1] = string.format("%d=turtle %d", i, id) end
    table.sort(dl)
    L[#L + 1] = "  docks: " .. table.concat(dl, ", ")
    local tr = zs.transit
    L[#L + 1] = "  travelling: " .. (tr and string.format("turtle %d (grant %d, to %s)", tr.owner, tr.grant, tostring(tr.dest)) or "nobody")
    local n, done, leased = 0, 0, {}
    for _, id in ipairs(state.order) do
      local t = state.tasks[id]
      if t.site == "zone" then
        n = n + 1
        if t.status == "done" then done = done + 1 end
        if t.status == "leased" then leased[#leased + 1] = string.format("%s %d/%d by %d", id, t.done, t.total, t.owner) end
      end
    end
    L[#L + 1] = string.format("  boxes: %d/%d done; mining: %s", done, n, #leased > 0 and table.concat(leased, ", ") or "none")
  end
  L[#L + 1] = "craft jobs:"
  for _, id in ipairs(state.job_order or {}) do
    local j = state.jobs[id]
    L[#L + 1] = string.format("  %s %s %d x %s owner %s%s%s", id, j.status, j.n, j.item, tostring(j.owner),
      j.got and (" got " .. j.got) or "", j.reason and (" (" .. j.reason .. ")") or "")
  end
  local me = state.me or C.newMe()
  L[#L + 1] = "ME withdrawals (total out / in):"
  local mn = {}
  for n in pairs(me.out) do mn[n] = true end
  for n in pairs(me.inn) do mn[n] = true end
  local ml = {}
  for n in pairs(mn) do ml[#ml + 1] = n end
  table.sort(ml)
  for _, n in ipairs(ml) do L[#L + 1] = string.format("  %s %d / %d", n, me.out[n] or 0, me.inn[n] or 0) end
  for i = math.max(1, #me.log - 5), #me.log do
    local e = me.log[i]
    L[#L + 1] = string.format("  #%d %s %d x %s via %s (%s; %s)", e.seq, e.dir, e.n, e.item, tostring(e.route),
      tostring(e.job), tostring(e.why))
  end
  L[#L + 1] = "recent failures:"
  for i = math.max(1, #state.failures - 5), #state.failures do
    L[#L + 1] = "  " .. state.failures[i].text
  end
  return table.concat(L, "\n") .. "\n"
end

function C.totals(state)
  local tot = {}
  for _, c in pairs(state.chests) do
    for n, k in pairs(c.items) do tot[n] = (tot[n] or 0) + k end
  end
  return tot
end

function Server:writeStatus()
  local text = C.statusText(self.state, self.manifest.version)
  pcall(function()
    local f = fs.open("/colony/status.txt", "w")
    if f then f.write(text); f.close() end
  end)
  local mon = peripheral.find and peripheral.find("monitor")
  if mon then
    pcall(function()
      mon.setTextScale(0.5)
      mon.clear()
      local _, h = mon.getSize()
      local y = 1
      for line in text:gmatch("[^\n]+") do
        if y > h then break end
        mon.setCursorPos(1, y); mon.write(line); y = y + 1
      end
    end)
  end
end

-- ------------------------------------------------------------- M3e autonomy
-- Turtles that count toward the cap: miners, M2 workers (a site, no role) and newborns.
function C.liveTurtles(state)
  local ids = {}
  for k, w in pairs(state.workers) do
    if w.role == "miner" or (w.role == nil and w.site ~= nil) then ids[tonumber(k) or k] = true end
  end
  for id in pairs(state.births) do ids[id] = true end
  local n = 0
  for _ in pairs(ids) do n = n + 1 end
  return n
end

-- Why no birth may be ordered now (nil = go ahead). Pure: state, cfg, clock.
function C.birthBlocker(state, cfg, t)
  local b = cfg.births
  if not b or not cfg.zone then return "births off" end
  local a = state.auto
  for _, id in ipairs(state.job_order) do
    local j = state.jobs[id]
    if j.kind == "birth" and (j.status == "queued" or j.status == "active") then return "birth " .. id .. " under way" end
  end
  local live = C.liveTurtles(state)
  if live >= b.cap then return "at the cap (" .. live .. "/" .. b.cap .. ")" end
  local left = 0
  for _, task in pairs(state.tasks) do
    if task.site == "zone" and task.status ~= "done" then left = left + 1 end
  end
  if left <= live then return "zone work for " .. left .. " boxes, " .. live .. " turtles" end
  if a.fails >= (b.max_failures or 3) then return "stopped after " .. a.fails .. " failed births" end
  if a.fails > 0 and t - (a.last_fail or 0) < (b.backoff_s or 120) * 1000 then return "backing off after a failed birth" end
  -- the birth cell must be free: every newborn has reported a position elsewhere (or is stuck for long)
  local cell = cfg.zone.nursery and cfg.zone.nursery[1]
  for id, nb in pairs(state.births) do
    local w = state.workers[tostring(id)]
    local away = w and validPos(w.pos) and not (cell and zonemod.same(cell, w.pos))
    if not away and t - (nb.at or 0) < (b.stuck_s or 900) * 1000 then
      return "newborn " .. tostring(id) .. " still in the birth cell"
    end
  end
  return nil
end

-- once the grid is built, the zone's service cell is the grid's (in memory: cfg.zone is
-- what routes, newborn configs and replies use)
function C.applyGrid(state, cfg)
  local g, z = cfg.grid, cfg.zone
  if not (g and z and state.grid and state.grid.built) then return end
  if zonemod.same(z.service, g.service) then return end
  z.service_old = z.service
  z.service = { x = g.service.x, y = g.service.y, z = g.service.z }
end

-- M4: order the grid build once; settle it; switch the service cell when it is done.
-- Returns true if state changed.
function Server:gridAutonomy()
  local g = self.cfg.grid
  if not g then return false end
  local gs = self.state.grid
  if gs.built then return false end
  if gs.last then
    local j = self.state.jobs[gs.last]
    if j and j.status == "done" then
      gs.built, gs.last, gs.fails = now(), nil, 0
      C.applyGrid(self.state, self.cfg)
      self.log:info(string.format("grid built: the service cell is now %d,%d,%d", g.service.x, g.service.y, g.service.z))
      return true
    elseif j and j.status == "failed" then
      gs.fails, gs.last_fail, gs.last = gs.fails + 1, now(), nil
      self.log:warn(string.format("grid build %s failed (%d in a row): %s", j.id, gs.fails, tostring(j.reason)))
      return true
    end
    return false
  end
  if gs.fails >= (g.max_failures or 3) then return false end
  if gs.fails > 0 and now() - (gs.last_fail or 0) < (g.backoff_s or 300) * 1000 then return false end
  gs.seq = gs.seq + 1
  local id = "grid-build-" .. gs.seq
  local j = C.addJob(self.state, id, "ae2:drive", 1, "M4: build the colony's AE2 grid column")
  j.kind = "build_grid"
  gs.last = id
  self.log:info("autonomy: ordered " .. id)
  return true
end

-- M5: order the machine column, one stage at a time, after the grid. Returns true if state changed.
function Server:machinesAutonomy()
  local m = self.cfg.machines
  if not m then return false end
  local ms = self.state.machines
  local nst = C.machineStages(m)
  if ms.n ~= nst then ms.n = nst end
  if ms.stage >= nst then return false end
  if self.cfg.grid and not (self.state.grid and self.state.grid.built) then return false end
  if ms.last then
    local j = self.state.jobs[ms.last]
    if j and j.status == "done" then
      ms.stage, ms.last, ms.fails = ms.stage + 1, nil, 0
      ms.built = ms.stage >= nst and now() or nil
      self.log:info(string.format("machines: stage %d of %d built", ms.stage, nst))
      return true
    elseif j and j.status == "failed" then
      ms.fails, ms.last_fail, ms.last = ms.fails + 1, now(), nil
      self.log:warn(string.format("machine build %s failed (%d in a row): %s", j.id, ms.fails, tostring(j.reason)))
      return true
    end
    return false
  end
  if ms.fails >= (m.max_failures or 3) then return false end
  if ms.fails > 0 and now() - (ms.last_fail or 0) < (m.backoff_s or 300) * 1000 then return false end
  ms.seq = ms.seq + 1
  local stage = ms.stage + 1
  local id = string.format("machines-%d-%d", stage, ms.seq)
  local j = C.addJob(self.state, id, C.MACHINE_STAGES[stage], 1, (stage >= 3 and "M6a: upgrade the machines in place, stage "
    or "M5: build the machine column, stage ") .. stage)
  j.kind, j.stage = "build_machines", stage
  ms.last = id
  self.log:info("autonomy: ordered " .. id)
  return true
end

-- M5: standing orders. Returns true if state changed.
local STOCK_KEEP = 10 -- finished stock jobs kept in the job list (older ones are dropped)
function Server:stockAutonomy()
  local cfg = self.cfg.stock
  if not cfg then return false end
  local ss = self.state.stock
  local changed = false
  if ss.last then
    local j = self.state.jobs[ss.last]
    if not j or j.status == "done" or j.status == "failed" then
      local it = ss.items[j and j.item or ""] or {}
      if j then ss.items[j.item] = it end
      if j and j.status == "done" then
        it.fails, it.next_at, it.got = 0, now() + (cfg.every_s or 300) * 1000, j.got
      elseif j then
        it.fails = (it.fails or 0) + 1
        it.next_at, it.reason = now() + (cfg.backoff_s or 600) * 1000, j.reason
        self.log:warn(string.format("stock job %s (%s) failed: %s", j.id, j.item, tostring(j.reason)))
      end
      ss.last, changed = nil, true
      self:pruneStockJobs()
    else
      return false
    end
  end
  if self.cfg.grid and not (self.state.grid and self.state.grid.built) then return changed end
  if self.cfg.machines and (self.state.machines.stage or 0) < math.min(C.STOCK_AFTER_STAGE, C.machineStages(self.cfg.machines)) then return changed end
  -- the fabricator's own work (births, builds, config jobs) goes first
  for _, id in ipairs(self.state.job_order) do
    local j = self.state.jobs[id]
    if j.status == "queued" or j.status == "active" then return changed end
  end
  local names = {}
  for item in pairs(cfg.items) do names[#names + 1] = item end
  table.sort(names)
  local start = 1
  for i, n in ipairs(names) do if n == ss.cursor then start = i + 1 end end
  for k = 0, #names - 1 do
    local item = names[(start - 1 + k) % #names + 1]
    local it = ss.items[item] or {}
    if now() >= (it.next_at or 0) then
      ss.seq = ss.seq + 1
      local id = "stock-" .. ss.seq
      local j = C.addJob(self.state, id, item, cfg.items[item], "M5: keep " .. cfg.items[item] .. " in the colony grid")
      j.kind, j.topup = "request", true
      ss.last, ss.cursor = id, item
      self.log:info("autonomy: ordered " .. id .. " (" .. item .. ")")
      return true
    end
  end
  return changed
end

function Server:pruneStockJobs()
  local finished = {}
  for i, id in ipairs(self.state.job_order) do
    local j = self.state.jobs[id]
    if j.topup and (j.status == "done" or j.status == "failed") then finished[#finished + 1] = i end
  end
  for k = #finished - STOCK_KEEP, 1, -1 do
    local i = finished[k]
    self.state.jobs[self.state.job_order[i]] = nil
    table.remove(self.state.job_order, i)
  end
end

-- Order the next birth when nothing blocks it. Returns true if state changed.
function Server:autonomy()
  local b = self.cfg.births
  if not b then return false end
  local a = self.state.auto
  local changed = false
  -- settle the last auto birth: success resets the failure count, failure starts a backoff
  if a.last then
    local j = self.state.jobs[a.last]
    if j and j.status == "done" then a.fails, a.last, changed = 0, nil, true
    elseif j and j.status == "failed" then
      a.fails, a.last_fail, a.last, changed = a.fails + 1, now(), nil, true
      self.log:warn(string.format("auto birth %s failed (%d in a row): %s", j.id, a.fails, tostring(j.reason)))
    end
  end
  local why = C.birthBlocker(self.state, self.cfg, now())
  -- right after a boot, give the turtles time to say hello (else they are not counted yet)
  if not why and self.started and now() - self.started < (b.warmup_s or 60) * 1000 then
    why = "warming up (turtles say hello first)"
  end
  if why ~= a.why then a.why, changed = why, true end
  if why then return changed end
  a.seq = a.seq + 1
  local id = "auto-birth-" .. a.seq
  local j = C.addJob(self.state, id, "computercraft:turtle_normal", 1,
    string.format("M3e: grow the colony (%d/%d turtles)", C.liveTurtles(self.state), b.cap))
  j.kind, j.site, j.no_me = "birth", "zone", b.no_me or nil
  a.last = id
  self.log:info("autonomy: ordered " .. id)
  return true
end

-- ----------------------------------------------------------------------- main
function Server:run()
  local cfg = self.cfg
  self.net = netmod.new({ log = self.log })
  local side, err = self.net:open(cfg.net and cfg.net.modem_side)
  if not side then
    self.log:error("coordinator: " .. tostring(err))
    return "halted", err
  end
  rednet.host("colony", "coordinator")
  self.log:info(string.format("coordinator up (version %s, %d tasks)", self.manifest.version, #self.state.order))
  print("colony coordinator " .. self.manifest.version .. " on " .. side)
  local every = (cfg.status_every_s or 10) * 1000
  while true do
    local from, msg = self.net:receive(5)
    if from then self:handle(from, msg) end
    if self:expireLeases() then self:save() end
    if self:autonomy() then self:save() end
    if self:gridAutonomy() then self:save() end
    if self:machinesAutonomy() then self:save() end
    if self:stockAutonomy() then self:save() end
    if now() >= self.nextStatus then
      self.nextStatus = now() + every
      self:writeStatus()
    end
  end
end

function C.main(overrides)
  local cfg = config.load()
  if overrides then for k, v in pairs(overrides) do cfg[k] = v end end
  local bad = C.validate(cfg)
  if bad then
    local log = logmod.new("/colony/log.txt", cfg.log_max_bytes)
    log:error("bad coordinator config: " .. bad)
    return "halted", "bad config: " .. bad
  end
  local srv = C.new(cfg)
  return srv:run()
end

C.Server = Server -- tests drive Server methods on a hand-made state
return C
