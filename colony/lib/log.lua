-- log.lua: size-capped log file (one rotation) so weeks of unattended running
-- cannot fill the disk. Logging must never crash the program.
local M = {}
local Log = {}
Log.__index = Log

function M.new(path, maxBytes)
  return setmetatable({ path = path or "/colony/log.txt", max = maxBytes or 24000, lines = {} }, Log)
end

function Log:write(level, msg)
  local line = string.format("[%d] %s %s", math.floor(os.clock()), level, tostring(msg))
  self.lines[#self.lines + 1] = line
  if #self.lines > 50 then table.remove(self.lines, 1) end
  pcall(function()
    if fs.exists(self.path) and fs.getSize(self.path) > self.max then
      local old = self.path .. ".old"
      if fs.exists(old) then fs.delete(old) end
      fs.move(self.path, old)
    end
    local f = fs.open(self.path, "a")
    if f then f.write(line .. "\n"); f.close() end
  end)
end

function Log:info(m) self:write("I", m) end
function Log:warn(m) self:write("W", m) end
function Log:error(m) self:write("E", m) end

return M
