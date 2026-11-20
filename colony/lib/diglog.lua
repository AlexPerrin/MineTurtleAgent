-- diglog.lua: a capped record of every block the turtle digs ("x,y,z,name" per
-- line), so the turtle's own record can show what it touched. The line is
-- written BEFORE the dig, so after a crash the log may list a dig that did not
-- happen, but never misses one that did. When the exact cell is not known yet
-- (a dig during facing recovery) every candidate cell is listed, marked "?".
-- One rotation (digs.log.old) like the log module. Never crashes the caller.
local M = {}
local D = {}
D.__index = D

function M.new(path, maxBytes)
  return setmetatable({ path = path or "/colony/digs.log", max = maxBytes or 64000, count = 0 }, D)
end

function D:add(x, y, z, name, cands)
  self.count = self.count + 1
  local line
  if x ~= nil then
    line = string.format("%d,%d,%d,%s\n", x, y, z, tostring(name))
  else
    local parts = {}
    for _, c in ipairs(cands or {}) do
      parts[#parts + 1] = string.format("%d,%d,%d,%s,?\n", c[1], c[2], c[3], tostring(name))
    end
    line = table.concat(parts)
  end
  pcall(function()
    if fs.exists(self.path) and fs.getSize(self.path) > self.max then
      local old = self.path .. ".old"
      if fs.exists(old) then fs.delete(old) end
      fs.move(self.path, old)
    end
    local f = fs.open(self.path, "a")
    if f then f.write(line); f.close() end
  end)
end

-- Parse a dig log text into a list of {x,y,z,name,uncertain}.
function M.parse(text)
  local r = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local x, y, z, name, q = line:match("^(%-?%d+),(%-?%d+),(%-?%d+),([^,]*),?(%??)$")
    if x then r[#r + 1] = { tonumber(x), tonumber(y), tonumber(z), name, q == "?" } end
  end
  return r
end

return M
