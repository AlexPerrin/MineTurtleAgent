-- worker.lua: a networked mining turtle (M2). Wraps the M1 loop:
--   boot (recovery, GPS) -> hello -> version check / self-update ->
--   loop { task_request -> mine the assigned box (progress reports, ledger
--   audit after each deposit) -> task_done }.
--
-- The coordinator only hands out boxes; the turtle's own safety does not
-- depend on it: an assigned box must lie inside this turtle's configured
-- approved region (cfg.region) and the site home must match cfg.home, else it
-- halts. While mining, the region gate allows only the current box, finished
-- boxes of the same site (to pass through) and home.
--
-- Reports (progress, ledger, task_done, halt) go through a persisted, bounded
-- outbox with fixed request ids, so they survive reboots and are applied once.
-- If the coordinator is silent the worker keeps mining its box, retries with
-- growing pauses, and when idle it simply waits and asks again.
local core = require("colony.core")
local store = require("colony.lib.store")
local regionmod = require("colony.lib.region")
local netmod = require("colony.lib.net")
local update = require("colony.lib.update")
local fuel = require("colony.lib.fuel")
local mine = require("colony.skills.mine_region")

local W = {}
local Worker = {}
Worker.__index = Worker
W.Worker = Worker -- the fabricator reuses request/flush/self-update

local DIRS = { up = { 0, 1, 0, "top" }, down = { 0, -1, 0, "bottom" } }

-- Point the region gate and the mine skill at the current assignment (or at
-- home only when there is none).
function W.applyAssignment(ctx)
  local a = ctx.state.assigned
  if a and not a.finished then
    ctx.region = regionmod.new(ctx.cfg, { work = a.box, pass = a.pass })
    ctx.box, ctx.task_id, ctx.task_start = a.box, a.id, a.done
  else
    ctx.region = regionmod.new(ctx.cfg, { work = false })
    ctx.box, ctx.task_id, ctx.task_start = nil, nil, nil
  end
end

-- Is an assignment acceptable? Returns nil or a reason.
function W.checkTask(cfg, task)
  if type(task) ~= "table" or type(task.id) ~= "string" or type(task.box) ~= "table" then return "malformed task" end
  if task.site ~= cfg.site then return "task for another site: " .. tostring(task.site) end
  local h = task.home
  if type(h) ~= "table" or h.x ~= cfg.home.x or h.y ~= cfg.home.y or h.z ~= cfg.home.z then
    return "coordinator's home for this site differs from my config"
  end
  local function okBox(b)
    if type(b) ~= "table" then return false end
    for _, k in ipairs({ "x1", "y1", "z1", "x2", "y2", "z2" }) do
      if type(b[k]) ~= "number" then return false end
    end
    return regionmod.contains(cfg.region, b)
  end
  if not okBox(task.box) then return "assigned box is outside my approved region" end
  for _, b in ipairs(task.pass or {}) do
    if not okBox(b) then return "pass-through box is outside my approved region" end
  end
  return nil
end

function W.new(ctx)
  local self = setmetatable({ ctx = ctx, cfg = ctx.cfg, s = ctx.state }, Worker)
  local n = ctx.cfg.net
  self.net = netmod.new({ timeout = n.timeout, tries = n.tries, backoff_max = n.backoff_max, log = ctx.log })
  self.s.outbox = self.s.outbox or {}
  self.silent_until = 0
  self.silent_wait = 0
  self.cells = 0
  self.coord = n.coordinator
  self.lookups = 0
  return self
end

function Worker:save() self.ctx.save() end

function Worker:openNet()
  local side, err = self.net:open(self.cfg.net.modem_side)
  if not side then return false, err end
  return true
end

-- The coordinator's id (configured, or looked up; nil if not found).
function Worker:coordinator()
  if self.coord then return self.coord end
  local ok, id = pcall(rednet.lookup, "colony", "coordinator")
  if ok and id then self.coord = id end
  return self.coord
end

function Worker:request(msg, opts)
  local to = self:coordinator()
  if not to then return nil, "coordinator not found" end
  local r, err = self.net:request(to, msg, opts)
  if not r and not self.cfg.net.coordinator then
    self.lookups = self.lookups + 1
    if self.lookups >= 3 then self.coord, self.lookups = nil, 0 end -- look it up again
  elseif r then
    self.lookups = 0
  end
  return r, err
end

-- ------------------------------------------------------------------ outbox
function Worker:enqueue(msg)
  self.net:enqueue(self.s.outbox, msg, self.cfg.net.outbox_max)
  self:save()
end

function Worker:onAck(e, reply)
  if e.t == "task_done" and self.s.assigned and self.s.assigned.id == e.task and self.s.assigned.finished then
    self.s.assigned = nil
  end
  if reply and reply.ok == false and reply.reason then
    self.ctx.log:warn("coordinator refused " .. e.t .. ": " .. tostring(reply.reason))
  end
