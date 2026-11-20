-- mockcc.lua: a small, deterministic CC:Tweaked turtle simulator (plain Lua 5.2).
--
-- A Machine owns everything that survives a reboot: the filesystem, the world,
-- the turtle's physical state and the virtual clock. boot(fn) installs fresh
-- CC globals (fs, turtle, os, peripheral, gps, settings), forgets loaded
-- "colony.*" modules, and runs fn. A crash is injected by counting
-- "operations" (every turtle action and every file open/write/close) and raising
-- a CRASH error at operation N, either before the operation takes effect or
-- after it has (the nasty case: the world changed but the program never saw
-- the result).
--
-- Axes: x east, y up, z south (like Minecraft/GPS). Facing 0=north(-z) 1=east
-- 2=south 3=west.

local M = {}

local DX = { [0] = 0, 1, 0, -1 }
local DZ = { [0] = -1, 0, 1, 0 }

M.CRASH = setmetatable({}, { __tostring = function() return "SIM_CRASH" end })

local function key(x, y, z) return x .. "," .. y .. "," .. z end

-- ------------------------------------------------------------------ block data
local DROPS = {
  ["minecraft:stone"] = "minecraft:cobblestone",
  ["minecraft:coal_ore"] = "minecraft:coal",
  ["minecraft:iron_ore"] = "minecraft:raw_iron",
  ["minecraft:diamond_ore"] = "minecraft:diamond",
  ["minecraft:grass_block"] = "minecraft:dirt",
}
local UNBREAKABLE = { ["minecraft:bedrock"] = true }
local LIQUID = { ["minecraft:lava"] = true, ["minecraft:water"] = true }
local FUEL = { -- fuel points per item
  ["minecraft:coal"] = 80, ["minecraft:charcoal"] = 80, ["minecraft:coal_block"] = 800,
  ["minecraft:lava_bucket"] = 1000, ["minecraft:planks"] = 15, ["minecraft:stick"] = 5,
  ["minecraft:oak_log"] = 15,
}
M.FUEL = FUEL

local function newInv(n) return { size = n, slots = {} } end

-- ------------------------------------------------------------------ the world
function M.newWorld(opts)
  opts = opts or {}
  local w = {
    blocks = {},         -- key -> {name=, inv=}
    min_y = opts.min_y or 0,
    log = {},            -- {op=, x=, y=, z=} for every dig/move/place
    lost = {},           -- items destroyed because the turtle inventory was full
    claims = opts.claims or {},
  }
  function w:get(x, y, z)
    if y < self.min_y then return { name = "minecraft:bedrock" } end
    return self.blocks[key(x, y, z)]
  end
  function w:set(x, y, z, name)
    if name == nil or name == "minecraft:air" then
      self.blocks[key(x, y, z)] = nil
    else
      local b = { name = name }
      if name == "minecraft:chest" then b.inv = newInv(27) end
      self.blocks[key(x, y, z)] = b
    end
  end
  function w:fillBox(x1, y1, z1, x2, y2, z2, name)
    for x = math.min(x1, x2), math.max(x1, x2) do
      for y = math.min(y1, y2), math.max(y1, y2) do
        for z = math.min(z1, z2), math.max(z1, z2) do self:set(x, y, z, name) end
      end
    end
  end
  return w
end

