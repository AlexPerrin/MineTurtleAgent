-- install.lua: fetch and update the colony code. One line on a turtle:
--   wget run <BASE_URL>/install.lua <BASE_URL>
-- BASE_URL is where manifest.json and the files live (e.g. a GitHub raw URL
-- pinned to a tag). Files are verified against manifest.json before they are
-- put in place, and each is written to a temporary name first, so an
-- interrupted update never leaves a half-written program.
local base = ...
if not base then
  print("usage: install <base_url>")
  return
end
base = base:gsub("/+$", "")

local function get(url)
  local r, err = http.get(url .. "?t=" .. os.epoch("utc"), nil, true)
  if not r then return nil, err end
  local body = r.readAll()
  r.close()
  return body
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