end

-- Try to send queued reports. With `force` the silence back-off is ignored.
-- Returns true when the outbox is empty.
function Worker:flush(force, opts)
  local box = self.s.outbox
  if #box == 0 then return true end
  if not force and os.clock() < self.silent_until then return false end
  local to = self:coordinator()
  local ok = false
  if to then
    ok = self.net:flush(to, box, function() self:save() end, opts or { tries = 1, timeout = 1.5 },
      function(e, r) self:onAck(e, r) end)
  end
  if ok then
    self.silent_wait = 0
  else
    self.silent_wait = math.min(math.max(self.silent_wait * 2, 2), self.cfg.net.silent_max)
    self.silent_until = os.clock() + self.silent_wait
  end
  return ok
end

-- Keep trying for up to `seconds` (used before stopping on a halt).
function Worker:flushFor(seconds)
  local deadline = os.clock() + seconds
  while os.clock() < deadline do
    if self:flush(true, { tries = 2, timeout = 2 }) then return true end
    os.sleep(2)
  end
  return false
end

-- ---------------------------------------------------------------- reports
function Worker:position()
  local p = self.s.pos
  return p and { x = p.x, y = p.y, z = p.z, f = p.f } or nil
end

function Worker:onCell(t)
  self.cells = self.cells + 1
  if self.cells % self.cfg.net.progress_every == 0 or t.done == t.total then
    self:enqueue({ t = "progress", task = t.id, done = t.done, digs = t.digs, fuel = fuel.level(),
      pos = self:position() })
    self:flush(false, { tries = 1, timeout = 1 })
  end
end

-- Report the deposit chest: a full audit through the generic inventory
-- peripheral when possible, else the deposited delta (audited = false).
function Worker:onDeposit(dropped)
  local d = DIRS[self.cfg.deposit_dir]
  local h = self.cfg.home
  if not d then return end -- a chest in front: position depends on facing; not audited
  local chest = { x = h.x + d[1], y = h.y + d[2], z = h.z + d[3] }
  local key = chest.x .. "," .. chest.y .. "," .. chest.z
  local items, audited = nil, false
  local okW, p = pcall(peripheral.wrap, d[4])
  if okW and p and p.list then
    local okL, list = pcall(p.list)
    if okL and type(list) == "table" then
      items, audited = {}, true
      for _, it in pairs(list) do items[it.name] = (items[it.name] or 0) + it.count end
    end
  end
  if not audited then
    items = dropped or {}
    if next(items) == nil then return end
  else
    local sum = store.checksum(store.serialise(items))
    if sum == self.s.last_audit then return end -- nothing changed since the last report
    self.s.last_audit = sum
  end
  self.s.ledger_seq = (self.s.ledger_seq or 0) + 1
  self:enqueue({ t = "ledger", chest = chest, chest_key = key, items = items, audited = audited,
    seq = self.s.ledger_seq })
end

function Worker:atHome()
  local p, h = self.s.pos, self.cfg.home
  return p and p.x == h.x and p.y == h.y and p.z == h.z
end

