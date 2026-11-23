-- birth.lua: the fabricator's birth step (M3c). The birth cell is in front of B, the
-- cell under the furnace on the furnace route (colony/lib/furnace.lua); a disk drive
-- with the bootstrapper floppy (colony/mkfloppy) stands next to the birth cell, and
-- the birth cell is the newborn's home (deposit chest above, fuel chest below).
--
--   at home: keep only the parts on board (turtle, pickaxe, modem, coal)
--   H -> B, place the turtle into the birth cell (once: a placed turtle is recognised
--   by a turtle standing there AND one turtle item fewer than before), drop in the
--   pickaxe, the modem and the coal, turn it on, read its id, back home.
-- The floppy does the rest (equip, code, config from the coordinator). Progress is the
-- world itself plus two saved facts (turtles on board before placing; placed), so a
-- crash anywhere resumes; nothing is placed twice.
local furnace = require("colony.lib.furnace")

local M = {}

M.TURTLE = "computercraft:turtle_normal"
M.PICK = "minecraft:diamond_pickaxe"
M.MODEM = "computercraft:wireless_modem_normal"
M.COAL = "minecraft:coal"
M.COAL_N = 16

-- the parts a birth job crafts first: { {item, n}, ... }
function M.parts()
  return { { M.TURTLE, 1 }, { M.PICK, 1 }, { M.MODEM, 1 }, { M.COAL, M.COAL_N } }
end

local count = furnace.count

local function dropAll(name)
  for i = 1, 16 do
    local d = turtle.getItemDetail(i)
    if d and d.name == name then
      turtle.select(i)
      if not turtle.drop() then turtle.select(1); return false end
    end
  end
  turtle.select(1)
  return true
end

-- One call of the birth step. st: the plan step (persisted), job: the job (newborn
-- id goes into job.newborn). crafter: colony/lib/craft (keepOnly, save), station:
-- colony/lib/furnace. Returns true | false, reason (for good) | nil, reason (again).
function M.step(st, job, crafter, station)
  if not station then return false, "no furnace route (the birth cell is reached through it)" end
  local ok, err = station:home()
  if not ok then return nil, err end
  if st.placed and st.newborn then return true end
  -- 1. the parts on board, nothing else
  local keep = { [M.PICK] = 1, [M.MODEM] = 1, [M.COAL] = M.COAL_N }
  if not st.placed then keep[M.TURTLE] = 1 end
  ok, err = crafter:keepOnly(keep)
  if not ok then return nil, err end
  if not st.placed and st.turtles_before == nil then
    st.turtles_before = count(M.TURTLE)
    if st.turtles_before < 1 then return false, "no turtle to place" end
    crafter.save()
  end
  -- 2. to B, facing the birth cell
  ok, err = station:goUnder()
  if not ok then return nil, "to the birth cell: " .. tostring(err) end
  local front = peripheral.getType("front")
  if not st.placed then
    if front == "turtle" and count(M.TURTLE) < st.turtles_before then
      st.placed = true -- placed before a crash
    elseif turtle.detect() then
      station:home()
      return false, "the birth cell is not empty"
    else
      for i = 1, 16 do
        local d = turtle.getItemDetail(i)
        if d and d.name == M.TURTLE then turtle.select(i); break end
      end
      local pok, perr = turtle.place()
      turtle.select(1)
      if not pok then
        station:home()
        return nil, "placing the turtle: " .. tostring(perr)
      end
      st.placed = true
    end
    crafter.save()
    front = peripheral.getType("front")
  end
  if front ~= "turtle" then
    station:home()
    return false, "no turtle in the birth cell any more"
  end
  -- 3. its parts, then power
  for _, name in ipairs({ M.PICK, M.MODEM, M.COAL }) do
    if not dropAll(name) then
      station:home()
      return nil, "the newborn did not take the " .. name
    end
  end
  local pok = pcall(peripheral.call, "front", "turnOn")
  local iok, id = pcall(peripheral.call, "front", "getID")
  if not (pok and iok and type(id) == "number" and id >= 0) then
    station:home()
    return nil, "could not turn the newborn on / read its id"
  end
  st.newborn = id
  job.newborn = id
  crafter.save()
  ok, err = station:home()
  if not ok then return nil, err end
  return true
end

return M
