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
--   {op = "smelt", item, input, n, fuel} -- the furnace route (colony/lib/furnace.lua)
--   {op = "mek", machine, item, n, input, ...} -- M5: a Mekanism machine (colony/lib/mek.lua)
-- An item may have several book routes (M5): grid, smelt or mek, tried in order; a grid
-- recipe may have tool cells (an ore hammer: not consumed, wears out).
-- Planning uses what the turtle and its buffer chest already hold first (never the job's
-- own item), then the ME (unless job.no_me), then the book. A book cell or smelt input may
-- be a list of alternatives (a tag): the planner picks one it can get.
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
--   attempts (ME craft attempts per step, default 2), furnace (colony/lib/furnace
--   station or nil), cook_s (seconds per smelted item, default 10)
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
  self.furnace = opts.furnace
  self.birth = opts.birth -- fn(st, job): the birth step (colony/lib/birth.lua), fabricator only
  self.cook_s = opts.cook_s or 10
  self.column = opts.column -- colony/lib/column station (M4: grid build, deliveries) or nil
  self.grid_cfg = opts.grid -- the fabricator's grid config (M4) or nil (not self.grid: that is a method)
  self.colony = opts.colony -- M4d: the colony grid as a source (column.colonySource) or nil
  self.grid_built = opts.grid_built -- fn -> true once the colony grid exists
  self.has_machine = opts.has_machine -- M5: fn(key) -> true once that machine is built
  self.machines = opts.machines -- M5: the fabricator's machines config (cells) or nil
  return self
end

local function now() return os.epoch("utc") end

-- M6a: machine waits in GAME time (os.clock counts ticks). A wait is pending only while
-- set_clk <= os.clock() < next_clk: after a reboot the clock restarts, so the next round is
-- due at once (rounds measure the machine, so an early round is harmless). Deadlines stay
-- on the utc clock (they must survive reboots). Before M6 the waits were utc too, which made
-- every wait 5x too long in game time on the dev server at tick rate 100.
function M.waitFor(st, secs)
  st.set_clk, st.next_clk = os.clock(), os.clock() + secs
  st.next_at = nil
end
function M.waiting(st)
  local c = os.clock()
  return st.next_clk ~= nil and st.set_clk ~= nil and c >= st.set_clk and c < st.next_clk
end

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

-- ingredient counts of one craft: name -> count. Tool cells (tools[g]: an ore hammer,
-- M5) are not consumed: they are counted apart, one item per cell whatever the crafts.
local function perCraft(grid, tools)
  local c, t = {}, {}
  for g = 1, 9 do
    local n = grid[g]
    if n then
      if tools and tools[g] then t[n] = (t[n] or 0) + 1 else c[n] = (c[n] or 0) + 1 end
    end
  end
  return c, t
end

-- the most crafts (<= want, <= 64) whose ingredients fit the 7 free slots as stacks
local function fitCrafts(per, want, tper)
  local k = math.min(want, 64)
  while k > 1 do
    local stacks = 0
    for _, c in pairs(tper or {}) do stacks = stacks + c end
    for _, c in pairs(per) do stacks = stacks + math.ceil(c * k / 64) end
    if stacks <= #M.FREE then break end
    k = k - 1
  end
  return k
end

-- Lay out exactly k crafts of `grid` in the grid slots; everything else goes to
-- the buffer. Idempotent: starts by taking everything back.
-- Take everything back, then park all but `keep` (name -> count). Returns true, or
-- false, reason; missing = name -> count still lacking (not an error here).
function Crafter:keepOnly(keep)
  local ok, err = self:unpark()
  if not ok then return false, err end
  local left = {}
  for name, c in pairs(keep) do left[name] = c end
  for i = 1, 16 do
    local name, cnt = slotName(i)
    if name then
      local want = left[name] or 0
      if cnt > want then
        ok, err = self:park(i, cnt - want)
        if not ok then return false, err end
        cnt = want
      end
      if left[name] then left[name] = left[name] - cnt end
    end
  end
  local missing = {}
  for name, c in pairs(left) do if c > 0 then missing[name] = c end end
  return true, nil, missing
end

