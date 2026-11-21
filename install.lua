-- install.lua: fetch and update the colony code.
--   install [base_url]
-- base_url is where manifest.json and the files live; default: the colony's
-- GitHub repo (private), branch main. A private repo needs a read-only token:
--   set colony.github_token <token>
-- It is sent only to the base URL's host. Normally only the coordinator runs
-- this; workers update from the coordinator over rednet.
-- Files are verified against manifest.json before they are put in place, and
-- each is written to a temporary name first, so an interrupted update never
-- leaves a half-written program. This file saves itself as /install.lua.
local REPO, REF = "AlexPerrin/MineTurtleAgent", "main"
local token = settings.get("colony.github_token")
local headers = nil
if token and token ~= "" then headers = { Authorization = "token " .. token } end

local function get(url, extra)
  local h = headers
  if extra then
    h = {}
    for k, v in pairs(headers or {}) do h[k] = v end
    for k, v in pairs(extra) do h[k] = v end
  end
  local r, err, failed = http.get(url .. "?t=" .. os.epoch("utc"), h, true)
  if not r then
    local code = failed and failed.getResponseCode()
    if failed then failed.close() end
    if code then err = tostring(err) .. " [HTTP " .. code .. "]" end
    if code == 404 and not headers then err = err .. " -- private repo? set colony.github_token" end
    return nil, err
  end
  local body = r.readAll()
  r.close()
  return body
end

-- Default source: the branch resolved to its commit, so every file comes from
-- that one commit (raw.githubusercontent.com caches a branch's files for
-- minutes, which could mix a stale manifest with new files).
local base = ...
if base then
  base = base:gsub("/+$", "")
else
  local sha, err = get("https://api.github.com/repos/" .. REPO .. "/commits/" .. REF,
    { Accept = "application/vnd.github.sha" })
  if not sha then error("cannot resolve " .. REF .. ": " .. tostring(err), 0) end
  sha = sha:match("^%x+$") and sha
  if not sha or #sha ~= 40 then error("unexpected reply resolving " .. REF, 0) end
  print("installing " .. REPO .. " @ " .. sha:sub(1, 10))
  base = "https://raw.githubusercontent.com/" .. REPO .. "/" .. sha
end

local function checksum(s)
  local h = 7
  for i = 1, #s do h = (h * 31 + s:byte(i)) % 2147483629 end
  return h
end

local text, err = get(base .. "/manifest.json")
if not text then error("cannot fetch manifest: " .. tostring(err), 0) end
local manifest = textutils.unserialiseJSON(text)
if not manifest or not manifest.files then error("bad manifest", 0) end

local staged = {}
for path, info in pairs(manifest.files) do
  local body, ferr = get(base .. "/" .. path)
  if not body then error("download failed: " .. path .. " (" .. tostring(ferr) .. ")", 0) end
  if #body ~= info.size or checksum(body) ~= info.sum then
    error("verification failed: " .. path, 0)
  end
  staged[path] = body
end

-- everything verified: now write (temp file, then replace)
for path, body in pairs(staged) do
  local dest = "/" .. path
  local tmp = dest .. ".new"
  local f = fs.open(tmp, "w")
  f.write(body)
  f.close()
  if fs.exists(dest) then fs.delete(dest) end
  fs.move(tmp, dest)
end

-- boot hook: run the colony on every start
-- keep in sync with tools/root_startup.lua (the bundle installs the same file)
local f = fs.open("/startup.lua", "w")
f.write([==[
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
]==])
f.close()

local v = fs.open("/colony/VERSION", "w")
v.write(tostring(manifest.version))
v.close()
local count = 0
for _ in pairs(manifest.files) do count = count + 1 end
print("colony " .. tostring(manifest.version) .. " installed (" .. count .. " files). Rebooting...")
os.sleep(1)
os.reboot()
