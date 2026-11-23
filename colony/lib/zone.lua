-- zone.lua: the M3d mining zone and hub geometry, and routes through them.
-- Pure functions (no turtle, no network): used by the coordinator (to plan routes),
-- the miner (to check its gate) and the tests.
--
-- zcfg = {
--   box = {x1,y1,z1,x2,y2,z2},     the approved zone (cut into boxes of `size`)
--   size = {x, y, z},              box size; zone sides must be multiples of it
--   lane = {y, z, x1, x2},         hub lane: a straight line along x
--   lift = {x, z},                 from the lane straight up to the zone floor
--   docks = { {x,y,z}, ... },      parking cells, one z step off the lane
--   service = {x,y,z},             deposit (above) + fuel (below); reached from the lane along z
--   service_old = {x,y,z},         optional (M4): the service cell before the switch, kept as a hub leg
--   nursery = { {x,y,z}, ... },    from the birth cell to the lane (single-axis legs)
--   solid = { {x,y,z}, ... },      optional: cells known to be solid (e.g. the disk drive and the
--                                  rock next to the birth cell) so a newborn can learn its facing
-- }
-- A route is a list of points; consecutive points differ in exactly one axis, so a
-- turtle can follow it leg by leg. Shared space = the hub lines and FINISHED boxes
-- (all air): box centre to box centre legs never touch an unfinished box.
local M = {}

local function P(x, y, z) return { x = x, y = y, z = z } end
local function same(a, b) return a.x == b.x and a.y == b.y and a.z == b.z end
M.P, M.same = P, same

function M.inBox(b, x, y, z)
  return x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 and z >= b.z1 and z <= b.z2
end

