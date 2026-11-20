-- store.lua: crash-safe persistence for small Lua tables.
--
-- Why two slots: fs.move/replace is not atomic in CC and opening a file for
-- writing truncates it immediately. If the game stops mid-write a single-file
-- store would lose everything. Here every save goes to the *other* slot with a
-- higher sequence number and a checksum; load() picks the newest valid slot. A
-- torn write can only damage the slot being written, never the last good one.
--
-- Only plain data is supported: nil/boolean/number/string/table (no cycles,
-- no functions). Keys must be strings or numbers.

local M = {}

local MAGIC = "COLONY1"

-- ---------------------------------------------------------------- serialiser
local function quote(s)
  return string.format("%q", s)
end

local function ser(v, out, depth)
  local t = type(v)
  if depth > 40 then error("store: table too deep", 0) end
  if t == "nil" then
    out[#out + 1] = "nil"
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then
      error("store: cannot serialise " .. tostring(v), 0)
    end
    if v == math.floor(v) and v > -1e15 and v < 1e15 then
      out[#out + 1] = string.format("%d", v)
    else
      out[#out + 1] = string.format("%.17g", v)
    end
  elseif t == "string" then
    out[#out + 1] = quote(v)
  elseif t == "table" then
    out[#out + 1] = "{"
    -- deterministic order: array part first, then sorted other keys
    local n = #v
    for i = 1, n do
      ser(v[i], out, depth + 1)
      out[#out + 1] = ","
    end
    local keys = {}
    for k in pairs(v) do
      if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
        keys[#keys + 1] = k
      end
    end
    table.sort(keys, function(a, b)
      local ta, tb = type(a), type(b)
      if ta ~= tb then return ta < tb end
      return a < b
    end)
    for _, k in ipairs(keys) do
      if type(k) == "string" then
        out[#out + 1] = "[" .. quote(k) .. "]="
      elseif type(k) == "number" then
        out[#out + 1] = "[" .. string.format("%.17g", k) .. "]="
      else
        error("store: bad key type " .. type(k), 0)
      end
      ser(v[k], out, depth + 1)
      out[#out + 1] = ","
    end
    out[#out + 1] = "}"
  else
    error("store: cannot serialise " .. t, 0)
  end
end

function M.serialise(v)
  local out = {}
  ser(v, out, 0)
  return table.concat(out)
end

function M.unserialise(s)
  local fn, err = load("return " .. s, "store", "t", {})
  if not fn then return nil, err end
  local ok, res = pcall(fn)
  if not ok then return nil, res end
  return res
end

-- Cheap checksum (not cryptographic) that detects truncation and garbling.
local function checksum(s)
  local h = 7
  for i = 1, #s do
    h = (h * 31 + s:byte(i)) % 2147483629
  end
  return h
end
M.checksum = checksum

-- ---------------------------------------------------------------------- slots
local function readAll(path)
  if not fs.exists(path) then return nil end
  local f = fs.open(path, "r")
  if not f then return nil end
  local s = f.readAll()
  f.close()
  return s
end

local function parse(raw)
  if not raw then return nil end
  local nl = raw:find("\n", 1, true)
  if not nl then return nil end
  local magic, seq, len, sum = raw:sub(1, nl - 1):match("^(%S+) (%d+) (%d+) (%d+)$")
  if magic ~= MAGIC then return nil end
  seq, len, sum = tonumber(seq), tonumber(len), tonumber(sum)
  local payload = raw:sub(nl + 1)
  if #payload ~= len or checksum(payload) ~= sum then return nil end
  local data = M.unserialise(payload)
  if type(data) ~= "table" then return nil end
  return seq, data
end

local Store = {}
Store.__index = Store

-- Store.open("/colony/data", "state") -> handle
function M.open(dir, name)
  local s = setmetatable({ dir = dir, name = name, seq = 0 }, Store)
  if not fs.exists(dir) then fs.makeDir(dir) end
  return s
end

function Store:slotPath(i)
  return fs.combine(self.dir, self.name .. "." .. i)
end

-- Returns data table or nil. Sets self.seq to the newest valid sequence.
function Store:load()
  local best, bestSeq
  for i = 0, 1 do
    local seq, data = parse(readAll(self:slotPath(i)))
    if seq and (not bestSeq or seq > bestSeq) then
      best, bestSeq = data, seq
    end
  end
  self.seq = bestSeq or 0
  return best
end

function Store:save(data)
  local payload = M.serialise(data)
  local seq = self.seq + 1
  local header = string.format("%s %d %d %d\n", MAGIC, seq, #payload, checksum(payload))
  local f = fs.open(self:slotPath(seq % 2), "w")
  if not f then error("store: cannot open slot for writing", 0) end
  f.write(header .. payload)
  f.close()
  self.seq = seq
end

return M
