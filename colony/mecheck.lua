-- mecheck.lua: the first in-game check of the ME bridge adapter. Run it once on
-- the fabricator turtle (standing on / next to the ME bridge):   colony/mecheck
--
-- It only reads the ME, and moves ONE item (cobblestone, or the first item the ME
-- lists) out and back, to find the export target string that reaches this turtle.
-- No autocraft. Results go to the screen and to /colony/mecheck.txt (Claude reads
-- that file from the server, read-only).
package.path = "/?.lua;/?/init.lua;" .. (package.path or "")

local out = {}
local function say(fmt, ...)
  local line = string.format(fmt, ...)
  out[#out + 1] = line
  print(line)
end
local function show(...)
  local t = table.pack(...)
  local r = {}
  for i = 1, t.n do
    local v = t[i]
    if type(v) == "table" then
      local parts = {}
      for k, x in pairs(v) do
        if type(x) ~= "table" and type(x) ~= "function" then parts[#parts + 1] = tostring(k) .. "=" .. tostring(x) end
      end
      table.sort(parts)
      r[#r + 1] = "{" .. table.concat(parts, ", ") .. "}"
    else
      r[#r + 1] = tostring(v)
    end
  end
  return table.concat(r, ", ") .. " (" .. t.n .. " values)"
end

local function myCount(name)
  local n = 0
  for i = 1, 16 do
    local d = turtle and turtle.getItemDetail(i)
    if d and d.name == name then n = n + d.count end
  end
  return n
end

local function run()
  say("mecheck %s on computer %d", (fs.exists("/colony/VERSION") and (function()
    local f = fs.open("/colony/VERSION", "r"); local v = f.readAll(); f.close(); return v:gsub("%s+$", "") end)()) or "?",
    os.getComputerID())
  for _, s in ipairs({ "top", "bottom", "left", "right", "front", "back" }) do
    local t = table.pack(peripheral.getType(s))
    if t.n > 0 and t[1] then say("side %-6s %s", s, table.concat(t, " / ", 1, t.n)) end
  end
  local side
  for _, s in ipairs({ "top", "bottom", "left", "right", "front", "back" }) do
    if peripheral.getType(s) == "me_bridge" then side = s end
  end
  if not side then say("FAIL: no me_bridge on any side"); return end
  local b = peripheral.wrap(side)
  say("bridge on side %s", side)
  local names = {}
  for k, v in pairs(b) do if type(v) == "function" then names[#names + 1] = k end end
  table.sort(names)
  say("methods: %s", table.concat(names, " "))
  say("isConnected -> %s", show(pcall(b.isConnected)))
  say("isOnline -> %s", show(pcall(b.isOnline)))
  say("getItem cobblestone -> %s", show(pcall(b.getItem, { name = "minecraft:cobblestone" })))
  say("getItem dragon_egg (expect nil, 1 value) -> %s", show(pcall(b.getItem, { name = "minecraft:dragon_egg" })))
  say("getItem colony:no_such_item (expect nil, ITEM_NOT_FOUND) -> %s",
    show(pcall(b.getItem, { name = "colony:no_such_item" })))
  say("isCraftable iron_ingot -> %s", show(pcall(b.isCraftable, { name = "minecraft:iron_ingot" })))
  say("isCrafting iron_ingot -> %s", show(pcall(b.isCrafting, { name = "minecraft:iron_ingot" })))
  local okc, cpus = pcall(b.getCraftingCPUs)
  say("getCraftingCPUs -> %s", okc and type(cpus) == "table" and (#cpus .. " CPUs") or show(okc, cpus))

  -- pick a test item: cobblestone, else the first stored item
  local item = "minecraft:cobblestone"
  local ok, r = pcall(b.getItem, { name = item })
  if not (ok and type(r) == "table" and (r.count or 0) > 0) then
    local ok2, list = pcall(b.getItems)
    item = ok2 and type(list) == "table" and list[1] and list[1].name or nil
  end
  if not item then say("FAIL: the ME holds no items to test with"); return end
  say("test item: %s", item)
  if not turtle then say("not a turtle: export probe skipped"); return end

  local found
  for _, tgt in ipairs({ "@up", "@down", "@north", "@south", "@east", "@west",
    "@top", "@bottom", "@front", "@back", "@left", "@right" }) do
    local before = myCount(item)
    local res = table.pack(pcall(b.exportItem, tgt, { name = item, count = 1 }))
    local after = myCount(item)
    local reached = after > before
    say("exportItem(%q, {%s, count=1}) -> %s; reached this turtle: %s", tgt, item, show(table.unpack(res, 1, res.n)),
      tostring(reached))
    if res[1] and res[2] == 1 and not reached then
      -- went into some other inventory next to the bridge: take it back
      say("  importItem(%q) back -> %s", tgt, show(pcall(b.importItem, tgt, { name = item, count = 1 })))
    end
    if reached then
      found = found or tgt
      say("  importItem(%q, count=1) back -> %s; turtle now holds %d", tgt,
        show(pcall(b.importItem, tgt, { name = item, count = 1 })), myCount(item))
    end
  end
  if found then
    say("RESULT: OK. Put me = { target = %q } in this turtle's /colony/config.cfg", found)
  else
    say("RESULT: no target string reached this turtle. Fallback: a delivery chest (see docs/M3_DESIGN.md)")
  end
end

local ok, err = pcall(run)
if not ok then say("ERROR: %s", tostring(err)) end
local f = fs.open("/colony/mecheck.txt", "w")
if f then f.write(table.concat(out, "\n") .. "\n"); f.close() end
print("written to /colony/mecheck.txt")
