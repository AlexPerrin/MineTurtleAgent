-- claude.lua: chat with Claude from a CC: Tweaked computer.
--
-- One-time setup on the computer:
--   set claude.key sk-ant-...           (your Anthropic API key)
-- Optional:
--   set claude.model claude-haiku-5-5   (faster and cheaper)
--   set claude.max_tokens 800
--
-- In the chat: /reset clears the conversation, /exit quits.

local API_URL = "https://api.anthropic.com/v1/messages"
local MAX_HISTORY = 20 -- messages kept in memory (user + assistant)

settings.define("claude.key", {
  description = "Anthropic API key", type = "string",
})
settings.define("claude.model", {
  description = "Claude model to use", default = "claude-sonnet-5-5", type = "string",
})
settings.define("claude.max_tokens", {
  description = "Max tokens per reply", default = 800, type = "number",
})

local SYSTEM = table.concat({
  "You are Claude, chatting with Minecraft players through a CC: Tweaked computer terminal.",
  "The screen is small (about 51 characters wide) and shows plain text only.",
  "Keep replies short: a few sentences unless the player asks for more.",
  "Do not use markdown, tables or emoji. Use plain ASCII characters only.",
  "If asked for code, write Lua for CC: Tweaked.",
}, " ")

if not http then
  printError("The http API is disabled. Enable it in computercraft-server.toml.")
  return
end

local key = settings.get("claude.key")
if not key or key == "" then
  printError("No API key set. Run: set claude.key <your key>")
  return
end

local hasColour = term.isColour()
local function colour(c)
  if hasColour then term.setTextColour(c) end
end

-- CC terminals can't draw most Unicode, so map common characters to ASCII
-- and replace anything else with "?".
local REPLACEMENTS = {
  ["\226\128\152"] = "'", ["\226\128\153"] = "'",
  ["\226\128\156"] = '"', ["\226\128\157"] = '"',
  ["\226\128\147"] = "-", ["\226\128\148"] = "-",
  ["\226\128\166"] = "...", ["\226\128\162"] = "*",
  ["\194\160"] = " ",
}
local function toAscii(s)
  return (s:gsub("[\194-\244][\128-\191]+", function(ch)
    return REPLACEMENTS[ch] or "?"
  end))
end

local function ask(messages)
  local body = textutils.serialiseJSON({
    model = settings.get("claude.model"),
    max_tokens = settings.get("claude.max_tokens"),
    system = SYSTEM,
    messages = messages,
  })

  local res, err, errRes = http.post({
    url = API_URL,
    body = body,
    headers = {
      ["content-type"] = "application/json",
      ["x-api-key"] = key,
      ["anthropic-version"] = "2023-06-01",
    },
    timeout = 120,
  })

  if not res then
    local detail = err
    if errRes then
      local data = textutils.unserialiseJSON(errRes.readAll())
      errRes.close()
      if data and data.error and data.error.message then
        detail = data.error.message
      end
    end
    return nil, detail
  end

  local data = textutils.unserialiseJSON(res.readAll())
  res.close()
  if not data or not data.content then
    return nil, "Unexpected response from the API"
  end

  local parts = {}
  for _, block in ipairs(data.content) do
    if block.type == "text" then parts[#parts + 1] = block.text end
  end
  return table.concat(parts)
end

local history = {}
local inputHistory = {}

term.clear()
term.setCursorPos(1, 1)
colour(colours.yellow)
print("Claude chat (" .. settings.get("claude.model") .. ")")
print("Commands: /reset  /exit")
colour(colours.white)

while true do
  print()
  colour(colours.lightBlue)
  write("> ")
  colour(colours.white)
  local input = read(nil, inputHistory)
  input = input:match("^%s*(.-)%s*$")

  if input == "/exit" then
    break
  elseif input == "/reset" then
    history = {}
    colour(colours.yellow)
    print("Conversation cleared.")
    colour(colours.white)
  elseif input ~= "" then
    inputHistory[#inputHistory + 1] = input
    history[#history + 1] = { role = "user", content = input }

    local _, y = term.getCursorPos()
    colour(colours.grey)
    write("Claude is thinking...")
    local reply, err = ask(history)
    term.setCursorPos(1, y)
    term.clearLine()

    if reply then
      history[#history + 1] = { role = "assistant", content = reply }
      -- Drop the oldest exchange so the history starts with a user message.
      while #history > MAX_HISTORY do
        table.remove(history, 1)
        table.remove(history, 1)
      end
      colour(colours.orange)
      write("Claude: ")
      colour(colours.white)
      textutils.pagedPrint(toAscii(reply))
    else
      table.remove(history) -- forget the unanswered message
      printError("Error: " .. tostring(err))
    end
  end
end

colour(colours.white)
