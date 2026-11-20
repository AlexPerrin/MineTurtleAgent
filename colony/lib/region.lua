-- region.lua: the hard safety gate. Every move and dig goes through this.
-- Nothing outside the approved boxes may be entered or dug, whatever a skill asks for.
local M = {}
local Region = {}
Region.__index = Region

local function inBox(b, x, y, z)
  return x >= b.x1 and x <= b.x2 and y >= b.y1 and y <= b.y2 and z >= b.z1 and z <= b.z2
end

function M.new(cfg)
  local r = cfg.region
  local h = cfg.home
  local self = setmetatable({ cfg = cfg }, Region)
  self.work = { x1 = r.x1, y1 = r.y1, z1 = r.z1, x2 = r.x2, y2 = r.y2, z2 = r.z2 }
  self.home = h
  -- chests above and below the home cell must never be dug or entered
  self.protected = {
    { h.x, h.y + 1, h.z }, { h.x, h.y - 1, h.z },
  }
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
  return inBox(self.work, x, y, z) or self:isHome(x, y, z)
end

function Region:canDig(x, y, z)
  if self:isProtectedCell(x, y, z) or self:isHome(x, y, z) then return false end
  return inBox(self.work, x, y, z)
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