function Crafter:arrange(grid, k, tools)
  local per, tper = perCraft(grid, tools)
  -- 1. park whatever is not an ingredient, and any surplus of an ingredient
  local keep = {}
  for name, c in pairs(per) do keep[name] = c * k end
  for name, c in pairs(tper) do keep[name] = (keep[name] or 0) + c end
  local ok, err, missing = self:keepOnly(keep)
  if not ok then return false, err end
  for name, c in pairs(missing) do
    return false, string.format("missing %d x %s for turtle crafting", c, name)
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
  -- 4. fill each grid position with k of its item (a tool cell: exactly one)
  for g, i in ipairs(M.GRID) do
    local name = grid[g]
    if name then
      local want = (tools and tools[g]) and 1 or k
      for _, j in ipairs(M.FREE) do
        local need = want - turtle.getItemCount(i)
        if need <= 0 then break end
        if slotName(j) == name then
          turtle.select(j); turtle.transferTo(i, need)
        end
      end
      if turtle.getItemCount(i) ~= want then return false, "could not place " .. name .. " in the grid" end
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
local function alts(v) if type(v) == "table" then return v end return { v } end
local function altKey(v) return table.concat(alts(v), ",") end

-- what the turtle and the buffer chest hold: name -> count, or nil, reason
function Crafter:inventory()
  local a = {}
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d then a[d.name] = (a[d.name] or 0) + d.count end
  end
  local l, err = self:bufferList()
  if not l then return nil, err end
  for _, x in pairs(l) do a[x.name] = (a[x.name] or 0) + x.count end
  return a
end

-- M4d: the colony grid's stock for planning (one trip), or nil (no grid, or unreachable)
function Crafter:colonySnap()
  if not (self.colony and self.grid_built and self.grid_built()) then return nil end
  local ok, err = self.colony:refresh()
  if not ok then
    self:info("colony grid not used for planning: " .. tostring(err))
    return nil
  end
  return self.colony
end

-- Plan `need` of `item`. opts: no_me. Returns steps, or nil, reason, transient.
function Crafter:plan(item, need, opts)
  opts = opts or {}
  local avail, err = self:inventory()
  if not avail then return nil, err, true end
  local ctx = { steps = {}, avail = avail, me = (not opts.no_me) and self.me or nil, calls = 0,
    no_own_me = opts.no_own_me }
  ctx.colony = self:colonySnap()
  if ctx.me then
    local on, why = ctx.me:online()
    if not on then return nil, "ME offline: " .. tostring(why), true end
  end
  local ok, e2, transient = self:planItem(ctx, item, need, 0)
  if ctx.colony then ctx.colony.snap = nil end
  if not ok then return nil, e2, transient end
  return ctx.steps
end

