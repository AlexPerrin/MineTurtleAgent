-- /startup.lua: written by the colony installer; it never changes on updates.
-- If an update was committed but a crash interrupted the file swap, finish
-- the moves first (a committed .new file was verified before the commit).
if fs.exists("/colony/update.commit") then
  local function fix(dir)
    for _, n in ipairs(fs.list(dir)) do
      local p = fs.combine(dir, n)
      if fs.isDir(p) then
        fix(p)
      elseif p:sub(-4) == ".new" and not fs.exists(p:sub(1, -5)) then
        fs.move(p, p:sub(1, -5))
      end
    end
  end
  pcall(fix, "/colony")
end
shell.run("/colony/startup.lua")
