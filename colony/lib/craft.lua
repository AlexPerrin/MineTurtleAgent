-- craft.lua: craft(item, n), backend-neutral. Gets n of an item into this turtle's
-- inventory, routed in this order:
--   1. stock:     the ME has enough -> export it (policy permitting)
--   2. autocraft: the ME has a pattern -> craftItem, wait, export
--   3. book:      a turtle recipe (3x3 grid) -> get the ingredients the same way
--                 (recursively), arrange them, turtle.craft
--
-- A job is planned once into a list of steps (persisted inside the job table, which
-- the caller saves through opts.save):
--   {op = "fetch", item, n}            -- stock or autocraft, decided while running
--   {op = "grid", item, n, recipe}     -- turtle crafting, recipe = {grid = {9}, n = out}
-- Progress is never counted from what a call returned but from what the inventory
-- holds (turtle + buffer chest), measured against a base taken before the step's
-- first action. So a crash at any point resumes without double-taking or losing count.
--
-- Turtle crafting needs every non-grid slot empty (CC rule), so items that are not
-- part of the current recipe are parked in a buffer chest (opts.buffer) and taken
-- back afterwards.
local M = {}

M.GRID = { 1, 2, 3, 5, 6, 7, 9, 10, 11 } -- grid position (row-major) -> turtle slot
local IS_GRID = {}
for _, i in ipairs(M.GRID) do IS_GRID[i] = true end
M.FREE = { 4, 8, 12, 13, 14, 15, 16 }    -- the non-grid slots

local BUF = {
  front = { drop = "drop", suck = "suck", side = "front" },
  up = { drop = "dropUp", suck = "suckUp", side = "top" },
  down = { drop = "dropDown", suck = "suckDown", side = "bottom" },
}

-- The withdrawal policy hook. User decision 2026-11-21: unlimited (log only).
-- Return false, reason to refuse a withdrawal.
function M.policy(item, n, why) return true end

local Crafter = {}
Crafter.__index = Crafter

-- opts: me (mebridge adapter or nil), book (item -> {grid = {9 names|false}, n = out}),
--   buffer ("front"|"up"|"down"|nil), save (fn), report (fn(entry): ledger),
--   log, policy (fn), timeout_s (per step, default 900), poll_s (default 3),
--   attempts (ME craft attempts per step, default 2)
function M.new(opts)
  local self = setmetatable({}, Crafter)
  self.me = opts.me
  self.book = opts.book or {}
  self.buf = opts.buffer and BUF[opts.buffer]
  if opts.buffer and not self.buf then error("craft: bad buffer side " .. tostring(opts.buffer), 0) end
  self.save = opts.save or function() end
  self.report = opts.report or function() end
  self.log = opts.log
  self.policy = opts.policy or M.policy
  self.timeout_ms = (opts.timeout_s or 900) * 1000
  self.poll_s = opts.poll_s or 3
  self.attempts = opts.attempts or 2
  return self
end

local function now() return os.epoch("utc") end

function Crafter:info(msg) if self.log then self.log:info(msg) end end

-- ------------------------------------------------------------------ inventory
function Crafter:bufferList()
  if not self.buf then return {} end
  local ok, p = pcall(peripheral.wrap, self.buf.side)
  if not ok or not p or not p.list then return nil, "buffer chest not found (" .. self.buf.side .. ")" end
  local ok2, l = pcall(p.list)
  if not ok2 or type(l) ~= "table" then return nil, "buffer chest unreadable" end
  return l
end

-- how many of `name` this turtle holds, buffer chest included
function Crafter:have(name)
  local n = 0
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then n = n + d.count end
  end
  local l, err = self:bufferList()
  if not l then return nil, err end
  for _, s in pairs(l) do if s.name == name then n = n + s.count end end
  return n
end

-- take everything back from the buffer chest; true | false, reason
function Crafter:unpark()
  if not self.buf then return true end
  for _ = 1, 64 do
    local l, err = self:bufferList()
    if not l then return false, err end
    if next(l) == nil then return true end
    turtle.select(1)
    if not turtle[self.buf.suck]() then return false, "fabricator inventory full (cannot empty the buffer chest)" end
  end
  return false, "buffer chest did not empty"
end

local function slotName(i)
  local d = turtle.getItemDetail(i)
  return d and d.name, d and d.count or 0
end

-- drop `count` (nil = all) from slot i into the buffer chest
function Crafter:park(i, count)
  if not self.buf then return false, "no buffer chest configured for turtle crafting" end
  turtle.select(i)
  if not turtle[self.buf.drop](count) then return false, "buffer chest full" end
  return true
end

-- ingredient counts of one craft: name -> count
local function perCraft(grid)
  local c = {}
  for g = 1, 9 do
    local n = grid[g]
    if n then c[n] = (c[n] or 0) + 1 end
  end
  return c