-- Plan several parts ({ {item, n}, ... }), each from what is on hand first (unlike a
-- job's own item). Returns steps, or nil, reason, transient.
function Crafter:planParts(parts, opts)
  opts = opts or {}
  local avail, err = self:inventory()
  if not avail then return nil, err, true end
  local ctx = { steps = {}, avail = avail, me = (not opts.no_me) and self.me or nil }
  ctx.colony = self:colonySnap()
  if ctx.me then
    local on, why = ctx.me:online()
    if not on then return nil, "ME offline: " .. tostring(why), true end
  end
  for _, p in ipairs(parts) do
    local ok, e2, transient = self:planItem(ctx, p[1], p[2], 1)
    if not ok then
      if ctx.colony then ctx.colony.snap = nil end
      return nil, e2, transient
    end
  end
  if ctx.colony then ctx.colony.snap = nil end
  return ctx.steps
end

local function copy(t) local r = {}; for k, v in pairs(t) do r[k] = v end; return r end

-- a book entry is one recipe or (M5) a list of routes tried in order
local function routes(r)
  if not r then return {} end
  if r.grid or r.smelt or r.mek then return { r } end
  return r
end

-- planning state that a failed route must give back (steps, what is on hand, colony stock taken)
local function snapshot(ctx)
  return { n = #ctx.steps, avail = copy(ctx.avail), taken = ctx.colony_taken and copy(ctx.colony_taken) }
end
local function restore(ctx, snap)
  for k = #ctx.steps, snap.n + 1, -1 do ctx.steps[k] = nil end
  ctx.avail = snap.avail
  ctx.colony_taken = snap.taken
end

-- try each alternative (most on hand first); returns the chosen name or nil, reason, transient
function Crafter:planAlts(ctx, list, count, depth)
  list = alts(list)
  local order = {}
  for i, name in ipairs(list) do order[i] = { name = name, i = i, a = ctx.avail[name] or 0 } end
  table.sort(order, function(x, y) if x.a ~= y.a then return x.a > y.a end return x.i < y.i end)
  local first
  for _, o in ipairs(order) do
    local snap = snapshot(ctx)
    local ok, err, transient = self:planItem(ctx, o.name, count, depth)
    if ok then return o.name end
    if transient then return nil, err, true end
    restore(ctx, snap)
    first = first or err
    if #list == 1 then break end
  end
  if #list > 1 then
    return nil, string.format("none of %s (%s): %s", list[1], #list .. " alternatives", tostring(first))
  end
  return nil, first
end

function Crafter:planItem(ctx, item, need, depth)
  if depth > 10 then return nil, "recipe tree too deep at " .. item end
  if depth > 0 then -- use what is on hand (never for the job's own item)
    local a = ctx.avail[item] or 0
    local use = math.min(a, need)
    ctx.avail[item] = a - use
    need = need - use
  end
  if need <= 0 then return true end
  -- M4d: the colony's own stock first (mined materials); never the job's own item (a
  -- request puts its item INTO the colony grid)
  if ctx.colony and depth > 0 then
    local c = ctx.colony:stock(item) or 0
    local taken = ctx.colony_taken or {}
    ctx.colony_taken = taken
    if c - (taken[item] or 0) >= need then
      taken[item] = (taken[item] or 0) + need
      ctx.steps[#ctx.steps + 1] = { op = "fetch", item = item, n = need, src = "colony" }
      return true
    end
  end
  local s, craftable = 0, false
  -- M5: a top-up (standing order) makes its own item; only its ingredients may come from the user's ME
  if ctx.me and not (depth == 0 and ctx.no_own_me) then
    s, craftable = ctx.me:stock(item)
    if not s then return nil, "ME: " .. tostring(craftable), true end
    if s >= need or craftable then
      ctx.steps[#ctx.steps + 1] = { op = "fetch", item = item, n = need }
      return true
    end
  end
  -- the book: every route of the item in order (M5: an item may have several), each
  -- planned on a snapshot that is rolled back if the route fails
  local rs = routes(self.book[item])
  ctx.stack = ctx.stack or {}
  if #rs > 0 and ctx.stack[item] then return nil, "recipe loop at " .. item end
  local errs = {}
  for _, r in ipairs(rs) do
    local snap = snapshot(ctx)
    ctx.stack[item] = true
    local ok, err, transient = self:planRoute(ctx, item, need, depth, r)
    ctx.stack[item] = nil
    if ok then return true end
    if transient then return nil, err, true end
    restore(ctx, snap)
    errs[#errs + 1] = tostring(err)
  end
  if #errs == 1 then return nil, errs[1] end
  if #errs > 1 then -- every route failed: say why for each (shortened)
    for i, e in ipairs(errs) do
      local kind = rs[i].grid and "grid" or rs[i].smelt and "smelt" or rs[i].mek or "?"
      errs[i] = kind .. ": " .. (#e > 160 and (e:sub(1, 157) .. "...") or e)
    end
    return nil, string.format("%s, every route failed [%s]", item, table.concat(errs, " | "))
  end
  if ctx.me then
    return nil, string.format("no route to %d x %s: the ME has %d, no ME pattern and no turtle recipe", need, item, s)
  end
  return nil, string.format("no route to %d x %s: not on hand and no turtle recipe", need, item)
end

-- several items that may stand in for each other, each with its own count:
-- list = { {name, count}, ... }; most on hand first. Returns the chosen entry or nil, reason, transient.
function Crafter:planAltsN(ctx, list, depth)
  local order = {}
  for i, e in ipairs(list) do order[i] = { e = e, i = i, a = ctx.avail[e[1]] or 0 } end
  table.sort(order, function(x, y) if x.a ~= y.a then return x.a > y.a end return x.i < y.i end)
  local first
  for _, o in ipairs(order) do
    local snap = snapshot(ctx)
    local ok, err, transient = self:planItem(ctx, o.e[1], o.e[2], depth)
    if ok then return o.e end
    if transient then return nil, err, true end
    restore(ctx, snap)
    first = first or err
  end
  return nil, first
end

function Crafter:planRoute(ctx, item, need, depth, r)
  if r.grid then
    local crafts = math.ceil(need / r.n)
    local tools = r.tools or {}
    -- group the cells by alternative list, resolve each group once
    local groups, keys = {}, {}
    for g = 1, 9 do
      local c = r.grid[g]
      if c then
        local k = altKey(c) .. (tools[g] and "#tool" or "")
        if not groups[k] then groups[k] = { list = c, n = 0, uses = tools[g] }; keys[#keys + 1] = k end
        groups[k].n = groups[k].n + 1
      end
    end
    table.sort(keys)
    local chosen = {}
    for _, k in ipairs(keys) do
      local gr = groups[k]
      -- a tool wears out after `uses` crafts: one, plus one per full `uses`; the last one
      -- survives the step and is on hand again for later steps
      local n = gr.uses and gr.n * (math.floor(crafts / gr.uses) + 1) or gr.n * crafts
      local name, err, transient = self:planAlts(ctx, gr.list, n, depth + 1)
      if not name then return nil, err, transient end
      if gr.uses then ctx.avail[name] = (ctx.avail[name] or 0) + gr.n end
      chosen[k] = name
    end
    local grid = {}
    for g = 1, 9 do grid[g] = r.grid[g] and chosen[altKey(r.grid[g]) .. (tools[g] and "#tool" or "")] or false end
    ctx.steps[#ctx.steps + 1] = { op = "grid", item = item, n = crafts * r.n,
      recipe = { grid = grid, n = r.n, tools = r.tools } }
    ctx.avail[item] = (ctx.avail[item] or 0) + crafts * r.n - need -- the surplus is on hand later
    return true
  end
  if r.smelt then
    local input, err, transient = self:planAlts(ctx, r.smelt, need, depth + 1)
    if not input then return nil, err, transient end
    -- furnace fuel (8 items per coal) + 1 for the fabricator's own moves
    local fuel, e2, t2 = self:planAlts(ctx, r.fuel or { "minecraft:coal", "minecraft:charcoal" },
      math.ceil(need / 8) + 1, depth + 1)
    if not fuel then return nil, e2, t2 end
    ctx.steps[#ctx.steps + 1] = { op = "smelt", item = item, input = input, n = need, fuel = fuel }
    return true
  end
  if r.mek then -- M5: a Mekanism machine in the machine column
    if not (self.has_machine and self.has_machine(r.mek)) then
      return nil, string.format("no %s built yet (for %s)", r.mek, item)
    end
    local crafts = math.ceil(need / r.n)
    local input, err, transient = self:planAlts(ctx, r.input, crafts * r.n_in, depth + 1)
    if not input then return nil, err, transient end
    local st = { op = "mek", machine = r.mek, item = item, n = crafts * r.n, input = input, n_in = r.n_in,
      n_out = r.n }
    if r.chem then
      local list = {}
      for i, e in ipairs(r.infuse) do list[i] = { e[1], math.ceil(crafts * r.amount / e[2]), e[2] } end
      local e, e2, t2 = self:planAltsN(ctx, list, depth + 1)
      if not e then return nil, e2, t2 end
      st.chem, st.amount, st.infuse, st.per = r.chem, r.amount, e[1], e[3]
    end
    -- generator fuel: one operation is 4000 FE, one coal 61,440 FE in the diamond generator
    local pw, e3, t3 = self:planAlts(ctx, require("colony.lib.mek").POWER, math.ceil(crafts / 12) + 1, depth + 1)
    if not pw then return nil, e3, t3 end
    st.power = pw
    ctx.steps[#ctx.steps + 1] = st
    ctx.avail[item] = (ctx.avail[item] or 0) + crafts * r.n - need
    return true
  end
  return nil, "unknown recipe kind for " .. item
end

-- -------------------------------------------------------------------- steps
-- Each returns true (done), false + reason (failed for good), or nil + reason
-- (not yet: wait and call again; "progress" = call again at once).

function Crafter:fetchColony(st)
  local h, err = self:have(st.item)
  if not h then return nil, err end
  if not st.base then st.base = h; st.route = "colony"; self.save() end
  local got = h - st.base
  if got >= st.n then return true end
  local moved, e2 = self.colony:export(st.item, st.n - got)
  if moved == nil then return nil, "colony grid: " .. tostring(e2) end
  if moved == 0 then
    return false, string.format("the colony grid has no more %s (got %d of %d)", st.item, got, st.n)
  end
  return nil, "progress"
end

function Crafter:fetch(st, job)
  if st.src == "colony" then
    if not self.colony then return false, "no colony grid source on this fabricator" end
    return self:fetchColony(st)
  end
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
  local per, tper = perCraft(r.grid, r.tools)
  for _ = 1, 64 do
    h, err = self:have(st.item)
    if not h then return nil, err end
    local got = h - st.base
    if got >= st.n then return true end
    local k = fitCrafts(per, math.ceil((st.n - got) / r.n), tper)
    local ok, e2 = self:arrange(r.grid, k, r.tools)
    if not ok then return false, e2 end
    turtle.select(16)
    local cok, e3 = turtle.craft(k)
    if not cok then return false, "turtle.craft " .. st.item .. ": " .. tostring(e3) end
    ok, e2 = self:unpark()
    if not ok then return false, e2 end
  end
  return false, "turtle crafting of " .. st.item .. " made no progress"
end

-- The furnace route: rounds of collect / fuel / load (colony/lib/furnace.lua),
-- waiting in between. Everything is measured, nothing is remembered but the base,
-- the time of the next round and an idle count.
function Crafter:smelt(st)
  local fs = self.furnace
  if not fs then return false, "no furnace route configured for smelting " .. st.item end
  local ok, err = fs:home() -- after a crash on the route
  if not ok then return nil, err end
  local h, e1 = self:have(st.item)
  if not h then return nil, e1 end
  if not st.base then st.base = h; self.save() end
  local target = st.base + st.n
  if h >= target then return true end
  if M.waiting(st) then return nil, "smelting " .. st.item end
  local hin, e2 = self:have(st.input)
  if not hin then return nil, e2 end
  local hf = self:have(st.fuel) or 0
  local carry = math.min(hin, target - h, 64)
  ok, err = self:keepOnly({ [st.input] = carry, [st.fuel] = math.min(hf, math.ceil(carry / 8) + 2) })
  if not ok then return nil, err end
  local f = turtle.getFuelLevel()
  if f ~= "unlimited" and f < 20 then
    for i = 1, 16 do
      local d = turtle.getItemDetail(i)
      if d and d.name == st.fuel then turtle.select(i); turtle.refuel(1); break end
    end
    turtle.select(1)
    f = turtle.getFuelLevel()
    if f < 12 then return nil, "the fabricator needs fuel (" .. st.fuel .. ") for the furnace route" end
  end
  local r, why = fs:round({ input = st.input, out = st.item, fuel = st.fuel, have = h, target = target })
  if not r then return nil, why end
  if r.got >= target then return true end
  if r.foreign then return false, "the furnace input slot holds " .. r.foreign end
  if r.err then return nil, "loading the furnace: " .. tostring(r.err) end
  if r.collected == 0 and r.drop == 0 then
    if r.in_n == 0 and carry == 0 then
      return false, string.format("missing %d x %s to smelt %s", target - r.got, st.input, st.item)
    end
    st.idle = (st.idle or 0) + 1
    if st.idle >= 4 then return false, "the furnace is not smelting " .. st.input .. " (no fuel?)" end
  else
    st.idle = 0
  end
  M.waitFor(st, (r.in_n + r.drop) * (r.cook_s or self.cook_s) + 2)
  self.save()
  return nil, "smelting " .. st.item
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
    local steps, err, transient
    if job.kind == "birth" then
      steps, err, transient = self:planParts(require("colony.lib.birth").parts(), { no_me = job.no_me })
      if steps then steps[#steps + 1] = { op = "birth", item = job.item, n = 1, site = job.site } end
    elseif job.kind == "build_grid" then
      if not (self.column and self.grid_cfg) then return self:fail(job, "this fabricator has no grid config (fabricator.grid)") end
      steps, err, transient = self:planParts(require("colony.lib.column").parts(self.grid_cfg), { no_me = job.no_me })
      if steps then steps[#steps + 1] = { op = "build", item = job.item, n = 1, grid = self.grid_cfg } end
    elseif job.kind == "build_machines" then
      if not self.column then return self:fail(job, "this fabricator has no grid config (fabricator.grid)") end
      local mek = require("colony.lib.mek")
      local stage = job.stage or 1
      if not mek.STAGES[stage] then return self:fail(job, "no machine build stage " .. tostring(stage)) end
      steps, err, transient = self:planParts(mek.parts(self.machines, stage), { no_me = job.no_me })
      if steps then steps[#steps + 1] = { op = "build_machines", item = job.item, n = 1, stage = stage, machines = self.machines } end
    elseif job.kind == "request" then
      if not self.column then return self:fail(job, "this fabricator has no grid config (fabricator.grid)") end
      local n = job.n
      if job.topup then -- M5 standing order: bring the colony grid's stock up to job.n
        if not job.topup_n then
          local snap = self:colonySnap()
          if not snap then return "wait", "colony grid stock unknown (top-up)" end
          local have = snap:stock(job.item) or 0
          snap.snap = nil
          job.topup_n = math.max(0, job.n - have)
          self.save()
        end
        n = job.topup_n
      end
      if n == 0 then
        steps = { { op = "deliver", item = job.item, n = 0 } }
      else
        steps, err, transient = self:plan(job.item, n, { no_me = job.no_me, no_own_me = job.topup })
        if steps then steps[#steps + 1] = { op = "deliver", item = job.item, n = n } end
      end
    else
      steps, err, transient = self:plan(job.item, job.n, { no_me = job.no_me })
    end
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
    if not st.deadline then
      local extra = st.op == "smelt" and st.n * self.cook_s * 2000 or 0
      if st.op == "mek" then extra = math.ceil(st.n / st.n_out) * 25000 end
      st.deadline = now() + self.timeout_ms + extra
      self.save()
    end
    st.t0 = st.t0 or os.clock() -- M6 timing (game seconds; a reboot restarts the clock, so it is a hint only)
    local c0 = os.clock()
    local res, why
    if st.op == "fetch" then res, why = self:fetch(st, job)
    elseif st.op == "smelt" then res, why = self:smelt(st)
    elseif st.op == "birth" then
      if self.birth then res, why = self.birth(st, job) else res, why = false, "this crafter cannot give birth" end
    elseif st.op == "build" then
      res, why = require("colony.lib.column").buildStep(st, self, self.column)
    elseif st.op == "deliver" then
      if st.n == 0 then res = true; st.delivered = 0
      else res, why = require("colony.lib.column").deliverStep(st, self, self.column) end
    elseif st.op == "mek" then
      res, why = require("colony.lib.mek").step(st, self, self.column, self.machines)
    elseif st.op == "build_machines" then
      res, why = require("colony.lib.mek").buildStep(st, self, self.column)
    else res, why = self:grid(st) end
    st.work = (st.work or 0) + (os.clock() - c0)
    if res == true then
      local total = os.clock() - st.t0
      self:info(string.format("step %d/%d %s %d x %s: %.0f s (work %.0f, wait %.0f)", job.step, #job.plan,
        st.op == "fetch" and ("fetch:" .. tostring(st.src or st.route or "me")) or st.op, st.n or 0,
        tostring(st.item), total, st.work, math.max(0, total - st.work)))
      if st.op == "fetch" and st.src ~= "colony" then -- the ledger is for the user's ME only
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
  if job.kind == "birth" then job.got = job.newborn and 1 or 0 end
  if job.kind == "build_grid" or job.kind == "build_machines" then job.got = 1 end
  if job.kind == "request" then job.got = job.plan[#job.plan].delivered or 0 end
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
