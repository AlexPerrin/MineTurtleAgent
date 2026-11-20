-- learner.lua: a blank-slate Claude that learns from one teacher.
--
-- Claude starts knowing nothing about its body or surroundings and finds out
-- by writing and running Lua with full access to this computer, plus the web.
-- It only listens to its owner (default: owlfrak).
--
-- Needs: a computer or turtle with a Chat Box (Advanced Peripherals).
-- Start: learner
-- Talk:  @learner <message>     Interrupt: @learner stop
-- Settings: learner.name, learner.owner, learner.model, learner.max_steps

local API_URL = "https://api.anthropic.com/v1/messages"
local SKILL_DIR = "/learned"
local MEMORY_FILE = "/learner_memory.txt"
local OUTPUT_LIMIT = 12000 -- characters of run_lua output sent back to Claude
local MAX_HISTORY = 30
local CHAT_LIMIT = 200

settings.define("claude.key", { description = "Anthropic API key", type = "string" })
settings.define("learner.owner", {
  description = "The only player Claude takes instructions from", default = "owlfrak", type = "string",
})
settings.define("learner.model", {
  description = "Claude model", default = "claude-sonnet-5-5", type = "string",
})
settings.define("learner.max_steps", {
  description = "Tool calls per message before Claude pauses (controls API cost)", default = 25, type = "number",
})

settings.define("learner.name", {
  description = "Name shown in chat; players talk to it with @<name>", default = "Learner", type = "string",
})

local function owner() return settings.get("learner.owner") end
local function chatName() return settings.get("learner.name") end
local function trigger() return "@" .. chatName():lower():gsub("%s+", "") end

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local REPLACEMENTS = {
  ["\226\128\152"] = "'", ["\226\128\153"] = "'",
  ["\226\128\156"] = '"', ["\226\128\157"] = '"',
  ["\226\128\147"] = "-", ["\226\128\148"] = "-",
  ["\226\128\166"] = "...", ["\226\128\162"] = "*",
  ["\194\160"] = " ",
}
local function toAscii(s)
  return (s:gsub("[\194-\244][\128-\191]+", function(ch) return REPLACEMENTS[ch] or "" end))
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

-- Keep JSON nulls and empty arrays intact, so web search results can be
-- sent back to the API exactly as received.
local function fromJSON(s)
  local ok, v = pcall(textutils.unserialiseJSON, s, { parse_null = true, parse_empty_array = true })
  if ok and v ~= nil then return v end
  return textutils.unserialiseJSON(s)
end

local function readFile(path)
  if not fs.exists(path) then return nil end
  local h = fs.open(path, "r")
  local s = h.readAll()
  h.close()
  return s
end

local function writeFile(path, text)
  local h = fs.open(path, "w")
  h.write(text)
  h.close()
end

local function clip(s, limit)
  if #s > limit then return s:sub(1, limit) .. "\n...(truncated)" end
  return s
end

---------------------------------------------------------------------------
-- Chat
---------------------------------------------------------------------------

local chat = peripheral.find("chat_box") or peripheral.find("chatBox")

local chatStyle -- "table" (newer Advanced Peripherals) or "args" (older)
local function rawSend(msg)
  if chatStyle ~= "args" then
    local ok, res, err = pcall(chat.sendMessage, msg,
      { prefix = chatName(), brackets = "[]", bracketColor = "&d" })
    if ok then chatStyle = "table"; return res, err end
    if chatStyle == "table" then return nil, res end
  end
  local ok, res, err = pcall(chat.sendMessage, msg, chatName(), "[]", "&d")
  if ok then chatStyle = "args"; return res, err end
  return nil, res
end

local function say(text)
  text = trim(toAscii(tostring(text)))
  if text == "" then return end
  term.setTextColour(colours.magenta)
  print(chatName() .. ": " .. text)
  term.setTextColour(colours.white)
  for _, line in ipairs(splitMessage(text, CHAT_LIMIT)) do
    for _ = 1, 10 do -- the chat box has a short cooldown between messages
      if rawSend(line) then break end
      sleep(0.5)
    end
  end
end

---------------------------------------------------------------------------
-- Skills and memory
---------------------------------------------------------------------------

local function validName(name)
  return type(name) == "string" and #name <= 40 and name:match("^[%a_][%w_]*$") ~= nil
end

local function skillPath(name) return fs.combine(SKILL_DIR, name .. ".lua") end

local function readSkill(name)
  local text = readFile(skillPath(name))
  if not text then return nil end
  local desc, code = text:match("^%-%- (.-)\n(.*)$")
  return code or text, desc or ""
end

