-- update.lua: self-update of the colony code (worker side) and the file list the
-- coordinator serves.
--
-- Install protocol (a crash at any point leaves either the old or the new code):
--   1. every new file is written as <path>.new and read back + verified;
--   2. /colony/update.commit is written (via a temp file + rename): the list of
--      "path size sum" lines, "version <v>" and "end <n>". Its existence is
--      the commit point. Nothing is replaced before it exists;
--   3. each <path>.new replaces <path>; VERSION is written; the commit file is
--      deleted. finishPending() (called first thing at boot) completes 3 after
--      a crash. Without a complete commit file, stray .new files are deleted.
local store = require("colony.lib.store")

local M = {}

M.COMMIT = "colony/update.commit"
M.MAX_FILES = 200
M.MAX_SIZE = 200000

local function readFile(p)
  if not fs.exists(p) or fs.isDir(p) then return nil end
  local f = fs.open(p, "r")
  if not f then return nil end
  local s = f.readAll() or ""
  f.close()
  return s
end
M.readFile = readFile

local function writeFile(p, data)
  local f = fs.open(p, "w")
  if not f then return false end
  f.write(data)
  f.close()
  return true
end

function M.version()
  local v = readFile("colony/VERSION")
  if not v then return "0" end
  return (v:gsub("%s+$", ""):gsub("^%s+", ""))
end

-- a path we are willing to write: colony/<name>/....lua, no "..", no data dir
function M.validPath(p)
  return type(p) == "string" and #p <= 100 and p:match("^colony/[%w_/]+%.lua$") ~= nil
    and not p:find("..", 1, true) and not p:find("//", 1, true) and not p:match("^colony/data/")
end

-- every .lua file under /colony (except the data dir), sorted
function M.listFiles(dir, out)
  out = out or {}
  dir = dir or "colony"
  for _, n in ipairs(fs.list(dir)) do
    local p = fs.combine(dir, n)
    if fs.isDir(p) then
      if p ~= "colony/data" then M.listFiles(p, out) end
    elseif n:match("%.lua$") then
      out[#out + 1] = p
    end
  end
  table.sort(out)
  return out
end

-- { version = v, files = { [path] = { size = n, sum = s } } }, contents (path -> data)
function M.manifest()
  local files, contents = {}, {}
  for _, p in ipairs(M.listFiles()) do
    local data = readFile(p)
    if data and M.validPath(p) then
      files[p] = { size = #data, sum = store.checksum(data) }
      contents[p] = data
    end
  end
  return { version = M.version(), files = files }, contents
end

-- Is a manifest received over the network sane? Returns nil or a reason.
function M.checkManifest(files)
  if type(files) ~= "table" then return "manifest is not a table" end
  local n = 0
  for p, info in pairs(files) do
    n = n + 1
    if not M.validPath(p) then return "bad path in manifest: " .. tostring(p) end
    if type(info) ~= "table" or type(info.size) ~= "number" or type(info.sum) ~= "number"
        or info.size < 0 or info.size > M.MAX_SIZE then
      return "bad entry in manifest: " .. p
    end
  end
  if n > M.MAX_FILES then return "manifest too long" end
  return nil
end

-- paths whose local copy differs from the manifest (missing, other size or sum)
function M.diff(files)
  local need = {}
  for p, info in pairs(files) do
    local data = readFile(p)
    if not data or #data ~= info.size or store.checksum(data) ~= info.sum then need[#need + 1] = p end
  end
  table.sort(need)
  return need
end

local function strayNew(dir, out)
  out = out or {}
  if not fs.exists(dir) then return out end
  for _, n in ipairs(fs.list(dir)) do
    local p = fs.combine(dir, n)
    if fs.isDir(p) then strayNew(p, out)
    elseif p:sub(-4) == ".new" then out[#out + 1] = p end
  end
  return out
end

local function parseCommit(text)
  local entries, version, count = {}, nil, nil
  for line in (text or ""):gmatch("[^\n]+") do
    local p, size, sum = line:match("^file (%S+) (%d+) (%d+)$")
    if p then
      entries[#entries + 1] = { path = p, size = tonumber(size), sum = tonumber(sum) }
    else
      local v = line:match("^version (.+)$")
      if v then version = v end
      local c = line:match("^end (%d+)$")
      if c then count = tonumber(c) end
    end
  end
  if count == nil or count ~= #entries or version == nil then return nil end
  for _, e in ipairs(entries) do if not M.validPath(e.path) then return nil end end
  return entries, version
end

-- Finish a committed update, or clean up an uncommitted one. Returns true if an
-- update was completed now.
function M.finishPending()
  if fs.exists(M.COMMIT .. ".tmp") then fs.delete(M.COMMIT .. ".tmp") end
  if not fs.exists(M.COMMIT) then
    for _, p in ipairs(strayNew("colony")) do fs.delete(p) end
    return false
  end
  local entries, version = parseCommit(readFile(M.COMMIT))
  if not entries then
    -- incomplete commit file: treat as not committed
    fs.delete(M.COMMIT)
    for _, p in ipairs(strayNew("colony")) do fs.delete(p) end
    return false
  end
  for _, e in ipairs(entries) do
    local new = e.path .. ".new"
    if fs.exists(new) then
      local data = readFile(new)
      if data and #data == e.size and store.checksum(data) == e.sum then
        if fs.exists(e.path) then fs.delete(e.path) end
        fs.move(new, e.path)
      else
        fs.delete(new) -- cannot happen after the verified commit; keep the old file
      end
    end
  end
  writeFile("colony/VERSION", version)
  fs.delete(M.COMMIT)
  return true
end

-- staged: path -> verified contents; files: the manifest (for sizes/sums).
-- Returns true when installed (the caller reboots), or false, reason.
function M.install(staged, files, version)
  local entries = {}
  for p, data in pairs(staged) do
    local info = files[p]
    if not (M.validPath(p) and info and #data == info.size and store.checksum(data) == info.sum) then
      return false, "unverified file " .. tostring(p)
    end
    entries[#entries + 1] = { path = p, size = #data, sum = info.sum }
  end
  table.sort(entries, function(a, b) return a.path < b.path end)
  -- 1. stage and read back
  for _, e in ipairs(entries) do
    local new = e.path .. ".new"
    if fs.exists(new) then fs.delete(new) end
    local ok = writeFile(new, staged[e.path])
    local back = ok and readFile(new)
    if not back or #back ~= e.size or store.checksum(back) ~= e.sum then
      for _, x in ipairs(entries) do if fs.exists(x.path .. ".new") then fs.delete(x.path .. ".new") end end
      return false, "staging failed for " .. e.path
    end
  end
  -- 2. commit
  local lines = {}
  for _, e in ipairs(entries) do lines[#lines + 1] = string.format("file %s %d %d", e.path, e.size, e.sum) end
  lines[#lines + 1] = "version " .. tostring(version)
  lines[#lines + 1] = "end " .. #entries
  local tmp = M.COMMIT .. ".tmp"
  if not writeFile(tmp, table.concat(lines, "\n") .. "\n") then return false, "cannot write commit" end
  if fs.exists(M.COMMIT) then fs.delete(M.COMMIT) end
  fs.move(tmp, M.COMMIT)
  -- 3. swap
  M.finishPending()
  return true
end

return M
