-- Shared test scaffolding: a stone world with a mining region, a home nook and two chests.
local mockcc = require("sim.mockcc")

local H = {}

-- Defaults match colony.lib.config defaults:
--   region x0..5 y50..58 z0..5, home (-1,58,0), exit east, deposit chest above, fuel chest below.
function H.build(opts)
  opts = opts or {}
  local world = mockcc.newWorld({ claims = opts.claims })
  world:fillBox(-4, 46, -4, 10, 62, 10, "minecraft:stone")
  -- ores inside the region
  world:set(2, 55, 2, "minecraft:coal_ore")
  world:set(3, 52, 4, "minecraft:coal_ore")
  world:set(4, 56, 1, "minecraft:iron_ore")
  world:set(1, 51, 5, "minecraft:diamond_ore")
  if opts.lava then world:set(2, 54, 2, "minecraft:lava") end
  if opts.protect then world:set(opts.protect[1], opts.protect[2], opts.protect[3], "minecraft:chest") end
  -- home nook: home cell open, exit (0,58,0) open, chests above and below home
  world:set(-1, 58, 0, nil)
  world:set(0, 58, 0, nil)
  world:set(-1, 59, 0, "minecraft:chest")
  world:set(-1, 57, 0, "minecraft:chest")
  local fuelChest = world:get(-1, 57, 0)
  fuelChest.inv.slots[1] = { name = "minecraft:coal", count = opts.coal or 64 }

  local m = mockcc.newMachine({
    world = world, x = -1, y = 58, z = 0, facing = opts.facing or 2, fuel = opts.fuel or 120, no_tool = opts.no_tool,
  })
  return m, world
end

-- Count all non-air blocks in the region box (default region).
function H.regionBlocks(world, box)
  box = box or { 0, 50, 0, 5, 58, 5 }
  local n = 0
  for x = box[1], box[4] do
    for y = box[2], box[5] do
      for z = box[3], box[6] do
        if world:get(x, y, z) then n = n + 1 end
      end
    end
  end
  return n
end

-- Items the world has handed to the turtle: everything now in inventory + deposit chest.
function H.itemTotals(m, world)
  local tot = {}
  local function add(name, c) tot[name] = (tot[name] or 0) + c end
  for _, s in pairs(m.turtle_state.inv.slots) do add(s.name, s.count) end
  local dep = world:get(-1, 59, 0)
  for _, s in pairs(dep.inv.slots) do add(s.name, s.count) end
  return tot
end

-- Every dig/move/place the turtle ever did must be inside the work box or the home cell.
function H.violations(world, box)
  box = box or { 0, 50, 0, 5, 58, 5 }
  local bad = {}
  for _, e in ipairs(world.log) do
    local inBox = e.x >= box[1] and e.x <= box[4] and e.y >= box[2] and e.y <= box[5]
      and e.z >= box[3] and e.z <= box[6]
    local isHome = e.x == -1 and e.y == 58 and e.z == 0
    if e.op == "dig" and not inBox then bad[#bad + 1] = e end
    if e.op == "move" and not (inBox or isHome) then bad[#bad + 1] = e end
    if e.op == "place" then bad[#bad + 1] = e end
  end
  return bad
end

return H
