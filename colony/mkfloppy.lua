-- mkfloppy.lua: write the newborn bootstrapper onto a floppy (M3c).
-- Run on the coordinator with a disk drive (floppy inside) next to it:   colony/mkfloppy
-- (on another computer: colony/mkfloppy <coordinator id>). Then carry the floppy to
-- the disk drive next to the birth cell.
local args = { ... }
local id = tonumber(args[1])
if not id then
  if fs.exists("/colony/coordinator") then
    id = os.getComputerID()
  else
    local f = fs.open("/colony/config.cfg", "r")
    local s = f and f.readAll() or ""
    if f then f.close() end
    if s:find('role%s*=%s*"coordinator"') then id = os.getComputerID() end
  end
end
if not id then print("usage: colony/mkfloppy <coordinator id>  (or run it on the coordinator)"); return end
local mount, dside
for _, side in ipairs(peripheral.getNames()) do
  if peripheral.getType(side) == "drive" and disk.hasData(side) then mount, dside = disk.getMountPath(side), side; break end
end
if not mount then print("no floppy found: put a floppy into a disk drive next to this computer"); return end
local src = fs.open("/colony/bootstrap.lua", "r")
if not src then print("/colony/bootstrap.lua is missing"); return end
local body = src.readAll(); src.close()
local path = fs.combine(mount, "startup.lua")
local f = fs.open(path, "w")
f.write("local COORDINATOR = " .. id .. "\n" .. body)
f.close()
pcall(disk.setLabel, dside, "colony bootstrap")
print("wrote " .. path .. " (coordinator " .. id .. ", " .. (#body + 30) .. " bytes)")
