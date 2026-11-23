-- region.lua: the hard safety gate. Every move and dig goes through this.
-- Nothing outside the approved boxes may be entered or dug, whatever a skill asks for.
local M = {}
local Region = {}
Region.__index = Region

local function inBox(b, x, y, z)
  return x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 and z >= b.z1 and z <= b.z2
end

-- opts (optional, M2 workers): work = the box being mined now (false = none),
-- pass = boxes that may be entered but not dug (finished boxes of the same site,
-- on the way to the current one). Without opts the gate is the M1 one: the
-- configured region plus the home cell.
function M.new(cfg, opts)
  local r = cfg.region
  local h = cfg.home
  local self = setmetatable({ cfg = cfg }, Region)
  local w = r
  if opts and opts.work ~= nil then w = opts.work or nil end
  if w then self.work = { x1 = w.x1, y1 = w.y1, z1 = w.z1, x2 = w.x2, y2 = w.y2, z2 = w.z2 } end
  self.pass = (opts and opts.pass) or {}
  self.home = h
  -- chests above and below the home cell must never be dug or entered
  self.protected = {
    { h.x, h.y + 1, h.z }, { h.x, h.y - 1, h.z },
  }
  -- M3d miners: cells = set "x,y,z" that may be entered (the granted route, the
  -- hub lines); clear = set where fallen gravel/sand may be dug (passages);
  -- protected = more cells never entered or dug (the service chests)
  self.cells = opts and opts.cells or nil
  self.clear = opts and opts.clear or nil
  for _, c in ipairs((opts and opts.protected) or {}) do self.protected[#self.protected + 1] = c end
  return self
end

function Region:isProtectedCell(x, y, z)
  for _, c in ipairs(self.protected) do
    if c[1] == x and c[2] == y and c[3] == z then return true end
  end
  return false
end

function Region:isHome(x, y, z)
  return x == self.home.x and y == self.home.y and z == self.home.z
end

function Region:canEnter(x, y, z)
  if self:isProtectedCell(x, y, z) then return false end
  if self:isHome(x, y, z) or (self.work and inBox(self.work, x, y, z)) then return true end
  if self.cells and self.cells[x .. "," .. y .. "," .. z] then return true end
  for _, b in ipairs(self.pass) do
    if inBox(b, x, y, z) then return true end
  end
  return false
end

function Region:canDig(x, y, z)
  if self:isProtectedCell(x, y, z) or self:isHome(x, y, z) then return false end
  return self.work ~= nil and inBox(self.work, x, y, z)
end

-- may a fallen block at (x,y,z) be dug (gravel/sand in a passage)?
local FALLING = { "gravel", "sand", "concrete_powder", "suspicious" }
function Region:canClear(x, y, z, name)
  if not (self.clear and self.clear[x .. "," .. y .. "," .. z]) or self:isProtectedCell(x, y, z) then return false end
  name = tostring(name)
  for _, f in ipairs(FALLING) do if name:find(f, 1, true) then return true end end
  return false
end

M.inBox = inBox

-- is box b entirely inside box outer?
function M.contains(outer, b)
  return b.x1 >= outer.x1 and b.x2 <= outer.x2 and b.y1 >= outer.y1 and b.y2 <= outer.y2
    and b.z1 >= outer.z1 and b.z2 <= outer.z2 and b.x1 <= b.x2 and b.y1 <= b.y2 and b.z1 <= b.z2
end

function M.overlaps(a, b)
  return a.x1 <= b.x2 and b.x1 <= a.x2 and a.y1 <= b.y2 and b.y1 <= a.y2 and a.z1 <= b.z2 and b.z1 <= a.z2
end

function Region:isProtectedName(name)
  name = tostring(name):lower()
  for _, pat in ipairs(self.cfg.protected_patterns) do
    if name:find(pat, 1, true) then return true end
  end
  return false
end

function M.isLiquid(name)
  name = tostring(name)
  return name:find("lava", 1, true) ~= nil or name:find("water", 1, true) ~= nil
    or name:find("fluid", 1, true) ~= nil
end

return M
