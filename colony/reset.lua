-- reset.lua: after fixing whatever caused a halt, run this, then reboot.
-- Clears the halt and the mining task (so skipped cells are tried again) but KEEPS the
-- turtle's recorded position and facing. Does nothing else.
package.path = "/?.lua;" .. (package.path or "")
local store = require("colony.lib.store")

local st = store.open("/colony/data", "state")
local s = st:load()
if not s then
  print("no saved state; nothing to reset")
  return
end
if s.intent then
  print("a move/turn was in progress; just reboot instead (recovery handles it)")
  return
end
local was = s.halt and s.halt.reason or "none"
s.halt = nil
s.task = nil
st:save(s)
local p = s.pos
print("cleared (was halted: " .. tostring(was) .. ")")
if p then
  print(string.format("position kept: %d,%d,%d facing %s", p.x, p.y, p.z, tostring(p.f)))
end
print("now type: reboot")
