local T = require("tests.lib")
local H = require("tests.helpers")
local mockcc = require("sim.mockcc")

print("mine (no crashes)")

local function runToEnd(m)
  local result, why
  local ok, err = m:boot(function()
    local core = require("colony.core")
    result, why = core.main()
  end)
  assert(ok, tostring(err))
  return result, why
end

T.test("clears the whole region, deposits everything, stays inside the box", function()
  local m, world = H.build()
  local before = H.regionBlocks(world)
  T.eq(before, 6 * 6 * 9 - 1, "region starts solid except the open exit cell")
  local result, why = runToEnd(m)
  T.eq(result, "done", "result (" .. tostring(why) .. ")")
  T.eq(H.regionBlocks(world), 0, "region should be fully mined")
  T.eq(#world.lost, 0, "no items may be lost")
  T.eq(#H.violations(world), 0, "turtle touched something outside the box")
  local tot = H.itemTotals(m, world)
  T.eq(tot["minecraft:diamond"], 1)
  T.eq(tot["minecraft:raw_iron"], 1)
  -- stone count: every stone in the region became cobblestone
  T.eq(tot["minecraft:cobblestone"], before - 4, "cobblestone count")
  -- it ends at home with only a few fuel items on board
  local t = m:truth()
  T.eq(t.x, -1); T.eq(t.y, 58); T.eq(t.z, 0)
  T.truthy(t.fuel > 0)
end)

T.test("refuses to path through lava and skips that cell", function()
  local m, world = H.build({ lava = true })
  local result, why = runToEnd(m)
  T.eq(result, "done", tostring(why))
  T.eq(#H.violations(world), 0)
  -- lava is never entered or dug
  T.truthy(world:get(2, 54, 2) and world:get(2, 54, 2).name == "minecraft:lava")
  for _, e in ipairs(world.log) do
    T.truthy(not (e.x == 2 and e.y == 54 and e.z == 2), "turtle touched the lava cell")
  end
end)

T.test("never digs a protected block (a chest inside the region)", function()
  local m, world = H.build({ protect = { 3, 54, 3 } })
  local result, why = runToEnd(m)
  T.eq(result, "done", tostring(why))
  T.truthy(world:get(3, 54, 3) and world:get(3, 54, 3).name == "minecraft:chest", "chest was dug")
end)

T.test("halts safely when there is no fuel anywhere", function()
  local m, world = H.build({ fuel = 5, coal = 0 })
  local result, why = runToEnd(m)
  T.eq(result, "halted", "expected a halt, got " .. tostring(result))
  T.eq(#H.violations(world), 0)
  T.truthy(m.turtle_state.fuel >= 0)
end)

T.test("halts when the deposit chest is full instead of dropping items", function()
  local m, world = H.build()
  local dep = world:get(-1, 59, 0)
  for i = 1, 27 do dep.inv.slots[i] = { name = "minecraft:dirt", count = 64 } end
  local result = runToEnd(m)
  T.eq(result, "halted")
  T.eq(#world.lost, 0, "items must never be dropped into the world")
end)

T.test("a brand-new turtle with an empty tank refuels from the chest and works", function()
  local m, world = H.build({ fuel = 0, coal = 16 })
  local result, why = runToEnd(m)
  T.eq(result, "done", tostring(why))
  T.eq(H.regionBlocks(world), 0)
  T.eq(#H.violations(world), 0)
end)

T.test("no pickaxe: halts at once with the reason and marks nothing done", function()
  local m, world = H.build({ no_tool = true })
  local result, why = runToEnd(m)
  T.eq(result, "halted")
  T.truthy(tostring(why):find("No tool", 1, true), "reason should name the missing tool: " .. tostring(why))
  T.eq(H.regionBlocks(world), 6 * 6 * 9 - 1, "nothing may be mined")
  -- fix the cause (equip a pickaxe) and reboot: it resumes and finishes
  m.turtle_state.tool = true
  local result2, why2 = runToEnd(m)
  T.eq(result2, "done", tostring(why2))
  T.eq(H.regionBlocks(world), 0)
end)

T.test("colony reset clears the halt and task but keeps the position", function()
  local m, world = H.build({ no_tool = true })
  runToEnd(m) -- halts: no pickaxe
  m.turtle_state.tool = true
  local ok, err = m:boot(function() dofile("colony/reset.lua") end)
  T.truthy(ok, tostring(err))
  local result, why = runToEnd(m)
  T.eq(result, "done", tostring(why))
  T.eq(H.regionBlocks(world), 0)
end)

T.test("home with two perpendicular open sides still learns its facing from any start", function()
  for facing = 0, 3 do
    local m, world = H.build({ facing = facing })
    world:set(-1, 58, -1, nil) -- second opening, north of home
    local learned, truth
    local ok, err = m:boot(function()
      local core = require("colony.core")
      local ctx = core.newContext({ home = { exits = { 0, 1 } } })
      local res, why = core.boot(ctx)
      T.eq(res, "ok", tostring(why))
      learned = ctx.state.pos.f
      truth = m:truth().facing -- calibration may stop before turning back to the start
    end)
    T.truthy(ok, tostring(err))
    T.eq(learned, truth, "learned facing for start facing " .. facing)
  end
end)

-- Site S layout: the only open side is a hall outside the region; the side
-- facing the box is its first cell, still solid. No GPS.
T.test("nook open only to a hall, box side still solid: learns facing and mines the box", function()
  for facing = 0, 3 do
    local m, world = H.build({ facing = facing })
    world:set(0, 58, 0, "minecraft:stone") -- box side not dug by hand
    world:set(-2, 58, 0, nil)              -- the hall, west of home
    local result, why, learned, truth
    local ok, err = m:boot(function()
      local core = require("colony.core")
      local ctx = core.newContext({ home = { exits = { 3 } } })
      local res, w = core.boot(ctx)
      T.eq(res, "ok", tostring(w))
      learned, truth = ctx.state.pos.f, m:truth().facing
    end)
    T.truthy(ok, tostring(err))
    T.eq(learned, truth, "learned facing for start facing " .. facing)
    ok, err = m:boot(function()
      result, why = require("colony.core").main({ home = { exits = { 3 } } })
    end)
    T.truthy(ok, tostring(err))
    T.eq(result, "done", tostring(why))
    T.eq(H.regionBlocks(world), 0, "region mined")
    T.eq(#H.violations(world), 0, "stayed inside the box")
  end
end)

T.test("a chest that takes only part of a stack counts as full (no silent partial deposit)", function()
  local m, world = H.build()
  local dep = world:get(-1, 59, 0)
  for i = 1, 26 do dep.inv.slots[i] = { name = "minecraft:dirt", count = 64 } end
  dep.inv.slots[27] = { name = "minecraft:cobblestone", count = 60 } -- room for 4 more cobblestone only
  local result, why = runToEnd(m)
  T.eq(result, "halted", tostring(why))
  T.eq(#world.lost, 0, "nothing may be dropped into the world")
  local held = 0
  for _, s in pairs(m.turtle_state.inv.slots) do if s.name == "minecraft:cobblestone" then held = held + s.count end end
  T.truthy(held > 0, "the undeposited items must still be on the turtle")
end)

T.test("surplus fuel goes back to the fuel chest instead of being hoarded", function()
  local m, world = H.build({ fuel = 0, coal = 64 })
  local result, why = runToEnd(m)
  T.eq(result, "done", tostring(why))
  local onBoard = 0
  for _, s in pairs(m.turtle_state.inv.slots) do
    if s.name == "minecraft:coal" then onBoard = onBoard + s.count end
  end
  T.truthy(onBoard <= 8, "turtle keeps at most 8 fuel items, has " .. onBoard)
  local inChest = 0
  for _, s in pairs(world:get(-1, 57, 0).inv.slots) do
    if s.name == "minecraft:coal" then inChest = inChest + s.count end
  end
  T.truthy(inChest >= 30, "fuel chest should get the surplus back, has " .. inChest)
end)

return T