end

-- the most crafts (<= want, <= 64) whose ingredients fit the 7 free slots as stacks
local function fitCrafts(per, want)
  local k = math.min(want, 64)
  while k > 1 do
    local stacks = 0
    for _, c in pairs(per) do stacks = stacks + math.ceil(c * k / 64) end
    if stacks <= #M.FREE then break end
    k = k - 1
  end
  return k
end

-- Lay out exactly k crafts of `grid` in the grid slots; everything else goes to
-- the buffer. Idempotent: starts by taking everything back.
function Crafter:arrange(grid, k)
  local ok, err = self:unpark()
  if not ok then return false, err end
  local per = perCraft(grid)
  -- 1. park whatever is not an ingredient, and any surplus of an ingredient
  local keep = {}
  for name, c in pairs(per) do keep[name] = c * k end
  for i = 1, 16 do
    local name, cnt = slotName(i)
    if name then
      local want = keep[name] or 0
      if cnt > want then
        ok, err = self:park(i, cnt - want)
        if not ok then return false, err end
        cnt = want
      end
      if keep[name] then keep[name] = keep[name] - cnt end
    end
  end
  for name, missing in pairs(keep) do
    if missing > 0 then return false, string.format("missing %d x %s for turtle crafting", missing, name) end
  end
  -- 2. compact the free slots (later into earlier, same item)
  for a = 1, #M.FREE do
    for b = a + 1, #M.FREE do
      local na = slotName(M.FREE[a])
      local nb = slotName(M.FREE[b])
      if nb and (na == nil or na == nb) then
        turtle.select(M.FREE[b]); turtle.transferTo(M.FREE[a])
      end
    end
  end
  -- 3. empty the grid into the free slots (same item first, then empty slots)
  for _, i in ipairs(M.GRID) do
    local name = slotName(i)
    if name then
      turtle.select(i)
      for pass = 1, 2 do
        for _, j in ipairs(M.FREE) do
          local nj = slotName(j)
          if turtle.getItemCount(i) > 0 and ((pass == 1 and nj == name) or (pass == 2 and nj == nil)) then
            turtle.transferTo(j)
          end
        end
      end
      if turtle.getItemCount(i) > 0 then return false, "no room to arrange the grid" end
    end
  end
  -- 4. fill each grid position with k of its item
  for g, i in ipairs(M.GRID) do
    local name = grid[g]
    if name then
      for _, j in ipairs(M.FREE) do
        local need = k - turtle.getItemCount(i)
        if need <= 0 then break end
        if slotName(j) == name then
          turtle.select(j); turtle.transferTo(i, need)
        end
      end
      if turtle.getItemCount(i) ~= k then return false, "could not place " .. name .. " in the grid" end
    end
  end
  -- 5. the free slots must now be empty
  for _, j in ipairs(M.FREE) do
    if turtle.getItemCount(j) > 0 then
      ok, err = self:park(j)
      if not ok then return false, err end
    end
  end
  return true
end

