-- net.lua: the colony's rednet protocol ("colony1", see docs/M2_DESIGN.md).
--
-- Every message: { v = 1, t = <type>, from = <computer id>, rid = <request id>, ... }.
-- Replies echo the rid. Requests are retried with the SAME rid until a reply
-- arrives (timeout, exponential backoff, capped tries), so the receiver must be
-- idempotent: the coordinator keeps a small reply cache per sender (cacheGet /
-- cachePut below). Messages may be lost, duplicated, delayed or reordered;
-- nothing here assumes otherwise. Oversized or malformed messages are dropped.
--
-- In CC an event that arrives while the program is busy (a turtle action, a
-- sleep) is discarded, so a reply is only seen while we wait in receive(). That
-- is why every exchange is "send, then wait right away".
local store = require("colony.lib.store")

local M = {}

M.PROTOCOL = "colony1"
M.MAX_BYTES = 16384      -- serialised size limit of one message
M.CHUNK = 4096           -- file transfer chunk size (bytes of payload)

local Net = {}
Net.__index = Net

-- Side name of a wireless modem, or nil.
function M.findModem()
  for _, side in ipairs(peripheral.getNames()) do
    if peripheral.getType(side) == "modem" then
      local ok, wireless = pcall(peripheral.call, side, "isWireless")
      if ok and wireless then return side end
    end
  end
  return nil
end

-- opts: protocol, log, timeout (first try, s), tries, backoff_max (s)
function M.new(opts)
  opts = opts or {}
  return setmetatable({
    protocol = opts.protocol or M.PROTOCOL,
    log = opts.log,
    timeout = opts.timeout or 2,
    tries = opts.tries or 4,
    backoff_max = opts.backoff_max or 16,
    seq = 0,
    id = os.getComputerID(),
    stats = { sent = 0, received = 0, dropped = 0, timeouts = 0 },
  }, Net)
end

-- side: optional (config net.modem_side); default: the first wireless modem.
function Net:open(side)
  if side ~= nil and peripheral.getType(side) ~= "modem" then return nil, "no modem on " .. tostring(side) end
  side = side or M.findModem()
  if not side then return nil, "no wireless modem" end
  if not rednet.isOpen(side) then rednet.open(side) end
  self.side = side
  return side
end

-- Unique across reboots without any persistence: the UTC clock moves on while
-- a computer reboots, and the counter separates ids within one millisecond.
function Net:newRid()
  self.seq = self.seq + 1
  return string.format("%d-%d-%d", self.id, os.epoch("utc"), self.seq)
end

-- Serialised size of a message, or nil if it cannot be serialised.
function M.size(msg)
  local ok, s = pcall(store.serialise, msg)
  if not ok then return nil end
  return #s
end

-- Is this a well-formed colony message from `sender`?
function M.valid(sender, msg)
  if type(msg) ~= "table" or msg.v ~= 1 or type(msg.t) ~= "string" or #msg.t > 32 then return false end
  if msg.from ~= sender then return false end
  if msg.rid ~= nil and (type(msg.rid) ~= "string" or #msg.rid > 64) then return false end
  local n = M.size(msg)
  return n ~= nil and n <= M.MAX_BYTES
end

-- Send one message (no reply expected). Fills v and from. Returns true or false, reason.
function Net:send(to, msg)
  msg.v = 1
  msg.from = self.id
  local n = M.size(msg)
  if not n then return false, "message cannot be serialised" end
  if n > M.MAX_BYTES then return false, "message too large (" .. n .. " bytes)" end
  self.stats.sent = self.stats.sent + 1
  return rednet.send(to, msg, self.protocol)
end

-- Next valid colony message within `timeout` seconds: sender, msg. nil on timeout.
function Net:receive(timeout)
  local deadline = os.clock() + (timeout or 0)
  while true do
    local left = deadline - os.clock()
    if left <= 0 then return nil end
    local sender, msg = rednet.receive(self.protocol, left)
    if not sender then return nil end
    if M.valid(sender, msg) then
      self.stats.received = self.stats.received + 1
      return sender, msg
    end
    self.stats.dropped = self.stats.dropped + 1
  end
end

-- Send `msg` to `to` and wait for the reply with the same rid. Retries with the
-- same rid; each try waits twice as long (capped). Returns reply or nil, "timeout".
-- opts: tries, timeout
function Net:request(to, msg, opts)
  opts = opts or {}
  msg.rid = msg.rid or self:newRid()
  local wait = opts.timeout or self.timeout
  local tries = opts.tries or self.tries
  for _ = 1, tries do
    local ok, err = self:send(to, msg)
    if not ok and err ~= nil then return nil, err end
    local deadline = os.clock() + wait
    while true do
      local left = deadline - os.clock()
      if left <= 0 then break end
      local sender, reply = self:receive(left)
      if not sender then break end
      if sender == to and reply.rid == msg.rid and reply.t ~= msg.t then return reply end
      -- anything else is stale (an old reply, a duplicate): ignore it
    end
    wait = math.min(wait * 2, self.backoff_max)
  end
  self.stats.timeouts = self.stats.timeouts + 1
  return nil, "timeout"
end

-- Reply to a request: same rid.
function Net:reply(to, req, msg)
  msg.rid = req.rid
  return self:send(to, msg)
end

-- ------------------------------------------------------------- outbox (worker)
-- A persisted, bounded FIFO of reports. Each entry keeps its rid so a retry
-- after a reboot is recognised by the coordinator's cache. When full, the
-- oldest progress report goes first, then the oldest audited ledger snapshot
-- (a newer one supersedes it), then the oldest entry of any kind.
local DROPPABLE = { progress = 1, ledger = 2 }

function Net:enqueue(list, msg, max)
  max = max or 32
  msg.rid = msg.rid or self:newRid()
  -- coalesce: a newer progress report for the same task replaces the older one;
  -- a newer audited snapshot of the same chest replaces the older one
  for i = #list, 1, -1 do
    local e = list[i]
    if e.t == msg.t and ((msg.t == "progress" and e.task == msg.task)
        or (msg.t == "ledger" and msg.audited and e.audited and e.chest_key == msg.chest_key)) then
      table.remove(list, i)
    end
  end
  while #list >= max do
    local victim
    for rank = 1, 2 do
      for i, e in ipairs(list) do
        if DROPPABLE[e.t] == rank and not (e.t == "ledger" and not e.audited) then victim = i; break end
      end
      if victim then break end
    end
    table.remove(list, victim or 1)
  end
  list[#list + 1] = msg
  return msg
end

-- Send queued reports in order, each as a request. Stops at the first one that
-- gets no reply. onAck(entry, reply) is called for each acknowledged entry, and
-- save() after each removal. Returns true when the queue is empty.
function Net:flush(to, list, save, opts, onAck)
  while #list > 0 do
    local e = list[1]
    local reply = self:request(to, e, opts)
    if not reply then return false end
    table.remove(list, 1)
    if onAck then onAck(e, reply) end
    save()
  end
  return true
end

-- ----------------------------------------------------- reply cache (coordinator)
-- cache[from] = list of { rid, reply } (newest last), at most `max` per sender.
function M.cacheGet(cache, from, rid)
  local l = cache[from] or cache[tostring(from)]
  if not l or not rid then return nil end
  for i = #l, 1, -1 do
    if l[i][1] == rid then return l[i][2] end
  end
  return nil
end

function M.cachePut(cache, from, rid, reply, max)
  if not rid then return end
  local k = tostring(from)
  local l = cache[k]
  if not l then l = {}; cache[k] = l end
  l[#l + 1] = { rid, reply }
  while #l > (max or 16) do table.remove(l, 1) end
end

return M
