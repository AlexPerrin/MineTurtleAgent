-- startup.lua: runs on every boot (the installer's /startup.lua runs it).
-- Picks the role: a computer with role "coordinator" in its config (or a
-- /colony/coordinator marker file) runs the coordinator; a turtle with a
-- `site` in its config is an M2 worker; role "fabricator" is the hub's
-- crafting turtle (M3); a turtle without either runs the M1
-- standalone loop.
package.path = "/?.lua;/?/init.lua;" .. (package.path or "")

local function report(res, why)
  print("colony: " .. tostring(res) .. (why and (": " .. tostring(why)) or ""))
end

local ok, res, why = pcall(function()
  -- finish (or clean up) an interrupted self-update before loading anything else
  require("colony.lib.update").finishPending()
  local cfg = require("colony.lib.config").load()
  if cfg.role == "coordinator" or fs.exists("/colony/coordinator") then
    if turtle then return "halted", "a turtle cannot be the coordinator" end
    return require("colony.coordinator").main()
  end
  if not turtle then return "halted", "not a turtle and not configured as coordinator" end
  if cfg.role == "fabricator" then return require("colony.fabricator").main() end
  if cfg.role == "miner" then return require("colony.miner").main() end
  if cfg.site ~= nil then return require("colony.worker").main() end
  return require("colony.core").main()
end)
if not ok then
  -- a crash in our own code must never turn into wandering: report and stop
  print("colony: error: " .. tostring(res))
  local f = fs.open("/colony/last_error.txt", "w")
  if f then f.write(tostring(res)); f.close() end
  return
end
report(res, why)