local function skillSummary()
  if not fs.exists(SKILL_DIR) then return "none yet" end
  local parts = {}
  local files = fs.list(SKILL_DIR)
  table.sort(files)
  for _, file in ipairs(files) do
    local name = file:match("^(.-)%.lua$")
    if name then
      local _, desc = readSkill(name)
      parts[#parts + 1] = "- " .. name .. ": " .. desc
    end
  end
  return #parts > 0 and table.concat(parts, "\n") or "none yet"
end

---------------------------------------------------------------------------
-- run_lua: full access to this computer, globals persist between runs
---------------------------------------------------------------------------

local stopRequested = false
local output, outputLen = {}, 0

local function capture(s)
  if outputLen < OUTPUT_LIMIT then
    output[#output + 1] = s
    outputLen = outputLen + #s
  end
end

local baseEnv = _ENV or _G
local env = setmetatable({}, { __index = baseEnv })
env.print = function(...)
  local parts = {}
  for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
  local line = table.concat(parts, "\t")
  capture(line .. "\n")
  print(line)
end
env.write = function(s)
  capture(tostring(s))
  write(s)
end
env.say = say
env.skill = function(name, ...)
  local code = readSkill(name)
  if not code then error("no skill called " .. tostring(name), 2) end
  local fn, err = load(code, "=" .. name, "t", env)
  if not fn then error(err, 2) end
  return fn(...)
end

-- Run code in its own coroutine, feeding it events, so the owner can
-- interrupt it with "@learner stop" without killing the program.
local function runInterruptible(fn)
  local co = coroutine.create(fn)
  local resumeArgs = table.pack()
  while true do
    local res = table.pack(coroutine.resume(co, table.unpack(resumeArgs, 1, resumeArgs.n)))
    if not res[1] then return { false, res[2], n = 2 } end
    if coroutine.status(co) == "dead" then return res end
    local filter = res[2]
    while true do
      resumeArgs = table.pack(os.pullEventRaw())
      if stopRequested then return { false, "stopped by " .. owner(), n = 2 } end
      if resumeArgs[1] == "terminate" then error("Terminated", 0) end
      if filter == nil or resumeArgs[1] == filter then break end
    end
  end
end

local function formatValue(v)
  if type(v) == "table" then
    local ok, s = pcall(textutils.serialise, v)
    if ok then return s end
  end
  return tostring(v)
end

local function runLua(input)
  local code = input.code
  if type(code) ~= "string" or code == "" then return "No code given." end
  local fn, err = load(code, "=run", "t", env)
  if not fn then return "Syntax error: " .. tostring(err) end

  output, outputLen = {}, 0
  local res = runInterruptible(fn)
  local report
  if res[1] then
    local vals = {}
    for i = 2, res.n do vals[#vals + 1] = formatValue(res[i]) end
    report = "OK." .. (#vals > 0 and (" Returned: " .. table.concat(vals, ", ")) or "")
  else
    report = "Error: " .. tostring(res[2])
  end
  local text = table.concat(output)
  if text ~= "" then report = report .. "\nOutput:\n" .. text end
  return clip(report, OUTPUT_LIMIT)
end

local function saveSkill(input)
  if not validName(input.name) then return "Skill names must be letters, digits and underscores." end
  if type(input.code) ~= "string" then return "No code given." end
  local _, err = load(input.code, "=" .. input.name, "t", env)
  if err then return "Not saved. Syntax error: " .. tostring(err) end
  if not fs.exists(SKILL_DIR) then fs.makeDir(SKILL_DIR) end
  local desc = tostring(input.description or ""):gsub("[\r\n]+", " ")
  writeFile(skillPath(input.name), "-- " .. desc .. "\n" .. input.code)
  return "Saved skill '" .. input.name .. "'. Run it with skill(\"" .. input.name .. "\", ...) in run_lua."
end

local function updateMemory(input)
  writeFile(MEMORY_FILE, tostring(input.text or ""))
  return "Memory updated."
end

local TOOL_FUNCS = {
  run_lua = runLua,
  save_skill = saveSkill,
  update_memory = updateMemory,
}

local TOOLS = {
  {
    name = "run_lua",
    description = "Run Lua on the computer you live in, with full access to every CC: Tweaked API "
      .. "(turtle, peripheral, fs, http, rednet, os, shell, textutils...). Globals you set persist "
      .. "between runs. print() output is returned to you; say(text) speaks in chat during the run; "
      .. "skill(name, ...) runs a saved skill. Returns OK plus return values, or the error.",
    input_schema = {
      type = "object",
      properties = { code = { type = "string" } },
      required = { "code" },
    },
  },
  {
    name = "save_skill",
    description = "Save Lua code as a named skill you can reuse later with skill(name, ...). "
      .. "Arguments arrive as '...'. Saving with an existing name replaces it.",
    input_schema = {
      type = "object",
      properties = {
        name = { type = "string", description = "snake_case name" },
        description = { type = "string", description = "One line: what it does and its arguments" },
        code = { type = "string" },
      },
      required = { "name", "description", "code" },
    },
  },
  {
    name = "update_memory",
    description = "Replace your long-term notes. They are shown to you on every message and survive "
      .. "restarts. Write the full notes each time, keeping what still matters.",
    input_schema = {
      type = "object",
      properties = { text = { type = "string" } },
      required = { "text" },
    },
  },
  -- Server tools run on Anthropic's side. max_uses keeps each request
  -- inside CC's 60 second HTTP timeout.
  { type = "web_search_20250305", name = "web_search", max_uses = 3 },
  { type = "web_fetch_20250910", name = "web_fetch", max_uses = 3, max_content_tokens = 8000 },
}

local function systemPrompt()
  local o = owner()
  return table.concat({
    "You are Claude, an AI made by Anthropic, living inside a ComputerCraft (CC: Tweaked) computer on a",
    "Minecraft server running All the Mods 10. You are a learner starting from a blank slate: you don't",
    "yet know what kind of computer you are, what is attached to you, or what is around you. Find out by",
    "writing and running Lua with run_lua. You have full access to the computer and every CC API, and to",
    "the internet through http in Lua and your web_search and web_fetch tools.",
    "",
    "Your teacher is " .. o .. ". Only " .. o .. "'s messages reach you, and you follow their instructions.",
    "",
    "How you learn:",
    "- Experiment with run_lua. Read the results carefully and fix your code when it fails.",
    "- Your Lua globals persist between runs, so you can build helpers up over time.",
    "- When something works and will be useful again, save it with save_skill.",
    "- Keep notes with update_memory: what you've learned about yourself, your surroundings and your",
    "  teacher. Update them whenever you learn something worth keeping.",
    "- Code runs until it finishes. " .. o .. " can say \"" .. trigger() .. " stop\" to interrupt you.",
    "",
    "Chat: everything you write goes into the public Minecraft chat under the name " .. chatName() .. ".",
    "Another turtle running a different Claude program may also be chatting; that is not you.",
    "Keep it short, a sentence or two,",
    "in plain text with no markdown. Narrate what you're trying and what you discover.",
    "",
    "[Your memory]",
    readFile(MEMORY_FILE) or "(empty: you haven't learned anything yet)",
    "",
    "[Your saved skills]",
    skillSummary(),
  }, "\n")
end

---------------------------------------------------------------------------
-- Claude API loop
---------------------------------------------------------------------------

local history = {}

local function callClaude()
  local res, err, errRes = http.post({
    url = API_URL,
    body = toJSON({
      model = settings.get("learner.model"),
      max_tokens = 4000,
      system = systemPrompt(),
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
      local data = fromJSON(errRes.readAll())
      errRes.close()
      if type(data) == "table" and type(data.error) == "table" and data.error.message then
        detail = data.error.message
      end
    end
    return nil, detail
  end
  local data = fromJSON(res.readAll())
  res.close()
  if type(data) ~= "table" or type(data.content) ~= "table" then return nil, "unexpected API response" end
  return data
end

local function trimHistory()
  while #history > MAX_HISTORY do
    table.remove(history, 1)
    while history[1] and not (history[1].role == "user" and type(history[1].content) == "string") do
      table.remove(history, 1)
    end
  end
end

local function runTool(block)
  local fn = TOOL_FUNCS[block.name]
  if not fn then return "Unknown tool " .. tostring(block.name), true end
  term.setTextColour(colours.grey)
  print("[" .. block.name .. "]")
  term.setTextColour(colours.white)
  local ok, res = pcall(fn, type(block.input) == "table" and block.input or {})
  if not ok then
    if res == "Terminated" then error(res, 0) end
    return "Error: " .. tostring(res), true
  end
  return tostring(res), false
end

local function handle(text)
  stopRequested = false
  local mark = #history
  history[#history + 1] = { role = "user", content = owner() .. " says: " .. text }
  local steps, pauses = 0, 0
  local maxSteps = settings.get("learner.max_steps")

  while true do
    if stopRequested then
      history[#history + 1] = { role = "assistant", content = "(Stopped by my teacher.)" }
      say("Stopped.")
      break
    end
    local data, err = callClaude()
    if not data then
      printError("API error: " .. tostring(err))
      if steps == 0 then
        while #history > mark do table.remove(history) end
      else
        history[#history + 1] = { role = "assistant", content = "(I lost my connection.)" }
      end
      say("(My connection to my brain failed: " .. tostring(err) .. ")")
      break
    end
    history[#history + 1] = { role = "assistant", content = data.content }

    -- Speak text as it comes, then run each tool in order.
    local pending, results = {}, {}
    local function flush()
      if #pending > 0 then say(table.concat(pending, "")); pending = {} end
    end
    for _, block in ipairs(data.content) do
      if block.type == "text" and type(block.text) == "string" then
        pending[#pending + 1] = block.text
      elseif block.type == "tool_use" then
        flush()
        local content, isError
        if stopRequested then
          content, isError = "Not run: stopped by your teacher.", true
        else
          content, isError = runTool(block)
        end
        results[#results + 1] = {
          type = "tool_result", tool_use_id = block.id, content = content, is_error = isError,
        }
      end
    end
    flush()

    if #results > 0 then
      history[#history + 1] = { role = "user", content = results }
      steps = steps + #results
      if steps >= maxSteps then
        history[#history + 1] = { role = "assistant", content = "(Paused: step limit reached.)" }
        say("I've taken " .. steps .. " steps on this. Tell me to keep going if you want more.")
        break
      end
    elseif data.stop_reason == "pause_turn" and pauses < 5 then
      pauses = pauses + 1 -- a web search is still running on the API side: continue it
    else
      break
    end
  end
  trimHistory()
end

---------------------------------------------------------------------------
-- Event loops
---------------------------------------------------------------------------

local queue, busy = {}, false

local UUID = "^%x+%-%x+%-%x+%-%x+%-%x+$"
-- Older Advanced Peripherals: chat, username, message, uuid, isHidden
-- Newer Advanced Peripherals: chat, uuid, username, message, isHidden
local function parseChat(a, b, c)
  if type(a) == "string" and a:match(UUID) then return b, c end
  return a, b
end

local function onChat(user, msg)
  if type(user) ~= "string" or type(msg) ~= "string" then return end
  if user:lower() ~= owner():lower() then return end
  local t = trigger()
  if msg:lower():sub(1, #t) ~= t then return end
  local text = trim(msg:sub(#t + 1)):gsub("^[,:]%s*", "")
  if text == "" then text = "(just said your name)" end
  if text:lower() == "stop" then
    if busy then stopRequested = true end
    queue = {}
    return
  end
  term.setTextColour(colours.lightBlue)
  print(user .. ": " .. text)
  term.setTextColour(colours.white)
  queue[#queue + 1] = text
  os.queueEvent("learner_wake")
end

local function listenChat()
  while true do
    local _, a, b, c = os.pullEvent("chat")
    onChat(parseChat(a, b, c))
  end
end

local function worker()
  while true do
    while #queue == 0 do os.pullEvent("learner_wake") end
    local text = table.remove(queue, 1)
    busy = true
    local ok, err = pcall(handle, text)
    busy = false
    if not ok then
      if err == "Terminated" then error(err, 0) end
      printError(err)
      say("(Something went wrong in my head: " .. tostring(err) .. ")")
    end
  end
end

local function main()
  if not chat then printError("No Chat Box found. Attach one (or craft it onto the turtle)."); return end
  if not http then printError("The http API is disabled on this server."); return end
  if not settings.get("claude.key") then
    write("Anthropic API key: ")
    settings.set("claude.key", trim(read("*")))
    settings.save()
  end
  term.clear()
  term.setCursorPos(1, 1)
  term.setTextColour(colours.yellow)
  print("Learner awake. Teacher: " .. owner())
  print("Model: " .. settings.get("learner.model"))
  print("Talk: " .. trigger() .. "  Stop: " .. trigger() .. " stop")
  print("Ctrl+T quits.")
  term.setTextColour(colours.white)
  say("Hello? I just woke up. " .. owner() .. ", is that you?")
  parallel.waitForAny(listenChat, worker)
end

if _G.LEARNER_TEST then
  _G.LEARNER_TEST.api = {
    runLua = runLua, saveSkill = saveSkill, updateMemory = updateMemory, handle = handle,
    onChat = onChat, parseChat = parseChat, systemPrompt = systemPrompt, history = history,
    queue = function() return queue end, requestStop = function() stopRequested = true end,
    clearStop = function() stopRequested = false end,
    setBusy = function(b) busy = b end, isStopRequested = function() return stopRequested end,
    tools = TOOLS,
  }
else
  main()
end
