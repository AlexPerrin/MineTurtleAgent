-- bootstrap.lua: the floppy's startup for a newborn turtle (M3c birth).
-- colony/mkfloppy writes it to disk/startup.lua with `local COORDINATOR = <id>` in front.
--
-- A disk startup runs INSTEAD of the computer's own /startup.lua (CC rom/startup.lua),
-- so on a machine that is already installed it only hands over to /startup.lua.
-- On a blank turtle: wait for the pickaxe and the modem (the fabricator drops them in),
-- equip them, refuel, ask the coordinator who we are (`born`), download every colony
-- file with the self-update messages (version? / file_get, checksums), install them,
-- write /startup.lua, VERSION and, LAST, /colony/config.cfg, then reboot.
-- The config is the "installed" mark: a crash before it simply runs all of this again.
-- No colony code is needed for any of it.
local COORD = COORDINATOR
local PROTO = "colony1"
local PICK, MODEM = "minecraft:diamond_pickaxe", "computercraft:wireless_modem_normal"
local FUEL = { ["minecraft:coal"] = true, ["minecraft:charcoal"] = true }

local ROOT_STARTUP = [==[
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
]==]

local function chain()
  if fs.exists("/startup.lua") then shell.run("/startup.lua") end
end

if fs.exists("/colony/config.cfg") and fs.exists("/startup.lua") then return chain() end
if not turtle or type(COORD) ~= "number" then return chain() end

local log = {}
local function say(msg)
  print("bootstrap: " .. msg)
  log[#log + 1] = msg
  local f = fs.open("/bootstrap.log", "w")
  if f then f.write(table.concat(log, "\n", math.max(1, #log - 40)) .. "\n"); f.close() end
end

local function checksum(data)
  local h = 7
  for i = 1, #data do h = (h * 31 + data:byte(i)) % 2147483629 end
  return h
end

local function slotOf(name)
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then return i end
  end
  return nil
end

local function equipped(name)
  for _, f in ipairs({ turtle.getEquippedLeft, turtle.getEquippedRight }) do
    local ok, d = pcall(f)
    if ok and type(d) == "table" and d.name == name then return true end
  end
  return false
end

-- 1. the upgrades
local function haveBoth()
  return (equipped(PICK) or slotOf(PICK)) and (equipped(MODEM) or slotOf(MODEM))
end
local waited = 0
while not haveBoth() do
  if waited == 0 then say("waiting for a diamond pickaxe and a wireless modem") end
  if waited >= 600 then say("no pickaxe/modem after 10 min; giving up"); return chain() end
  os.sleep(2)
  waited = waited + 2
end
if not equipped(PICK) then
  turtle.select(slotOf(PICK)); turtle.equipRight()
end
if not equipped(MODEM) then
  turtle.select(slotOf(MODEM)); turtle.equipLeft()
end
turtle.select(1)
if not (equipped(PICK) and equipped(MODEM)) then say("equipping failed"); return end

-- 2. some fuel (the rest of the coal stays for the worker)
local level = turtle.getFuelLevel()
if level ~= "unlimited" then
  for i = 1, 16 do
    if turtle.getFuelLevel() >= 400 then break end
    local d = turtle.getItemDetail(i)
    if d and FUEL[d.name] then
      turtle.select(i)
      turtle.refuel(math.min(d.count, math.ceil((400 - turtle.getFuelLevel()) / 80)))
    end
  end
  turtle.select(1)
end

-- 3. the coordinator
local side
for _, s in ipairs({ "left", "right" }) do if peripheral.getType(s) == "modem" then side = s end end
if not side then say("no modem after equipping"); return end
rednet.open(side)
local me = os.getComputerID()
local seq = 0
local function request(msg, tries)
  seq = seq + 1
  msg.v, msg.from, msg.rid = 1, me, string.format("%d-%d-b%d", me, os.epoch("utc"), seq)
  local wait = 2
  for _ = 1, tries or 6 do
    rednet.send(COORD, msg, PROTO)
    local deadline = os.clock() + wait
    while true do
      local left = deadline - os.clock()
      if left <= 0 then break end
      local from, r = rednet.receive(PROTO, left)
      if not from then break end
      if from == COORD and type(r) == "table" and r.rid == msg.rid and r.t ~= msg.t then return r end
    end
    wait = math.min(wait * 2, 16)
  end
  return nil
end

local born
for i = 1, 200 do
  local r = request({ t = "born" })
  if r and r.t == "you_are" and type(r.cfg) == "string" then born = r; break end
  if i == 1 or i % 10 == 0 then say("asking coordinator " .. COORD .. " who I am (" .. tostring(r and (r.reason or r.t)) .. ")") end
  os.sleep((r and r.retry_after) or 5)
end
if not born then say("the coordinator never answered `born`; giving up"); return chain() end
say("I am worker " .. me .. ", site " .. tostring(born.site))

-- 4. the code
local man
for _ = 1, 20 do
  man = request({ t = "version?" })
  if man and man.t == "version" and type(man.files) == "table" then break end
  man = nil
  os.sleep(3)
end
if not man then say("no manifest from the coordinator"); return end
local paths = {}
for p, info in pairs(man.files) do
  if type(p) ~= "string" or not p:find("^colony/[%w_/]+%.lua$") or p:find("%.%.") or type(info) ~= "table" then
    say("bad manifest entry " .. tostring(p)); return
  end
  paths[#paths + 1] = p
end
table.sort(paths)
local got = {}
for _, p in ipairs(paths) do
  local info, parts, off = man.files[p], {}, 0
  while true do
    local r = request({ t = "file_get", path = p, offset = off }, 8)
    if not r or r.t ~= "file" or r.error or type(r.data) ~= "string" then
      say("download of " .. p .. " failed at " .. off .. ": " .. tostring(r and r.error)); return
    end
    parts[#parts + 1] = r.data
    off = off + #r.data
    if r.eof then break end
    if #r.data == 0 or off > 200000 then say("download of " .. p .. " stuck"); return end
  end
  local data = table.concat(parts)
  if #data ~= info.size or checksum(data) ~= info.sum then say("checksum mismatch: " .. p); return end
  got[p] = data
end
say(#paths .. " files downloaded, version " .. tostring(man.version))

-- 5. install: every file, then /startup.lua, VERSION, and the config last
local function write(path, data)
  local tmp = path .. ".new"
  fs.makeDir(fs.getDir(path))
  if fs.exists(tmp) then fs.delete(tmp) end
  local f = fs.open(tmp, "w")
  if not f then error("cannot write " .. tmp, 0) end
  f.write(data); f.close()
  local r = fs.open(tmp, "r")
  local back = r.readAll(); r.close()
  if back ~= data then error("read-back mismatch " .. tmp, 0) end
  if fs.exists(path) then fs.delete(path) end
  fs.move(tmp, path)
end
for _, p in ipairs(paths) do write("/" .. p, got[p]) end
write("/startup.lua", ROOT_STARTUP)
write("/colony/VERSION", tostring(man.version) .. "\n")
write("/colony/config.cfg", born.cfg)
say("installed; rebooting into the colony")
os.sleep(1)
os.reboot()
