-- startup.lua: runs on every boot of the turtle (copy to /startup.lua; the installer does this).
package.path = "/?.lua;/?/init.lua;" .. (package.path or "")

local core = require("colony.core")

local ok, res, why = pcall(core.main)
if not ok then
  -- a crash in our own code must never turn into wandering: report and stop
  print("colony: error: " .. tostring(res))
  local f = fs.open("/colony/last_error.txt", "w")
  if f then f.write(tostring(res)); f.close() end
  return
end
print("colony: " .. tostring(res) .. (why and (": " .. tostring(why)) or ""))
