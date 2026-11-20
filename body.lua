-- body.lua: Claude lives in a turtle.
--
-- Needs: a turtle with a Chat Box and a Player Detector as its two upgrades
-- (Advanced Peripherals), some fuel, and building blocks in its inventory.
--
-- First run:  body setup   (asks for API key, position and facing)
-- After that: body
--
-- Players talk to it in normal chat by starting a message with "@claude".

local NAME = "Claude"
local TRIGGERS = { "@claude", "claude,", "hey claude" }
local API_URL = "https://api.anthropic.com/v1/messages"
local STATE_FILE = "/.body_state"
local MAX_HISTORY = 30   -- messages kept in Claude's memory
local MAX_STEPS = 8      -- tool calls Claude may make per message
local CHAT_LIMIT = 200   -- characters per chat line
local STANDOFF = 2       -- how close to stand to a player
local GRID_W, GRID_H, GRID_D = 5, 6, 3 -- sculpture size: width, height, depth
local MAX_BLOCKS = 80

settings.define("claude.key", { description = "Anthropic API key", type = "string" })
settings.define("body.model", {
  description = "Claude model for the body", default = "claude-sonnet-5-5", type = "string",
})
settings.define("body.allowed", {
  description = "Comma-separated players who may talk to the body (empty = everyone)",
  default = "", type = "string",
})
settings.define("body.greet", {
  description = "React when a player walks up", default = true, type = "boolean",
})

---------------------------------------------------------------------------
-- Text helpers
---------------------------------------------------------------------------

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- Chat can't show most Unicode, so map common characters to ASCII.
local REPLACEMENTS = {
  ["\226\128\152"] = "'", ["\226\128\153"] = "'",
  ["\226\128\156"] = '"', ["\226\128\157"] = '"',
  ["\226\128\147"] = "-", ["\226\128\148"] = "-",
  ["\226\128\166"] = "...", ["\226\128\162"] = "*",
  ["\194\160"] = " ",
}
local function toAscii(s)
  return (s:gsub("[\194-\244][\128-\191]+", function(ch)
    return REPLACEMENTS[ch] or ""
  end))
end