-- -------------------------------------------------------------- self-update
-- Returns "same", "failed", "no_reply" or does not return (reboots).
function Worker:checkUpdate()
  if not self.cfg.update.enabled then return "same" end
  -- code is only taken from a coordinator whose id is pinned in the config,
  -- never from whoever answers a lookup
  if not self.cfg.net.coordinator then
    if not self.warned_unpinned then
      self.warned_unpinned = true
      self.ctx.log:warn("self-update off: set net.coordinator (the coordinator's computer id) to enable it")
    end
    return "same"
  end
  self.last_update_check = os.clock()
  local r = self:request({ t = "version?" })
  if not r or r.t ~= "version" then return "no_reply" end
  local mine_v = update.version()
  if type(r.version) ~= "string" or #r.version > 40 or r.version:find("[%c]") then return "failed" end
  if r.version == mine_v then return "same" end
  local bad = update.checkManifest(r.files)
  if bad then self.ctx.log:warn("update refused: " .. bad); return "failed" end
  local need = update.diff(r.files)
  self.ctx.log:info(string.format("update %s -> %s: %d files", mine_v, r.version, #need))
  local staged = {}
  for _, p in ipairs(need) do
    local data, err = self:fetch(p, r.files[p])
    if not data then
      self.ctx.log:warn("update aborted (" .. p .. "): " .. tostring(err))
      return "failed"
    end
    staged[p] = data
  end
  local ok, err = update.install(staged, r.files, r.version)
  if not ok then
    self.ctx.log:warn("update not installed: " .. tostring(err))
    return "failed"
  end
  self.ctx.log:info("updated to " .. r.version .. "; rebooting")
  os.reboot()
  return "failed" -- not reached in CC
end

function Worker:fetch(path, info)
  local parts, offset = {}, 0
  local maxChunks = math.floor(info.size / netmod.CHUNK) + 2
  for _ = 1, maxChunks do
    local r = self:request({ t = "file_get", path = path, offset = offset }, { tries = 4 })
    if not r then return nil, "no reply" end
    if r.t ~= "file" or r.path ~= path or r.offset ~= offset or type(r.data) ~= "string"
        or #r.data > netmod.CHUNK then
      return nil, "bad chunk"
    end
    parts[#parts + 1] = r.data
    offset = offset + #r.data
    if offset > info.size then return nil, "too long" end
    if r.eof then
      local data = table.concat(parts)
      if #data ~= info.size or store.checksum(data) ~= info.sum then return nil, "checksum mismatch" end
      return data
    end
    if #r.data == 0 then return nil, "empty chunk" end
  end
  return nil, "too many chunks"
end

-- -------------------------------------------------------------------- run
function Worker:halt(reason, permanent)
  if not (self.s.halt and self.s.halt.reason == reason) then
    mine.halt(self.ctx, reason, permanent)
  end
  self:enqueue({ t = "halt", reason = reason, permanent = permanent or false })
  self:flushFor(30)
  return "halted", reason
end

function Worker:hello()
  local a = self.s.assigned
  local r = self:request({ t = "hello", site = self.cfg.site, pos = self:position(), fuel = fuel.level(),
    version = update.version(), task = a and a.id })
  if r and r.t == "ack" and r.site_ok == false then
    return false, tostring(r.reason)
  end
  return true, r ~= nil
end

function Worker:mineAssigned()
  local ctx = self.ctx
  local a = self.s.assigned
  W.applyAssignment(ctx)
  ctx.onCell = function(t) self:onCell(t) end
  ctx.onDeposit = function(dropped) self:onDeposit(dropped) end
  local res, why = mine.run(ctx)
  ctx.onCell, ctx.onDeposit = nil, nil
  if res ~= "done" then return res, why end
  a.finished = true
  local t = self.s.task
  self:enqueue({ t = "task_done", task = a.id, digs = t and t.digs })
  W.applyAssignment(ctx)
  self:flush(true)
  return "done"
end

function Worker:loop()
  local idleWait = 5
  while true do
    self:flush(false)
    local a = self.s.assigned
    if a and not a.finished then
      local res, why = self:mineAssigned()
      if res ~= "done" then return self:halt(why, self.s.halt and self.s.halt.permanent) end
      idleWait = 5
    elseif a and a.finished then
      -- task_done not acknowledged yet: keep trying, nothing else to do
      if not self:flush(true) then os.sleep(math.max(1, self.silent_wait)) end
    else
      if self:atHome() then self:onDeposit(nil) end -- idle audit (sent only if changed)
      if os.clock() - (self.last_update_check or 0) > self.cfg.update.check_s then self:checkUpdate() end
      local r = self:request({ t = "task_request", site = self.cfg.site })
      if r and r.t == "assign" then
        local bad = W.checkTask(self.cfg, r.task)
        if bad then
          self:enqueue({ t = "task_failed", task = r.task and r.task.id, reason = bad })
          return self:halt("refused assignment: " .. bad, true)
        end
        local tk = r.task
        self.s.assigned = { id = tk.id, box = tk.box, pass = tk.pass or {}, done = tk.done or 0, total = tk.total }
        self:save()
        self.ctx.log:info(string.format("assigned %s (%d/%s done)", tk.id, tk.done or 0, tostring(tk.total)))
      elseif r and r.t == "none" then
        if r.site_conflict then return self:halt(tostring(r.reason), false) end
        os.sleep(math.min(math.max(r.retry_after or 30, 1), 120))
      else
        idleWait = math.min(idleWait * 2, self.cfg.net.silent_max)
        os.sleep(idleWait)
      end
    end
  end
end

function W.main(overrides)
  local ctx = core.newContext(overrides)
  W.applyAssignment(ctx)
  local self = W.new(ctx)
  ctx.log:info("worker boot: site " .. tostring(ctx.cfg.site) .. ", version " .. update.version())
  local netOk, netErr = self:openNet()
  local res, why = core.boot(ctx)
  if res ~= "ok" then
    if netOk then
      self:enqueue({ t = "halt", reason = why, permanent = (ctx.state.halt and ctx.state.halt.permanent) or false })
      self:flushFor(30)
    end
    return res, why
  end
  if not netOk then return mine.halt(ctx, "worker: " .. tostring(netErr), false) end
  local ok, err = self:hello()
  if not ok then return self:halt(err, false) end
  self:checkUpdate()
  return self:loop()
end

return W