-- ------------------------------------------------------------------- planning
-- returns a list of steps, or nil, reason, transient
function Crafter:plan(item, need, steps, depth)
  steps = steps or {}
  depth = depth or 0
  if depth > 8 then return nil, "recipe tree too deep at " .. item end
  local s, craftable = 0, false
  if self.me then
    local err
    s, craftable = self.me:stock(item)
    if not s then return nil, "ME: " .. tostring(craftable), true end
  end
  if self.me and (s >= need or craftable) then
    steps[#steps + 1] = { op = "fetch", item = item, n = need }
    return steps
  end
  local r = self.book[item]
  if r then
    local crafts = math.ceil(need / r.n)
    local per = perCraft(r.grid)
    local names = {}
    for name in pairs(per) do names[#names + 1] = name end
    table.sort(names)
    for _, name in ipairs(names) do
      local ok, err, transient = self:plan(name, per[name] * crafts, steps, depth + 1)
      if not ok then return nil, err, transient end
    end
    local grid = {}
    for g = 1, 9 do grid[g] = r.grid[g] or false end
    steps[#steps + 1] = { op = "grid", item = item, n = crafts * r.n, recipe = { grid = grid, n = r.n } }
    return steps
  end
  if self.me then
    return nil, string.format("no route to %d x %s: the ME has %d, no ME pattern and no turtle recipe", need, item, s)
  end
  return nil, string.format("no route to %d x %s: no ME bridge and no turtle recipe", need, item)
end

-- -------------------------------------------------------------------- steps
-- Each returns true (done), false + reason (failed for good), or nil + reason
-- (not yet: wait and call again; "progress" = call again at once).

function Crafter:fetch(st, job)
  local h, err = self:have(st.item)
  if not h then return nil, err end
  if not st.base then
    local ok, why = self.policy(st.item, st.n, job.why)
    if not ok then return false, "policy refused " .. st.item .. ": " .. tostring(why) end
    st.base = h
    st.route = st.route or "stock"
    self.save()
  end
  local got = h - st.base
  if got >= st.n then return true end
  local need = st.n - got
  local s, craftable = self.me:stock(st.item)
  if not s then return nil, "ME: " .. tostring(craftable) end
  if s >= need or (s > 0 and not craftable) then
    local moved, e2 = self.me:export(st.item, math.min(s, need))
    if not moved then return nil, "ME export: " .. tostring(e2) end
    if moved == 0 then return nil, "ME export moved nothing (fabricator full?)" end
    return nil, "progress"
  end
  if not craftable then
    return false, string.format("the ME has %d x %s (need %d more) and no pattern", s, st.item, need)
  end
  local busy, e3 = self.me:crafting(st.item)
  if busy == nil then return nil, "ME: " .. tostring(e3) end
  if busy then return nil, "waiting for the ME to craft " .. st.item end
  if (st.crafts or 0) >= self.attempts then
    return false, string.format("ME autocraft of %s did not deliver after %d tries (ME has %d, need %d)",
      st.item, st.crafts, s, need)
  end
  st.crafts = (st.crafts or 0) + 1
  st.route = "autocraft"
  self.save() -- count the attempt before asking, so a crash never orders twice per count
  local ok, e4 = self.me:craft(st.item, need - s)
  if not ok then
    if e4 == "NOT_CRAFTABLE" then return false, "ME says " .. st.item .. " is not craftable" end
    return nil, "ME craft: " .. tostring(e4)
  end
  self:info(string.format("ME autocraft %d x %s for job %s", need - s, st.item, tostring(job.id)))
  return nil, "ME craft started"
end

function Crafter:grid(st)
  local h, err = self:have(st.item)
  if not h then return nil, err end
  if not st.base then st.base = h; self.save() end
  local r = st.recipe
  local per = perCraft(r.grid)
  for _ = 1, 64 do
    h, err = self:have(st.item)
    if not h then return nil, err end
    local got = h - st.base
    if got >= st.n then return true end
    local k = fitCrafts(per, math.ceil((st.n - got) / r.n))
    local ok, e2 = self:arrange(r.grid, k)
    if not ok then return false, e2 end
    turtle.select(16)
    local cok, e3 = turtle.craft(k)
    if not cok then return false, "turtle.craft " .. st.item .. ": " .. tostring(e3) end
    ok, e2 = self:unpark()
    if not ok then return false, e2 end
  end
  return false, "turtle crafting of " .. st.item .. " made no progress"
end

-- ---------------------------------------------------------------------- run
-- job: {id, item, n, why} (+ fields added here). Returns "done" | "failed", reason
-- | "wait", reason (planning hit a transient error: call again later).
function Crafter:run(job)
  if job.status == "done" or job.status == "failed" then return job.status, job.reason end
  if not job.base then
    local h, err = self:have(job.item)
    if not h then return "wait", err end
    job.base = h
    job.status = "run"
    self.save()
  end
  if not job.plan then
    local steps, err, transient = self:plan(job.item, job.n)
    if not steps then
      if transient then return "wait", err end
      return self:fail(job, err)
    end
    job.plan, job.step = steps, 1
    self.save()
    self:info(string.format("job %s: %d x %s, %d steps", tostring(job.id), job.n, job.item, #steps))
  end
  while job.plan[job.step] do
    local st = job.plan[job.step]
    if not st.deadline then st.deadline = now() + self.timeout_ms; self.save() end
    local res, why
    if st.op == "fetch" then res, why = self:fetch(st, job) else res, why = self:grid(st) end
    if res == true then
      if st.op == "fetch" then
        local h = self:have(st.item) or (st.base + st.n)
        self.report({ dir = "out", item = st.item, n = h - st.base, route = st.route, job = job.id, why = job.why })
      end
      job.step = job.step + 1
      self.save() -- ledger entry and step advance in one save
    elseif res == false then
      return self:fail(job, why)
    else
      if now() > st.deadline then return self:fail(job, "timed out: " .. tostring(why)) end
      if why ~= "progress" then os.sleep(self.poll_s) end
    end
  end
  local ok, err = self:unpark()
  if not ok then return self:fail(job, err) end
  local h = self:have(job.item) or job.base
  job.got = h - job.base
  job.status = "done"
  self.save()
  return "done"
end

function Crafter:fail(job, why)
  job.status, job.reason = "failed", why
  self.save()
  return "failed", why
end

return M