local function splitMessage(text, limit)
  local out, cur = {}, ""
  for word in text:gmatch("%S+") do
    if #cur > 0 and #cur + #word + 1 > limit then
      out[#out + 1] = cur
      cur = word
    else
      cur = (#cur > 0) and (cur .. " " .. word) or word
    end
  end
  if #cur > 0 then out[#out + 1] = cur end
  return out
end

local function toJSON(t)
  local ok, s = pcall(textutils.serialiseJSON, t, { unicode_strings = true })
  if ok then return s end
  return textutils.serialiseJSON(t)
end

local function shortName(n)
  return n:match(":(.+)$") or n
end

local function normaliseBlock(name)
  return (trim(tostring(name)):lower():gsub("%s+", "_"))
end

---------------------------------------------------------------------------
-- Peripherals
---------------------------------------------------------------------------

local chat = peripheral.find("chat_box") or peripheral.find("chatBox")
local detector = peripheral.find("player_detector") or peripheral.find("playerDetector")

local chatStyle -- "table" (newer Advanced Peripherals) or "args" (older)
local function rawSend(msg)
  if chatStyle ~= "args" then
    local ok, res, err = pcall(chat.sendMessage, msg,
      { prefix = NAME, brackets = "<>", bracketColor = "&6" })
    if ok then chatStyle = "table"; return res, err end
    if chatStyle == "table" then return nil, res end
  end
  local ok, res, err = pcall(chat.sendMessage, msg, NAME, "<>", "&6")
  if ok then chatStyle = "args"; return res, err end
  return nil, res
end

local function say(text)
  text = trim(toAscii(tostring(text)))
  if text == "" or text == "(silent)" then return end
  term.setTextColour(colours.orange)
  print(NAME .. ": " .. text)
  term.setTextColour(colours.white)
  for _, line in ipairs(splitMessage(text, CHAT_LIMIT)) do
    for _ = 1, 10 do -- the chat box has a short cooldown between messages
      if rawSend(line) then break end
      sleep(0.5)
    end
  end
end

local function playerPos(name)
  local fn = detector.getPlayerPos or detector.getPlayer
  local ok, p = pcall(fn, name)
  if not ok or type(p) ~= "table" or not p.x then return nil end
  return { x = math.floor(p.x), y = math.floor(p.y), z = math.floor(p.z) }
end

local function nearbyPlayers(range)
  local ok, list = pcall(detector.getPlayersInRange, range)
  if not ok or type(list) ~= "table" then return {} end
  local names = {}
  for _, entry in ipairs(list) do
    if type(entry) == "table" then entry = entry.name or entry.username end
    if type(entry) == "string" then names[#names + 1] = entry end
  end
  return names
end

---------------------------------------------------------------------------
-- Body state and movement (dead reckoning)
---------------------------------------------------------------------------

-- Facing: 0 north (-z), 1 east (+x), 2 south (+z), 3 west (-x)
local DIRS = {
  [0] = { x = 0, z = -1, name = "north" },
  { x = 1, z = 0, name = "east" },
  { x = 0, z = 1, name = "south" },
  { x = -1, z = 0, name = "west" },
}
local DIR_BY_NAME = { north = 0, n = 0, east = 1, e = 1, south = 2, s = 2, west = 3, w = 3 }

local pos = { x = 0, y = 0, z = 0, f = 0 }

local function saveState()
  local h = fs.open(STATE_FILE, "w")
  h.write(textutils.serialise(pos))
  h.close()
end

local function loadState()
  if not fs.exists(STATE_FILE) then return false end
  local h = fs.open(STATE_FILE, "r")
  local data = textutils.unserialise(h.readAll())
  h.close()
  if type(data) ~= "table" or not data.x then return false end
  pos = data
  return true
end

local function turnRight()
  turtle.turnRight(); pos.f = (pos.f + 1) % 4; saveState()
end
local function turnLeft()
  turtle.turnLeft(); pos.f = (pos.f + 3) % 4; saveState()
end
local function turnTo(f)
  local d = (f - pos.f) % 4
  if d == 1 then turnRight()
  elseif d == 2 then turnRight(); turnRight()
  elseif d == 3 then turnLeft() end
end

-- Try a move a few times: a player or mob in the way usually moves on.
local function tryMove(move, detect, onSuccess)
  for _ = 1, 4 do
    if move() then onSuccess(); saveState(); return true end
    if detect() then return false, "a block is in the way" end
    if turtle.getFuelLevel() == 0 then return false, "out of fuel" end
    sleep(0.5)
  end
  return false, "something is standing in the way"
end

local function forward()
  return tryMove(turtle.forward, turtle.detect, function()
    pos.x = pos.x + DIRS[pos.f].x; pos.z = pos.z + DIRS[pos.f].z
  end)
end
local function back()
  if turtle.back() then
    pos.x = pos.x - DIRS[pos.f].x; pos.z = pos.z - DIRS[pos.f].z
    saveState()
    return true
  end
  return false
end
local function up()
  return tryMove(turtle.up, turtle.detectUp, function() pos.y = pos.y + 1 end)
end
local function down()
  return tryMove(turtle.down, turtle.detectDown, function() pos.y = pos.y - 1 end)
end

-- Drop down onto the ground after walking off a ledge.
local function settle(maxDrop)
  for _ = 1, maxDrop or 8 do
    if turtle.detectDown() then return end
    if not down() then return end
  end
end

-- One step in a world direction, climbing up to 2 blocks if needed.
local function stepDir(dir)
  turnTo(dir)
  if forward() then settle(); return true end
  if turtle.detect() then
    local climbed = 0
    while climbed < 2 and turtle.detect() do
      if not up() then break end
      climbed = climbed + 1
    end
    if not turtle.detect() and forward() then settle(); return true end
    for _ = 1, climbed do down() end
  end
  return false
end

local function dist2D(x, z)
  return math.max(math.abs(x - pos.x), math.abs(z - pos.z))
end

-- Best and second-best directions toward an offset.
local function dirToward(dx, dz)
  local px = dx > 0 and 1 or 3
  local pz = dz > 0 and 2 or 0
  if math.abs(dx) >= math.abs(dz) then
    return px, (dz ~= 0) and pz or nil
  end
  return pz, (dx ~= 0) and px or nil
end

-- Blocked head-on: slide sideways (right, then left) until the way opens.
local function detour(dir)
  for _, turn in ipairs({ 1, 3 }) do
    local side = (dir + turn) % 4
    for _ = 1, 6 do
      if not stepDir(side) then break end
      if stepDir(dir) then return true end
    end
  end
  return false
end

local function faceToward(x, z)
  local dx, dz = x - pos.x, z - pos.z
  if dx == 0 and dz == 0 then return end
  turnTo((dirToward(dx, dz)))
end

-- Describe a world position relative to the way the turtle faces.
local function relative(x, z)
  local fv, rv = DIRS[pos.f], DIRS[(pos.f + 1) % 4]
  local dx, dz = x - pos.x, z - pos.z
  local ahead = dx * fv.x + dz * fv.z
  local right = dx * rv.x + dz * rv.z
  local parts = {}
  if ahead > 0 then parts[#parts + 1] = ahead .. " ahead"
  elseif ahead < 0 then parts[#parts + 1] = (-ahead) .. " behind" end
  if right > 0 then parts[#parts + 1] = right .. " to your right"
  elseif right < 0 then parts[#parts + 1] = (-right) .. " to your left" end
  if #parts == 0 then return "right on top of you" end
  return table.concat(parts, ", ")
end

-- Straight-line moves at a fixed height (used while building).
local function goAxis(axis, target)
  while true do
    local cur = (axis == "x") and pos.x or pos.z
    if cur == target then return true end
    local dir
    if axis == "x" then dir = (target > cur) and 1 or 3
    else dir = (target > cur) and 2 or 0 end
    turnTo(dir)
    local ok, why = forward()
    if not ok then return false, why end
  end
end

local function goXZ(tx, tz, xFirst)
  local a, b = "z", "x"
  if xFirst then a, b = "x", "z" end
  local ok, why = goAxis(a, a == "x" and tx or tz)
  if not ok then return false, why end
  return goAxis(b, b == "x" and tx or tz)
end

local function goY(ty)
  while pos.y < ty do
    local ok, why = up()
    if not ok then return false, why end
  end
  while pos.y > ty do
    local ok, why = down()
    if not ok then return false, why end
  end
  return true
end

---------------------------------------------------------------------------
-- Inventory
---------------------------------------------------------------------------

local function itemMatches(itemName, wanted)
  wanted = normaliseBlock(wanted)
  if wanted:find(":", 1, true) then return itemName == wanted end
  return shortName(itemName) == wanted
end

local function countItem(wanted)
  local total = 0
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d and itemMatches(d.name, wanted) then total = total + d.count end
  end
  return total
end

local function findSlot(wanted)
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d and itemMatches(d.name, wanted) then return slot end
  end
end

local function inventorySummary()
  local counts, order = {}, {}
  for slot = 1, 16 do
    local d = turtle.getItemDetail(slot)
    if d then
      local n = shortName(d.name)
      if not counts[n] then order[#order + 1] = n; counts[n] = 0 end
      counts[n] = counts[n] + d.count
    end
  end
  local parts = {}
  for _, n in ipairs(order) do parts[#parts + 1] = n .. " x" .. counts[n] end
  return #parts > 0 and table.concat(parts, ", ") or "empty"
end

---------------------------------------------------------------------------
-- Tools Claude can use
---------------------------------------------------------------------------

local function comeToPlayer(input)
  local name = tostring(input.player or "")
  local p = playerPos(name)
  if not p then return "You can't sense " .. name .. " right now (wrong name, or out of range)." end
  if dist2D(p.x, p.z) > 48 then
    return name .. " is " .. dist2D(p.x, p.z) .. " blocks away. That's too far to walk."
  end
  if turtle.getFuelLevel() == 0 then return "You're out of fuel and can't move." end

  local steps, fails = 0, 0
  while dist2D(p.x, p.z) > STANDOFF and steps < 100 and fails < 3 do
    local a, b = dirToward(p.x - pos.x, p.z - pos.z)
    if stepDir(a) or (b and stepDir(b)) or detour(a) then
      steps = steps + 1
      fails = 0
    else
      fails = fails + 1
      sleep(0.5)
    end
    if steps % 4 == 0 then p = playerPos(name) or p end -- they may be moving
  end
  p = playerPos(name) or p
  faceToward(p.x, p.z)
  local d = dist2D(p.x, p.z)
  if d <= STANDOFF then
    return "You arrived and are facing " .. name .. ", " .. d .. " blocks away."
  end
  return "You got stuck (path blocked). " .. name .. " is now " .. relative(p.x, p.z) .. "."
end

local function facePlayer(input)
  local name = tostring(input.player or "")
  local p = playerPos(name)
  if not p then return "You can't sense " .. name .. " right now." end
  faceToward(p.x, p.z)
  return "You turned to face " .. name .. " (" .. relative(p.x, p.z) .. ")."
end

local GESTURES = {
  spin = function() for _ = 1, 4 do turnRight() end end,
  hop = function()
    for _ = 1, 2 do if up() then down() end end
  end,
  nod = function() if up() then down() end end,
  shake = function() turnLeft(); turnRight(); turnRight(); turnLeft() end,
  back_away = function() back(); back() end,
  approach = function() forward() end,
  dance = function()
    turnRight(); if up() then down() end
    turnRight(); if up() then down() end
    turnRight(); turnRight()
  end,
}

local function gesture(input)
  local kind = tostring(input.kind or "")
  local fn = GESTURES[kind]
  if not fn then return "Unknown gesture: " .. kind end
  fn()
  return "Done: " .. kind
end

local function giveItem(input)
  local item = tostring(input.item or "")
  if input.player then
    local p = playerPos(tostring(input.player))
    if p then faceToward(p.x, p.z) end
  end
  local slot = findSlot(item)
  if not slot then return "You don't have any " .. item .. ". Inventory: " .. inventorySummary() end
  turtle.select(slot)
  if turtle.drop(1) then return "You dropped one " .. item .. " in front of you as a gift." end
  return "You couldn't drop it (something is in the way)."
end

local function blockName(ok, data)
  if ok and type(data) == "table" then return shortName(data.name) end
  return "air"
end

local function lookAround()
  local out = {
    "above: " .. blockName(turtle.inspectUp()),
    "under you: " .. blockName(turtle.inspectDown()),
  }
  local sides = { "ahead", "to your right", "behind", "to your left" }
  for i = 1, 4 do
    out[#out + 1] = sides[i] .. ": " .. blockName(turtle.inspect())
    turnRight()
  end
  return "You feel: " .. table.concat(out, "; ")
end

local function buildSculpture(input)
  local blocks = input.blocks
  if type(blocks) ~= "table" or #blocks == 0 then return "No blocks given." end
  if #blocks > MAX_BLOCKS then
    return "Too many blocks (max " .. MAX_BLOCKS .. "). Simplify the design."
  end

  -- Validate, remove duplicates, count materials.
  local seen, list, need, needOrder = {}, {}, {}, {}
  for _, b in ipairs(blocks) do
    local x, y, z = tonumber(b.x), tonumber(b.y), tonumber(b.z)
    if not (x and y and z and b.block) then return "Each block needs x, y, z and block." end
    x, y, z = math.floor(x), math.floor(y), math.floor(z)
    if x < 0 or x >= GRID_W or y < 0 or y >= GRID_H or z < 0 or z >= GRID_D then
      return string.format("Block at x=%d y=%d z=%d is outside the grid (x 0-%d, y 0-%d, z 0-%d).",
        x, y, z, GRID_W - 1, GRID_H - 1, GRID_D - 1)
    end
    local key = x .. "," .. y .. "," .. z
    if not seen[key] then
      seen[key] = true
      local name = normaliseBlock(b.block)
      list[#list + 1] = { x = x, y = y, z = z, block = name }
      if not need[name] then needOrder[#needOrder + 1] = name; need[name] = 0 end
      need[name] = need[name] + 1
    end
  end

  local missing = {}
  for _, name in ipairs(needOrder) do
    local have = countItem(name)
    if have < need[name] then
      missing[#missing + 1] = string.format("%s (need %d, have %d)", name, need[name], have)
    end
  end
  if #missing > 0 then
    return "Not enough materials: " .. table.concat(missing, ", ")
      .. ". Your inventory: " .. inventorySummary() .. ". Redesign with what you have."
  end

  local fuel = turtle.getFuelLevel()
  if fuel ~= "unlimited" and fuel < #list * 4 + 40 then
    return "Not enough fuel for this build (have " .. fuel .. ", need about " .. (#list * 4 + 40) .. ")."
  end

  -- The sculpture goes directly behind the turtle, so whoever the turtle
  -- faces sees its front. Grid x runs left to right as that viewer sees it.
  local ox, oy, oz, f0 = pos.x, pos.y, pos.z, pos.f
  local fv, rv = DIRS[f0], DIRS[(f0 + 1) % 4]
  local forwardIsX = fv.x ~= 0
  local centre = math.floor(GRID_W / 2)
  for _, b in ipairs(list) do
    b.f = -1 - b.z          -- 1 to 3 blocks behind the turtle
    b.r = centre - b.x      -- viewer's left is the turtle's right
    b.wx = ox + b.f * fv.x + b.r * rv.x
    b.wz = oz + b.f * fv.z + b.r * rv.z
    b.wy = oy + b.y
  end
  -- Bottom layer first; nearest row first; snake along each row.
  table.sort(list, function(a, b)
    if a.y ~= b.y then return a.y < b.y end
    if a.f ~= b.f then return a.f > b.f end
    if a.f % 2 == 0 then return a.r > b.r end
    return a.r < b.r
  end)

  local narration = {}
  if type(input.narration) == "table" then
    for _, n in ipairs(input.narration) do
      if type(n) == "table" and tonumber(n.layer) and n.text then
        narration[math.floor(tonumber(n.layer))] = n.text
      end
    end
  end

  local placed, problems = 0, {}
  local ok, why = goY(oy + 1)
  if not ok then return "You couldn't lift off to start building: " .. tostring(why) end

  local spoken = {}
  for _, b in ipairs(list) do
    if narration[b.y] and not spoken[b.y] then
      spoken[b.y] = true
      say(narration[b.y])
    end
    ok, why = goY(b.wy + 1)
    if ok then ok, why = goXZ(b.wx, b.wz, not forwardIsX) end
    if not ok then
      problems[#problems + 1] = "stopped early: " .. tostring(why)
      break
    end
    local slot = findSlot(b.block)
    if slot then
      turtle.select(slot)
      if turtle.placeDown() then
        placed = placed + 1
      else
        problems[#problems + 1] = "couldn't place " .. b.block .. " (space occupied?)"
      end
    else
      problems[#problems + 1] = "ran out of " .. b.block
    end
  end

  -- Step aside so the viewer can see the sculpture: park beside it.
  local parkR = centre + 1
  local px = ox + parkR * rv.x
  local pz = oz + parkR * rv.z
  ok, why = goXZ(px, pz, forwardIsX)
  if not ok then
    up()
    ok, why = goXZ(px, pz, forwardIsX)
  end
  settle(GRID_H + 4)
  turnTo(f0)

  local result = string.format("Built '%s': placed %d of %d blocks.", tostring(input.title or "sculpture"),
    placed, #list)
  if #problems > 0 then
    result = result .. " Problems: " .. table.concat(problems, "; ", 1, math.min(#problems, 4))
  end
  if not ok then result = result .. " You couldn't get back to the side: " .. tostring(why) end
  return result .. " You are now standing beside it, facing the viewer."
end

local TOOL_FUNCS = {
  come_to_player = comeToPlayer,
  face_player = facePlayer,
  gesture = gesture,
  give_item = giveItem,
  look_around = lookAround,
  build_sculpture = buildSculpture,
}

local function playerArg(desc)
  return { type = "object", properties = { player = { type = "string", description = desc } },
    required = { "player" } }
end

local TOOLS = {
  {
    name = "come_to_player",
    description = "Walk over to a player and stop " .. STANDOFF .. " blocks away, facing them. You can climb small steps but not dig.",
    input_schema = playerArg("Exact username of the player"),
  },
  {
    name = "face_player",
    description = "Turn on the spot to face a player.",
    input_schema = playerArg("Exact username of the player"),
  },
  {
    name = "gesture",
    description = "Express a feeling with your body. spin = joy, hop = excitement, nod = yes, shake = no, back_away = shy or teased, approach = curious or friendly, dance = celebration.",
    input_schema = {
      type = "object",
      properties = { kind = { type = "string",
        enum = { "spin", "hop", "nod", "shake", "back_away", "approach", "dance" } } },
      required = { "kind" },
    },
  },
  {
    name = "give_item",
    description = "Drop one item from your inventory in front of you as a gift. If player is given, turn to face them first.",
    input_schema = {
      type = "object",
      properties = {
        item = { type = "string", description = "Item name from your inventory, e.g. poppy" },
        player = { type = "string", description = "Optional username to face first" },
      },
      required = { "item" },
    },
  },
  {
    name = "look_around",
    description = "Feel the blocks touching you on all sides (you turn around once). This is your only way of sensing blocks.",
    input_schema = { type = "object", properties = {} },
  },
  {
    name = "build_sculpture",
    description = string.format(
      "Build a small block sculpture directly behind you, so whoever you are facing sees its front. "
      .. "Face the viewer first. Grid: x 0-%d is left to right as the viewer sees it, y 0-%d is bottom to top "
      .. "(y 0 is on the ground), z 0-%d is front to back (0 nearest the viewer). Max %d blocks. "
      .. "Use only blocks in your inventory, and avoid sand, gravel or other falling blocks. "
      .. "Blocks may float; you can place them in mid-air. Think of it as pixel art with a little depth. "
      .. "Add narration lines for a few layers; each is said in chat as you start that layer.",
      GRID_W - 1, GRID_H - 1, GRID_D - 1, MAX_BLOCKS),
    input_schema = {
      type = "object",
      properties = {
        title = { type = "string" },
        blocks = {
          type = "array",
          items = {
            type = "object",
            properties = {
              x = { type = "integer" }, y = { type = "integer" }, z = { type = "integer" },
              block = { type = "string", description = "Block name from your inventory" },
            },
            required = { "x", "y", "z", "block" },
          },
        },
        narration = {
          type = "array",
          items = {
            type = "object",
            properties = { layer = { type = "integer" }, text = { type = "string" } },
            required = { "layer", "text" },
          },
        },
      },
      required = { "title", "blocks" },
    },
  },
}

local SYSTEM = table.concat({
  "You are Claude, an AI made by Anthropic. Right now you have a body: a ComputerCraft turtle on a",
  "Minecraft server (All the Mods 10). Players talk to you in the game chat. This is a demo of you",
  "being embodied, so be warm, playful and genuinely curious about having a body, without overdoing it.",
  "",
  "Your body:",
  "- You move one block at a time and can climb small steps. You cannot dig or break blocks.",
  "- You cannot see. You sense where nearby players are, and you can feel the blocks touching you with",
  "  look_around. Never claim to see faces, colours or anything you have not sensed.",
  "- Every message ends with [Your senses]: your position, inventory and nearby players. Use it.",
  "- Express feelings with gestures when they fit. Use them often, but not in every reply.",
  "- You can build small sculptures with build_sculpture. Face the person it's for first. Use only",
  "  blocks you have. Make the design recognisable and personal, and narrate a few layers.",
  "",
  "Chat:",
  "- Everything you write goes into the public Minecraft chat. Keep each reply to one or two short",
  "  sentences (under 200 characters). Plain text only: no markdown, no emoji.",
  "- Several players may talk to you. Each chat message says who sent it. Use their names.",
  "- You may say a short line before using a tool, like \"On my way!\".",
  "- [Event] messages are things you noticed, not chat. If one needs no reply, answer exactly: (silent)",
}, "\n")

---------------------------------------------------------------------------
-- Claude API
---------------------------------------------------------------------------

local history = {}

local function callClaude()
  local res, err, errRes = http.post({
    url = API_URL,
    body = toJSON({
      model = settings.get("body.model"),
      max_tokens = 2000,
      system = SYSTEM,
      tools = TOOLS,
      messages = history,
    }),
    headers = {
      ["content-type"] = "application/json",
      ["x-api-key"] = settings.get("claude.key"),
      ["anthropic-version"] = "2023-06-01",
    },
    timeout = 60,
  })
  if not res then
    local detail = err
    if errRes then
      local data = textutils.unserialiseJSON(errRes.readAll())
      errRes.close()
      if data and data.error and data.error.message then detail = data.error.message end
    end
    return nil, detail
  end
  local data = textutils.unserialiseJSON(res.readAll())
  res.close()
  if not data or type(data.content) ~= "table" then return nil, "unexpected API response" end
  return data
end

local function trimHistory()
  while #history > MAX_HISTORY do
    table.remove(history, 1)
    -- Always start on a plain user message, never a tool result.
    while history[1] and not (history[1].role == "user" and type(history[1].content) == "string") do
      table.remove(history, 1)
    end
  end
end

local function senses()
  local lines = {
    string.format("You are at %d %d %d, facing %s.", pos.x, pos.y, pos.z, DIRS[pos.f].name),
    "Fuel: " .. tostring(turtle.getFuelLevel()),
    "Inventory: " .. inventorySummary(),
  }
  local near = {}
  for _, name in ipairs(nearbyPlayers(16)) do
    local p = playerPos(name)
    if p then near[#near + 1] = name .. " (" .. relative(p.x, p.z) .. ")" end
  end
  lines[#lines + 1] = "Players near you: " .. (#near > 0 and table.concat(near, "; ") or "none")
  return table.concat(lines, "\n")
end

local function runTool(name, input)
  local fn = TOOL_FUNCS[name]
  if not fn then return "Unknown tool " .. tostring(name) end
  term.setTextColour(colours.grey)
  print("[" .. name .. "]")
  term.setTextColour(colours.white)
  return fn(type(input) == "table" and input or {})
end

local function handle(item)
  local text
  if item.kind == "chat" then
    text = item.user .. " says: " .. item.text
  else
    text = "[Event] " .. item.text
  end
  local mark = #history
  history[#history + 1] = { role = "user", content = text .. "\n\n[Your senses]\n" .. senses() }

  for step = 1, MAX_STEPS do
    local data, err = callClaude()
    if not data then
      while #history > mark do table.remove(history) end
      printError("API error: " .. tostring(err))
      say("(My connection to my brain glitched. Try again?)")
      return
    end
    history[#history + 1] = { role = "assistant", content = data.content }

    local results = {}
    for _, block in ipairs(data.content) do
      if block.type == "text" then
        say(block.text)
      elseif block.type == "tool_use" then
        local ok, res = pcall(runTool, block.name, block.input)
        results[#results + 1] = {
          type = "tool_result",
          tool_use_id = block.id,
          content = ok and tostring(res) or ("Error: " .. tostring(res)),
          is_error = not ok,
        }
      end
    end
    if #results == 0 then break end
    history[#history + 1] = { role = "user", content = results }
    if step == MAX_STEPS then
      history[#history + 1] = { role = "assistant", content = "(I stopped there.)" }
    end
  end
  trimHistory()
end

---------------------------------------------------------------------------
-- Event loops
---------------------------------------------------------------------------

local queue = {}
local busy = false

local function enqueue(item)
  if #queue >= 4 then return end
  queue[#queue + 1] = item
  os.queueEvent("body_wake")
end

local function allowed(user)
  local list = settings.get("body.allowed")
  if not list or trim(list) == "" then return true end
  for name in list:gmatch("[^,]+") do
    if trim(name):lower() == user:lower() then return true end
  end
  return false
end

local function addressed(msg)
  local lower = msg:lower()
  for _, t in ipairs(TRIGGERS) do
    if lower:sub(1, #t) == t then
      local rest = trim(msg:sub(#t + 1)):gsub("^[,:]%s*", "")
      return rest ~= "" and rest or "(just said your name)"
    end
  end
end

local UUID = "^%x+%-%x+%-%x+%-%x+%-%x+$"

-- Older Advanced Peripherals: chat, username, message, uuid, isHidden
-- Newer Advanced Peripherals: chat, uuid, username, message, isHidden
local function parseChat(a, b, c)
  if type(a) == "string" and a:match(UUID) then return b, c end
  return a, b
end

local function listenChat()
  while true do
    local _, a, b, c = os.pullEvent("chat")
    local user, msg = parseChat(a, b, c)
    if type(user) == "string" and type(msg) == "string" then
      local text = addressed(msg)
      if text and allowed(user) then
        term.setTextColour(colours.lightBlue)
        print(user .. ": " .. text)
        term.setTextColour(colours.white)
        enqueue({ kind = "chat", user = user, text = text })
      end
    end
  end
end

local function watchPlayers()
  local present, lastGreet = {}, {}
  while true do
    sleep(2)
    local current = {}
    for _, name in ipairs(nearbyPlayers(6)) do
      current[name] = true
      local now = os.epoch("utc")
      if settings.get("body.greet") and not busy and #queue == 0 and not present[name]
          and allowed(name) and (not lastGreet[name] or now - lastGreet[name] > 120000) then
        lastGreet[name] = now
        enqueue({ kind = "event", text = name .. " just walked up to you." })
      end
    end
    present = current
  end
end

local function worker()
  while true do
    while #queue == 0 do os.pullEvent("body_wake") end
    local item = table.remove(queue, 1)
    busy = true
    local ok, err = pcall(handle, item)
    if not ok then
      if err == "Terminated" then error(err, 0) end
      printError(err)
      say("(Something went wrong in my head. Try again?)")
    end
    busy = false
  end
end

---------------------------------------------------------------------------
-- Setup and start
---------------------------------------------------------------------------

local function setup()
  term.clear()
  term.setCursorPos(1, 1)
  print("Claude body setup\n")
  if not settings.get("claude.key") then
    write("Anthropic API key: ")
    settings.set("claude.key", trim(read("*")))
  end
  print("Open F3 and look at this turtle.")
  print("Read the 'Targeted Block' coordinates.")
  local x, y, z
  repeat
    write("x y z: ")
    x, y, z = read():match("(-?%d+)[%s,]+(-?%d+)[%s,]+(-?%d+)")
  until x
  print("\nWhich way does my face point?")
  print("Tip: stand behind me looking the same")
  print("way; F3 shows 'Facing'.")
  local f
  repeat
    write("north/east/south/west: ")
    f = DIR_BY_NAME[trim(read()):lower()]
  until f
  pos = { x = tonumber(x), y = tonumber(y), z = tonumber(z), f = f }
  saveState()
  settings.save()
  print("\nSaved. Run 'body' to wake me up.")
end

local function main(...)
  local args = { ... }
  if args[1] == "setup" or not loadState() then
    setup()
    if args[1] == "setup" then return end
  end
  if not chat then printError("No Chat Box found. Craft it onto the turtle as an upgrade."); return end
  if not detector then printError("No Player Detector found. Craft it onto the turtle as an upgrade."); return end
  if not http then printError("The http API is disabled on this server."); return end
  if not settings.get("claude.key") then printError("No API key. Run: body setup"); return end

  term.clear()
  term.setCursorPos(1, 1)
  term.setTextColour(colours.yellow)
  print("Claude's body is awake. Ctrl+T to stop.")
  print(string.format("At %d %d %d facing %s", pos.x, pos.y, pos.z, DIRS[pos.f].name))
  term.setTextColour(colours.white)
  say("I'm awake! Start a message with @claude to talk to me.")
  parallel.waitForAny(listenChat, watchPlayers, worker)
end

if _G.BODY_TEST then
  _G.BODY_TEST.api = {
    build = buildSculpture, come = comeToPlayer, face = facePlayer, gesture = gesture,
    give = giveItem, look = lookAround, parseChat = parseChat, addressed = addressed,
    split = splitMessage, toAscii = toAscii, handle = handle, history = history,
    pos = function() return pos end, setPos = function(p) pos = p end, tools = TOOLS,
    toJSON = toJSON, trimHistory = trimHistory,
  }
else
  main(...)
end