-- -------------------------------------------------------------------- boxes
function M.validate(z)
  if type(z) ~= "table" then return "zone must be a table" end
  local b, s = z.box, z.size
  for _, k in ipairs({ "x1", "y1", "z1", "x2", "y2", "z2" }) do
    if type(b) ~= "table" or type(b[k]) ~= "number" then return "zone.box." .. k .. " must be a number" end
  end
  for _, a in ipairs({ "x", "y", "z" }) do
    if type(s) ~= "table" or type(s[a]) ~= "number" or s[a] < 1 then return "zone.size." .. a .. " must be >= 1" end
    if ((b[a .. "2"] - b[a .. "1"] + 1) % s[a]) ~= 0 then return "zone " .. a .. " length is not a multiple of size." .. a end
  end
  local l = z.lane
  if type(l) ~= "table" or not (l.y and l.z and l.x1 and l.x2) or l.x1 > l.x2 then return "zone.lane needs y, z, x1 <= x2" end
  local lf = z.lift
  if type(lf) ~= "table" or not (lf.x and lf.z) or lf.x < l.x1 or lf.x > l.x2 or lf.z ~= l.z then
    return "zone.lift must stand on the lane"
  end
  if l.y >= b.y1 then return "the lane must be below the zone" end
  if not M.inBox(b, lf.x, b.y1, lf.z) then return "the lift must lead into the zone" end
  if type(z.docks) ~= "table" or #z.docks == 0 then return "zone.docks must be a non-empty list" end
  for i, d in ipairs(z.docks) do
    if d.y ~= l.y or d.x < l.x1 or d.x > l.x2 or math.abs(d.z - l.z) ~= 1 then
      return "dock " .. i .. " must be one z step off the lane"
    end
  end
  local s2 = z.service
  if type(s2) ~= "table" or s2.y ~= l.y or s2.x < l.x1 or s2.x > l.x2 or s2.z == l.z then
    return "zone.service must be off the lane, reached along z from it"
  end
  local n = z.nursery
  if n ~= nil then
    if type(n) ~= "table" or #n < 1 then return "zone.nursery must be a list of points" end
    for i = 2, #n do
      local a, c, d = n[i - 1], n[i], 0
      if a.x ~= c.x then d = d + 1 end
      if a.y ~= c.y then d = d + 1 end
      if a.z ~= c.z then d = d + 1 end
      if d ~= 1 then return "zone.nursery leg " .. (i - 1) .. " must change exactly one axis" end
    end
    local e = n[#n]
    if e.y ~= l.y or e.z ~= l.z or e.x < l.x1 or e.x > l.x2 then return "zone.nursery must end on the lane" end
  end
  if z.solid ~= nil then
    if type(z.solid) ~= "table" then return "zone.solid must be a list of points" end
    for i, c in ipairs(z.solid) do
      if type(c) ~= "table" or type(c.x) ~= "number" or type(c.y) ~= "number" or type(c.z) ~= "number" then
        return "zone.solid " .. i .. " needs x,y,z"
      end
    end
  end
  return nil
end

-- boxes keyed by id "Z<c>.<r>.<l>" (c along x, r along z, l along y; 1-based)
function M.boxes(z)
  local b, s, out = z.box, z.size, {}
  local nc = (b.x2 - b.x1 + 1) / s.x
  local nr = (b.z2 - b.z1 + 1) / s.z
  local nl = (b.y2 - b.y1 + 1) / s.y
  for l = 1, nl do
    for r = 1, nr do
      for c = 1, nc do
        local x1, y1, z1 = b.x1 + (c - 1) * s.x, b.y1 + (l - 1) * s.y, b.z1 + (r - 1) * s.z
        local id = string.format("Z%d.%d.%d", c, r, l)
        out[id] = { id = id, c = c, r = r, l = l,
          x1 = x1, y1 = y1, z1 = z1, x2 = x1 + s.x - 1, y2 = y1 + s.y - 1, z2 = z1 + s.z - 1 }
      end
    end
  end
  return out
end

function M.boxAt(z, x, y, zz)
  local b, s = z.box, z.size
  if not M.inBox(b, x, y, zz) then return nil end
  local c = math.floor((x - b.x1) / s.x) + 1
  local r = math.floor((zz - b.z1) / s.z) + 1
  local l = math.floor((y - b.y1) / s.y) + 1
  return string.format("Z%d.%d.%d", c, r, l)
end

function M.entryPoint(z) return P(z.lift.x, z.box.y1, z.lift.z) end
function M.liftTop(z) return P(z.lift.x, z.box.y1 - 1, z.lift.z) end
function M.entryId(z) local e = M.entryPoint(z); return M.boxAt(z, e.x, e.y, e.z) end

function M.center(bx)
  return P(math.floor((bx.x1 + bx.x2) / 2), math.floor((bx.y1 + bx.y2) / 2), math.floor((bx.z1 + bx.z2) / 2))
end

-- the six neighbours of a box (ids that exist)
function M.neighbours(boxes, bx)
  local r = {}
  for _, d in ipairs({ { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } }) do
    local id = string.format("Z%d.%d.%d", bx.c + d[1], bx.r + d[3], bx.l + d[2])
    if boxes[id] then r[#r + 1] = boxes[id] end
  end
  return r
end

-- the cell of `target` where a turtle coming from neighbour `nb`'s centre line enters it
function M.entryCell(target, nb)
  local c = M.center(nb)
  if nb.c ~= target.c then return P(nb.c < target.c and target.x1 or target.x2, c.y, c.z) end
  if nb.r ~= target.r then return P(c.x, c.y, nb.r < target.r and target.z1 or target.z2) end
  return P(c.x, nb.l < target.l and target.y1 or target.y2, c.z)
end

-- ------------------------------------------------------------------ routing
-- points a -> b inside one cuboid, axis by axis in `order` (corners added)
function M.legs(a, b, order)
  local pts, cur = {}, P(a.x, a.y, a.z)
  for i = 1, 3 do
    local ax = order:sub(i, i)
    if cur[ax] ~= b[ax] then
      cur = P(cur.x, cur.y, cur.z)
      cur[ax] = b[ax]
      pts[#pts + 1] = cur
    end
  end
  return pts
end

local function dist(a, b) return math.abs(a.x - b.x) + math.abs(a.y - b.y) + math.abs(a.z - b.z) end
M.dist = dist

-- on the straight segment a-b (single axis)?
local function onSeg(a, b, p)
  return p.x >= math.min(a.x, b.x) and p.x <= math.max(a.x, b.x) and p.y >= math.min(a.y, b.y)
    and p.y <= math.max(a.y, b.y) and p.z >= math.min(a.z, b.z) and p.z <= math.max(a.z, b.z)
end
M.onSeg = onSeg

-- The hub as a graph: nodes {id -> point}, edges {from, to, pts (excluding from)}.
local function hubGraph(z)
  local g = { nodes = {}, edges = {} }
  local function node(id, p) g.nodes[id] = p end
  local function edge(a, b, pts)
    local w, prev = 0, g.nodes[a]
    for _, q in ipairs(pts) do w = w + dist(prev, q); prev = q end
    g.edges[#g.edges + 1] = { a = a, b = b, pts = pts, w = w }
  end
  local l = z.lane
  local xs, seen = {}, {}
  local function addX(x) if not seen[x] then seen[x] = true; xs[#xs + 1] = x end end
  addX(l.x1); addX(l.x2); addX(z.lift.x); addX(z.service.x)
  if z.service_old then addX(z.service_old.x) end
  for _, d in ipairs(z.docks) do addX(d.x) end
  if z.nursery then addX(z.nursery[#z.nursery].x) end
  table.sort(xs)
  for _, x in ipairs(xs) do node("L" .. x, P(x, l.y, l.z)) end
  for i = 2, #xs do edge("L" .. xs[i - 1], "L" .. xs[i], { P(xs[i], l.y, l.z) }) end
  for i, d in ipairs(z.docks) do
    node("D" .. i, P(d.x, d.y, d.z))
    edge("L" .. d.x, "D" .. i, { P(d.x, d.y, d.z) })
  end
  local s = z.service
  node("S", P(s.x, s.y, s.z))
  edge("L" .. s.x, "S", { P(s.x, s.y, s.z) })
  local so = z.service_old -- M4: the service cell before the grid column (still a hub leg)
  if so and not same(so, s) then
    node("S0", P(so.x, so.y, so.z))
    edge("L" .. so.x, "S0", { P(so.x, so.y, so.z) })
  end
  local lt, ep = M.liftTop(z), M.entryPoint(z)
  node("LT", lt); node("EP", ep)
  edge("L" .. z.lift.x, "LT", { lt })
  edge("LT", "EP", { ep })
  if z.nursery then
    local n = z.nursery
    for k = 1, #n - 1 do
      node("N" .. k, P(n[k].x, n[k].y, n[k].z))
      if k > 1 then edge("N" .. (k - 1), "N" .. k, { P(n[k].x, n[k].y, n[k].z) }) end
    end
    if #n >= 2 then edge("N" .. (#n - 1), "L" .. n[#n].x, { P(n[#n].x, n[#n].y, n[#n].z) }) end
  end
  return g
end
M.hubGraph = hubGraph

-- is p on one of the hub's lines (lane, lift, dock steps, service leg, nursery)?
function M.onHub(z, p)
  local g = hubGraph(z)
  for id, q in pairs(g.nodes) do if same(q, p) then return id end end
  for _, e in ipairs(g.edges) do
    local prev = g.nodes[e.a]
    for _, q in ipairs(e.pts) do
      if onSeg(prev, q, p) then return e end
      prev = q
    end
  end
  return nil
end

-- every hub cell (for the turtle-side gate)
function M.hubCells(z)
  local g, cells = hubGraph(z), {}
  local function add(p) cells[p.x .. "," .. p.y .. "," .. p.z] = true end
  for _, e in ipairs(g.edges) do
    local prev = g.nodes[e.a]
    for _, q in ipairs(e.pts) do
      local cur = P(prev.x, prev.y, prev.z)
      add(cur)
      while not same(cur, q) do
        for _, ax in ipairs({ "x", "y", "z" }) do
          if cur[ax] ~= q[ax] then cur = P(cur.x, cur.y, cur.z); cur[ax] = cur[ax] + (q[ax] > cur[ax] and 1 or -1); break end
        end
        add(cur)
      end
      prev = q
    end
  end
  return cells
end

-- Route from `from` to a destination through the hub and the finished boxes.
-- st = { finished = {id -> true}, work = box id or nil (the mover's own box: it may
-- leave it anywhere, digging) }. dest = {kind = "dock", i} | {kind = "service"} |
-- {kind = "box", id} (to the box's entry cell, from a finished neighbour or the lift).
-- Returns points (from excluded), or nil, reason.
function M.route(z, st, from, dest)
  local g = hubGraph(z)
  local boxes = M.boxes(z)
  local fin = st.finished or {}
  local function edge(a, b, pts)
    local w, prev = 0, g.nodes[a]
    for _, q in ipairs(pts) do w = w + dist(prev, q); prev = q end
    g.edges[#g.edges + 1] = { a = a, b = b, pts = pts, w = w }
  end
  -- finished boxes: centres, linked to neighbours and (entry box) to EP
  local entry = M.entryId(z)
  for id in pairs(fin) do
    local bx = boxes[id]
    if bx then g.nodes["B" .. id] = M.center(bx) end
  end
  for id in pairs(fin) do
    local bx = boxes[id]
    if bx then
      for _, nb in ipairs(M.neighbours(boxes, bx)) do
        if fin[nb.id] and id < nb.id then edge("B" .. id, "B" .. nb.id, { M.center(nb) }) end
      end
      if id == entry then
        local c = M.center(bx)
        local pts = M.legs(M.entryPoint(z), c, "yzx")
        edge("EP", "B" .. id, pts)
      end
    end
  end
  -- the start
  local startId = "START"
  g.nodes[startId] = P(from.x, from.y, from.z)
  local placed = false
  for id, q in pairs(g.nodes) do
    if id ~= startId and same(q, from) then edge(startId, id, {}); placed = true end
  end
  if not placed then
    local hubE = M.onHub(z, from)
    if type(hubE) == "table" then
      edge(startId, hubE.a, { g.nodes[hubE.a] })
      edge(startId, hubE.b, { g.nodes[hubE.b] })
      placed = true
    end
  end
  local here = M.boxAt(z, from.x, from.y, from.z)
  if not placed and here and here == st.work then
    -- leave our own box through any finished neighbour (or EP), digging the way
    local bx = boxes[here]
    if here == entry then
      local ep = M.entryPoint(z)
      local pts = M.legs(from, ep, "xzy")
      edge(startId, "EP", (#pts > 0) and pts or { ep })
      placed = true
    end
    for _, nb in ipairs(M.neighbours(boxes, bx)) do
      if fin[nb.id] then
        local e = M.entryCell(bx, nb)
        local pts = M.legs(from, e, "yxz")
        pts[#pts + 1] = M.center(nb)
        edge(startId, "B" .. nb.id, pts)
        placed = true
      end
    end
  elseif not placed and here and fin[here] then
    local pts = M.legs(from, M.center(boxes[here]), "yxz")
    edge(startId, "B" .. here, (#pts > 0) and pts or { M.center(boxes[here]) })
    placed = true
  end
  if not placed then return nil, string.format("%d,%d,%d is not on the colony's paths", from.x, from.y, from.z) end
  -- the goal
  local goals = {}
  if dest.kind == "dock" then
    if not g.nodes["D" .. tostring(dest.i)] then return nil, "no dock " .. tostring(dest.i) end
    goals["D" .. dest.i] = true
  elseif dest.kind == "service" then
    goals.S = true
  elseif dest.kind == "box" then
    local t = boxes[dest.id or ""]
    if not t then return nil, "no box " .. tostring(dest.id) end
    if dest.id == entry then
      g.nodes.GOAL = M.entryPoint(z)
      edge("LT", "GOAL", { M.entryPoint(z) })
    end
    for _, nb in ipairs(M.neighbours(boxes, t)) do
      if fin[nb.id] then
        g.nodes["GOAL" .. nb.id] = M.entryCell(t, nb)
        edge("B" .. nb.id, "GOAL" .. nb.id, { M.entryCell(t, nb) })
        goals["GOAL" .. nb.id] = true
      end
    end
    if dest.id == entry then goals.GOAL = true end
    if next(goals) == nil then return nil, "box " .. dest.id .. " is not reachable yet" end
    -- already inside the target box (our own work box)? go nowhere
    if here == dest.id then return {} end
  else
    return nil, "bad destination"
  end
  -- Dijkstra (small graphs: plain O(n^2))
  local adj = {}
  for _, e in ipairs(g.edges) do
    adj[e.a] = adj[e.a] or {}
    adj[e.a][#adj[e.a] + 1] = { to = e.b, pts = e.pts, w = e.w, fwd = true, from = e.a }
    adj[e.b] = adj[e.b] or {}
    adj[e.b][#adj[e.b] + 1] = { to = e.a, pts = e.pts, w = e.w, fwd = false, from = e.a }
  end
  local d, prev, done = { [startId] = 0 }, {}, {}
  while true do
    local best, bd = nil, math.huge
    for id, v in pairs(d) do if not done[id] and v < bd then best, bd = id, v end end
    if not best then break end
    if goals[best] then
      -- unwind
      local chain, cur = {}, best
      while cur ~= startId do table.insert(chain, 1, prev[cur]); cur = prev[cur].from_id end
      local pts = {}
      for _, step in ipairs(chain) do
        if step.fwd then
          for _, q in ipairs(step.pts) do pts[#pts + 1] = q end
        else
          -- reverse an edge stored a -> b: points back to a
          local list = { g.nodes[step.from] }
          for _, q in ipairs(step.pts) do list[#list + 1] = q end
          for k = #list - 1, 1, -1 do pts[#pts + 1] = list[k] end
        end
      end
      -- drop repeated points
      local out, last = {}, g.nodes[startId]
      for _, q in ipairs(pts) do if not same(q, last) then out[#out + 1] = q; last = q end end
      return out, bd
    end
    done[best] = true
    for _, e in ipairs(adj[best] or {}) do
      local nd = bd + e.w
      if not done[e.to] and nd < (d[e.to] or math.huge) then
        d[e.to] = nd
        prev[e.to] = { from_id = best, pts = e.pts, fwd = e.fwd, from = e.from }
      end
    end
  end
  return nil, "no route"
end

-- total moves along a route from `from`
function M.length(from, pts)
  local n, prev = 0, from
  for _, q in ipairs(pts) do n = n + dist(prev, q); prev = q end
  return n
end

-- every cell along a route (for the gate): set "x,y,z" -> true
function M.routeCells(from, pts)
  local cells, prev = {}, P(from.x, from.y, from.z)
  cells[prev.x .. "," .. prev.y .. "," .. prev.z] = true
  for _, q in ipairs(pts) do
    local cur = P(prev.x, prev.y, prev.z)
    while not same(cur, q) do
      for _, ax in ipairs({ "x", "y", "z" }) do
        if cur[ax] ~= q[ax] then cur = P(cur.x, cur.y, cur.z); cur[ax] = cur[ax] + (q[ax] > cur[ax] and 1 or -1); break end
      end
      cells[cur.x .. "," .. cur.y .. "," .. cur.z] = true
    end
    prev = q
  end
  return cells
end

-- does a route keep to single-axis legs?
function M.checkLegs(from, pts)
  local prev = from
  for i, q in ipairs(pts) do
    local d = 0
    if prev.x ~= q.x then d = d + 1 end
    if prev.y ~= q.y then d = d + 1 end
    if prev.z ~= q.z then d = d + 1 end
    if d ~= 1 then return "leg " .. i .. " changes " .. d .. " axes" end
    prev = q
  end
  return nil
end

return M