-- ----------------------------------------------------------------- the machine
function M.newMachine(opts)
  opts = opts or {}
  local m = {
    world = opts.world or M.newWorld(),
    files = {},            -- path -> content (committed on close only)
    dirs = { [""] = true },
    clock = 0,
    ops = 0,               -- operation counter for crash injection
    crash_at = nil,        -- operation number to crash on
    crash_phase = "before",-- "before" | "after"
    settings = {},
    boots = 0,
    id = opts.id or 1,
    gps_enabled = opts.gps or false,
    gps_origin = opts.gps_origin or { 0, 0, 0 },
    tick_cost = opts.tick_cost or 0.4,
    chat = {},
    turtle_state = {
      x = opts.x or 0, y = opts.y or 64, z = opts.z or 0, facing = opts.facing or 0,
      fuel = opts.fuel or 0, fuel_limit = opts.fuel_limit or 20000, need_fuel = true,
      slot = 1, inv = newInv(16), tool = not opts.no_tool,
    },
  }
  m.stats = { moves = 0, digs = 0, crashes = 0 }

  -- crash point: returns true when this call is the "after" crash
  local function opHook(kind)
    m.ops = m.ops + 1
    m.clock = m.clock + m.tick_cost
    if m.crash_at and m.ops == m.crash_at then
      m.crash_at = nil
      m.stats.crashes = m.stats.crashes + 1
      if m.crash_phase == "before" then error(M.CRASH, 0) end
      return true -- caller must raise after applying the effect
    end
    return false
  end
  m.opHook = opHook

  ---------------------------------------------------------------- inventory
  local function addItem(inv, name, count, startSlot)
    local left = count
    local order = {}
    for i = 0, inv.size - 1 do order[#order + 1] = ((startSlot or 1) - 1 + i) % inv.size + 1 end
    for _, i in ipairs(order) do -- top up existing stacks first
      local s = inv.slots[i]
      if s and s.name == name and s.count < 64 and left > 0 then
        local add = math.min(64 - s.count, left)
        s.count = s.count + add
        left = left - add
      end
    end
    for _, i in ipairs(order) do
      if left > 0 and not inv.slots[i] then
        local add = math.min(64, left)
        inv.slots[i] = { name = name, count = add }
        left = left - add
      end
    end
    return count - left
  end
  m.addItem = addItem

  ------------------------------------------------------------------ fs
  local function norm(p)
    local parts = {}
    for seg in tostring(p):gmatch("[^/]+") do
      if seg == ".." then parts[#parts] = nil elseif seg ~= "." then parts[#parts + 1] = seg end
    end
    return table.concat(parts, "/")
  end

  local function makeFs()
    local fsapi = {}
    function fsapi.combine(a, b) return norm(a .. "/" .. b) end
    function fsapi.exists(p) p = norm(p); return m.files[p] ~= nil or m.dirs[p] == true end
    function fsapi.isDir(p) return m.dirs[norm(p)] == true end
    function fsapi.makeDir(p)
      p = norm(p)
      local acc = ""
      for seg in p:gmatch("[^/]+") do
        acc = (acc == "") and seg or (acc .. "/" .. seg)
        m.dirs[acc] = true
      end
    end
    function fsapi.getSize(p) p = norm(p); return m.files[p] and #m.files[p] or 0 end
    function fsapi.getName(p) return norm(p):match("([^/]*)$") end
    function fsapi.getDir(p) return norm(p):match("^(.*)/[^/]*$") or "" end
    function fsapi.delete(p)
      p = norm(p)
      if opHook("fs.delete") then m.files[p] = nil; error(M.CRASH, 0) end
      m.files[p] = nil
      if m.dirs[p] then
        for f in pairs(m.files) do if f:sub(1, #p + 1) == p .. "/" then m.files[f] = nil end end
        m.dirs[p] = nil
      end
    end
    function fsapi.list(p)
      p = norm(p)
      local out, seen = {}, {}
      local prefix = p == "" and "" or (p .. "/")
      local function add(path)
        if path:sub(1, #prefix) == prefix and path ~= p then
          local rest = path:sub(#prefix + 1)
          local first = rest:match("^[^/]+")
          if first and not seen[first] then seen[first] = true; out[#out + 1] = first end
        end
      end
      for f in pairs(m.files) do add(f) end
      for d in pairs(m.dirs) do if d ~= "" then add(d) end end
      table.sort(out)
      return out
    end
    function fsapi.move(a, b)
      a, b = norm(a), norm(b)
      if opHook("fs.move") then error(M.CRASH, 0) end
      if m.files[b] then error("Destination exists", 2) end
      m.files[b], m.files[a] = m.files[a], nil
    end
    function fsapi.copy(a, b)
      a, b = norm(a), norm(b)
      m.files[b] = m.files[a]
    end
    function fsapi.open(p, mode)
      p = norm(p)
      if mode == "r" or mode == "rb" then
        local data = m.files[p]
        if not data then return nil, "No such file" end
        local pos = 1
        local h = {}
        function h.readAll() local s = data:sub(pos); pos = #data + 1; return s end
        function h.readLine()
          if pos > #data then return nil end
          local e = data:find("\n", pos, true)
          local line
          if e then line = data:sub(pos, e - 1); pos = e + 1 else line = data:sub(pos); pos = #data + 1 end
          return line
        end
        function h.close() end
        return h
      end
      -- write / append: file is created (and truncated for "w") right away;
      -- data only becomes visible when the handle is flushed or closed.
      if opHook("fs.open") then
        if mode == "w" or mode == "wb" then m.files[p] = "" end
        error(M.CRASH, 0)
      end
      if mode == "w" or mode == "wb" then m.files[p] = "" elseif not m.files[p] then m.files[p] = "" end
      fsapi.makeDir(fsapi.getDir(p))
      local buf = {}
      local h = {}
      function h.write(s)
        if opHook("fs.write") then error(M.CRASH, 0) end
        buf[#buf + 1] = tostring(s)
      end
      function h.writeLine(s) h.write(tostring(s) .. "\n") end
      function h.flush()
        m.files[p] = (m.files[p] or "") .. table.concat(buf)
        buf = {}
      end
      function h.close()
        local after = opHook("fs.close")
        local data = table.concat(buf)
        m.files[p] = (m.files[p] or "") .. data
        buf = {}
        if after then error(M.CRASH, 0) end
      end
      return h
    end
    return fsapi
  end

  -------------------------------------------------------------------- turtle
  local function pos() local t = m.turtle_state; return t.x, t.y, t.z end
  local function ahead(dir)
    local t = m.turtle_state
    if dir == "up" then return t.x, t.y + 1, t.z
    elseif dir == "down" then return t.x, t.y - 1, t.z
    elseif dir == "back" then return t.x - DX[t.facing], t.y, t.z - DZ[t.facing]
    else return t.x + DX[t.facing], t.y, t.z + DZ[t.facing] end
  end

  local function logop(op, x, y, z)
    local w = m.world
    w.log[#w.log + 1] = { op = op, x = x, y = y, z = z, tx = m.turtle_state.x,
      ty = m.turtle_state.y, tz = m.turtle_state.z }
  end

  local function makeTurtle()
    local T = {}
    local t = m.turtle_state

    local function finish(after, ...)
      if after then error(M.CRASH, 0) end
      return ...
    end

    local function move(dir)
      local after = opHook("move")
      if t.need_fuel and t.fuel <= 0 then return finish(after, false, "Out of fuel") end
      local x, y, z = ahead(dir)
      local b = m.world:get(x, y, z)
      if b and not LIQUID[b.name] then return finish(after, false, "Movement obstructed") end
      -- (entities ignored in the sim)
      t.x, t.y, t.z = x, y, z
      if t.need_fuel then t.fuel = t.fuel - 1 end
      m.stats.moves = m.stats.moves + 1
      logop("move", x, y, z)
      return finish(after, true)
    end
    function T.forward() return move("forward") end
    function T.back() return move("back") end
    function T.up() return move("up") end
    function T.down() return move("down") end
    function T.turnLeft()
      local after = opHook("turn")
      t.facing = (t.facing + 3) % 4
      return finish(after, true)
    end
    function T.turnRight()
      local after = opHook("turn")
      t.facing = (t.facing + 1) % 4
      return finish(after, true)
    end

    local function dig(dir)
      local after = opHook("dig")
      if not t.tool then return finish(after, false, "No tool to dig with") end
      local x, y, z = ahead(dir)
      local b = m.world:get(x, y, z)
      if not b then return finish(after, false, "Nothing to dig here") end
      if UNBREAKABLE[b.name] then return finish(after, false, "Unbreakable block detected") end
      if LIQUID[b.name] then return finish(after, false, "Nothing to dig here") end
      for _, c in ipairs(m.world.claims) do
        if x >= c[1] and x <= c[4] and y >= c[2] and y <= c[5] and z >= c[3] and z <= c[6] then
          return finish(after, false, "Cannot break protected block")
        end
      end
      logop("dig", x, y, z)
      m.world:set(x, y, z, nil)
      m.stats.digs = m.stats.digs + 1
      local drop = DROPS[b.name] or b.name
      if b.inv then -- a chest drops its contents too
        for _, s in pairs(b.inv.slots) do
          local n = addItem(t.inv, s.name, s.count, t.slot)
          if n < s.count then m.world.lost[#m.world.lost + 1] = { s.name, s.count - n } end
        end
      end
      local n = addItem(t.inv, drop, 1, t.slot)
      if n < 1 then m.world.lost[#m.world.lost + 1] = { drop, 1 } end
      return finish(after, true)
    end
    function T.dig() return dig("forward") end
    function T.digUp() return dig("up") end
    function T.digDown() return dig("down") end

    local function detect(dir)
      local after = opHook("detect")
      local b = m.world:get(ahead(dir))
      return finish(after, b ~= nil and not LIQUID[b.name])
    end
    function T.detect() return detect("forward") end
    function T.detectUp() return detect("up") end
    function T.detectDown() return detect("down") end

    local function inspect(dir)
      local after = opHook("inspect")
      local b = m.world:get(ahead(dir))
      if not b then return finish(after, false, "No block to inspect") end
      return finish(after, true, { name = b.name, state = {}, tags = {} })
    end
    function T.inspect() return inspect("forward") end
    function T.inspectUp() return inspect("up") end
    function T.inspectDown() return inspect("down") end

    local function place(dir)
      local after = opHook("place")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to place") end
      local x, y, z = ahead(dir)
      if m.world:get(x, y, z) then return finish(after, false, "Cannot place block here") end
      m.world:set(x, y, z, s.name)
      logop("place", x, y, z)
      s.count = s.count - 1
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, true)
    end
    function T.place() return place("forward") end
    function T.placeUp() return place("up") end
    function T.placeDown() return place("down") end

    local function drop(dir, count)
      local after = opHook("drop")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to drop") end
      count = math.min(count or s.count, s.count)
      local b = m.world:get(ahead(dir))
      if b and b.inv then
        local moved = addItem(b.inv, s.name, count, 1)
        if moved == 0 then return finish(after, false, "No space for items") end
        s.count = s.count - moved
        if s.count == 0 then t.inv.slots[t.slot] = nil end
        return finish(after, true)
      end
      -- dropped on the ground: lost to us
      m.world.lost[#m.world.lost + 1] = { s.name, count }
      s.count = s.count - count
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, true)
    end
    function T.drop(c) return drop("forward", c) end
    function T.dropUp(c) return drop("up", c) end
    function T.dropDown(c) return drop("down", c) end

    local function suck(dir, count)
      local after = opHook("suck")
      local b = m.world:get(ahead(dir))
      if not (b and b.inv) then return finish(after, false, "No items to take") end
      for i = 1, b.inv.size do
        local s = b.inv.slots[i]
        if s then
          local take = math.min(count or s.count, s.count)
          local moved = addItem(t.inv, s.name, take, t.slot)
          if moved > 0 then
            s.count = s.count - moved
            if s.count == 0 then b.inv.slots[i] = nil end
            return finish(after, true)
          end
        end
      end
      return finish(after, false, "No items to take")
    end
    function T.suck(c) return suck("forward", c) end
    function T.suckUp(c) return suck("up", c) end
    function T.suckDown(c) return suck("down", c) end

    function T.select(n) t.slot = n; return true end
    function T.getSelectedSlot() return t.slot end
    function T.getItemCount(n) local s = t.inv.slots[n or t.slot]; return s and s.count or 0 end
    function T.getItemSpace(n)
      local s = t.inv.slots[n or t.slot]
      return s and (64 - s.count) or 64
    end
    function T.getItemDetail(n)
      local s = t.inv.slots[n or t.slot]
      if not s then return nil end
      return { name = s.name, count = s.count }
    end
    function T.transferTo(dst, count)
      local s = t.inv.slots[t.slot]
      if not s then return false end
      local d = t.inv.slots[dst]
      count = count or s.count
      count = math.min(count, s.count)
      if d and d.name ~= s.name then return false end
      if not d then t.inv.slots[dst] = { name = s.name, count = 0 }; d = t.inv.slots[dst] end
      local mv = math.min(count, 64 - d.count)
      d.count = d.count + mv
      s.count = s.count - mv
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return mv > 0
    end
    function T.getFuelLevel() return t.need_fuel and t.fuel or "unlimited" end
    function T.getFuelLimit() return t.need_fuel and t.fuel_limit or "unlimited" end
    function T.refuel(count)
      local after = opHook("refuel")
      local s = t.inv.slots[t.slot]
      if not s then return finish(after, false, "No items to combust") end
      local per = FUEL[s.name]
      if not per then return finish(after, false, "Items not combustible") end
      count = math.min(count or s.count, s.count)
      local used = 0
      while used < count and t.fuel + per <= t.fuel_limit do
        t.fuel = t.fuel + per
        used = used + 1
      end
      s.count = s.count - used
      if s.name == "minecraft:lava_bucket" then addItem(t.inv, "minecraft:bucket", used, t.slot) end
      if s.count == 0 then t.inv.slots[t.slot] = nil end
      return finish(after, used > 0)
    end
    function T.craft() return false, "no crafting in sim" end
    return T
  end

  ------------------------------------------------------------- peripherals
  local SIDES = { front = "forward", back = "back", top = "up", bottom = "down" }
  local function makePeripheral()
    local P = {}
    local function target(side)
      local t = m.turtle_state
      local x, y, z
      if side == "front" or side == "top" or side == "bottom" or side == "back" then
        x, y, z = ahead(SIDES[side])
      elseif side == "left" then
        local f = (t.facing + 3) % 4; x, y, z = t.x + DX[f], t.y, t.z + DZ[f]
      elseif side == "right" then
        local f = (t.facing + 1) % 4; x, y, z = t.x + DX[f], t.y, t.z + DZ[f]
      else return nil end
      return m.world:get(x, y, z)
    end
    function P.getType(side)
      local b = target(side)
      if b and b.inv then return "minecraft:chest" end
      return nil
    end
    function P.isPresent(side) return P.getType(side) ~= nil end
    function P.getNames() return {} end
    function P.wrap(side)
      local b = target(side)
      if not (b and b.inv) then return nil end
      local o = {}
      function o.size() return b.inv.size end
      function o.list()
        local r = {}
        for i, s in pairs(b.inv.slots) do r[i] = { name = s.name, count = s.count } end
        return r
      end
      return o
    end
    return P
  end

  --------------------------------------------------------------- the boot
  local saved = {}
  local names = { "fs", "turtle", "os", "peripheral", "gps", "settings", "textutils", "sleep" }

  local function makeOs()
    local o = {}
    function o.getComputerID() return m.id end
    function o.getComputerLabel() return "turtle" .. m.id end
    function o.clock() return m.clock end
    function o.epoch() return math.floor(m.clock * 1000) end
    function o.time() return (m.clock / 50) % 24 end
    function o.day() return 1 + math.floor(m.clock / 1200) end
    function o.sleep(s) m.clock = m.clock + (s or 0) end
    function o.shutdown() error({ sim_shutdown = true }, 0) end
    function o.reboot() error({ sim_reboot = true }, 0) end
    function o.pullEvent() error("pullEvent not available in sim", 2) end
    function o.queueEvent() end
    return o
  end

  function m:install()
    for _, n in ipairs(names) do saved[n] = _G[n] end
    _G.fs = makeFs()
    _G.turtle = makeTurtle()
    _G.os = makeOs()
    _G.peripheral = makePeripheral()
    _G.gps = {
      locate = function()
        if not m.gps_enabled then return nil end
        local t = m.turtle_state
        local o = m.gps_origin
        return t.x + o[1], t.y + o[2], t.z + o[3]
      end,
    }
    _G.settings = {
      get = function(k, d) local v = m.settings[k]; if v == nil then return d end; return v end,
      set = function(k, v) m.settings[k] = v end,
      save = function() return true end,
    }
    _G.textutils = {
      serialise = function(v) return require("colony.lib.store").serialise(v) end,
    }
    _G.sleep = function(s) m.clock = m.clock + (s or 0) end
  end

  function m:uninstall()
    for _, n in ipairs(names) do _G[n] = saved[n] end
    for k in pairs(package.loaded) do
      if k:match("^colony") then package.loaded[k] = nil end
    end
  end

  -- run fn as one "boot". Returns ok, err. err == CRASH for an injected crash.
  function m:boot(fn)
    self.boots = self.boots + 1
    local realos = os
    for k in pairs(package.loaded) do
      if k:match("^colony") then package.loaded[k] = nil end
    end
    self:install()
    local ok, err = pcall(fn)
    self:uninstall()
    _G.os = realos
    return ok, err
  end

  -- true physical state, for test assertions
  function m:truth()
    local t = self.turtle_state
    return { x = t.x, y = t.y, z = t.z, facing = t.facing, fuel = t.fuel }
  end

  return m
end

return M
