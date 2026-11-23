-- config.lua: defaults, overridden by /colony/config.cfg (a data file, see store.serialise).
-- The API key is never kept here; it lives in CC `settings` on the machine.
local store = require("colony.lib.store")

local M = {}

M.defaults = {
  -- Approved mining area (inclusive box). The bootstrap supplies this.
  region = { x1 = 0, y1 = 50, z1 = 0, x2 = 5, y2 = 58, z2 = 5 },
  -- Parking cell next to the region. The deposit chest is directly above it
  -- and the fuel chest directly below it (facing then does not matter for
  -- chest access). `f` is the direction of the only open horizontal side (the
  -- exit), used to re-learn facing when the turtle is at home.
  home = { x = -1, y = 58, z = 0, f = 1 },
  deposit_dir = "up",
  fuel_dir = "down",

  fuel_items = { ["minecraft:coal"] = 80, ["minecraft:charcoal"] = 80, ["minecraft:coal_block"] = 800 },
  keep_fuel_items = 8,       -- fuel items the turtle may carry back out
  refuel_target = 1000,     -- fuel level to refuel to at home
  fuel_margin = 40,         -- spare fuel kept on top of the way home
  min_free_slots = 2,       -- go home to deposit when fewer slots are free

  max_skipped_cells = 20,   -- give up (halt) if this many cells cannot be mined
  protected_patterns = {    -- never dig blocks whose id contains any of these
    "chest", "barrel", "shulker", "spawner", "bed", "sign", "furnace", "hopper",
    "dropper", "dispenser", "command_block", "drawer", "controller", "computer",
    "turtle", "modem", "cable", "pipe", "conduit", "portal", "bedrock",
  },
  gps = { enabled = false, offset = { 0, 0, 0 } },
  log_max_bytes = 24000,
  dig_log = true,           -- record every dig in /colony/digs.log
  dig_log_max_bytes = 64000,

  -- M2. role: "coordinator" on the coordinator computer (or a /colony/coordinator
  -- marker file). A turtle with `site` set is a networked worker; a turtle
  -- without `site` runs the M1 standalone loop on `region`.
  role = nil,
  site = nil,
  net = {
    coordinator = nil,      -- coordinator computer id; nil = rednet.lookup("colony", "coordinator")
    modem_side = nil,       -- nil = the first wireless modem found
    timeout = 2,            -- first reply wait (s); doubles per retry
    tries = 4,
    backoff_max = 16,
    progress_every = 8,     -- cells between progress reports
    outbox_max = 32,        -- queued reports kept while the coordinator is silent
    silent_max = 60,        -- longest pause (s) between tries while it is silent
  },
  update = { enabled = true, check_s = 600 },
  -- M3 fabricator (role = "fabricator"). me.target: where the ME bridge exports to,
  -- as seen from the bridge block ("@up" = the turtle standing on the bridge).
  me = { side = nil, target = "@up" },
  fabricator = { buffer = "front", poll_s = 3, timeout_s = 900, attempts = 2, cook_s = 10,
    furnace = true, furnace_block = "minecraft:furnace", home_block = "advancedperipherals:me_bridge" },
  -- coordinator only
  jobs = nil,               -- craft jobs: { {id=, item=, n=, why=}, ... } (ids are stable)
  sites = nil,              -- { {id=, home={x,y,z,f}, boxes={ {x1..z2}, ... }}, ... }
  lease_s = 300,
  status_every_s = 10,
}

local function merge(dst, src)
  for k, v in pairs(src) do
    if type(v) == "table" and type(dst[k]) == "table" then merge(dst[k], v) else dst[k] = v end
  end
  return dst
end

local function copy(t)
  if type(t) ~= "table" then return t end
  local r = {}
  for k, v in pairs(t) do r[k] = copy(v) end
  return r
end

function M.load(path)
  local cfg = copy(M.defaults)
  path = path or "/colony/config.cfg"
  if fs.exists(path) then
    local f = fs.open(path, "r")
    local text = f and f.readAll() or ""
    if f then f.close() end
    local t = store.unserialise(text)
    if type(t) == "table" then merge(cfg, t) end
  end
  return cfg
end

-- Returns nil if ok, or a message describing the first problem.
function M.validate(cfg)
  local r = cfg.region
  for _, k in ipairs({ "x1", "y1", "z1", "x2", "y2", "z2" }) do
    if type(r[k]) ~= "number" then return "region." .. k .. " must be a number" end
  end
  if r.x1 > r.x2 or r.y1 > r.y2 or r.z1 > r.z2 then return "region corners out of order" end
  local h = cfg.home
  if type(h.x) ~= "number" or type(h.y) ~= "number" or type(h.z) ~= "number" then return "home needs x,y,z" end
  if h.f == nil or h.f < 0 or h.f > 3 then return "home.f must be 0..3" end
  if h.exits ~= nil then
    if type(h.exits) ~= "table" or #h.exits == 0 then return "home.exits must be a non-empty list" end
    for _, d in ipairs(h.exits) do
      if type(d) ~= "number" or d < 0 or d > 3 then return "home.exits entries must be 0..3" end
    end
  end
  if cfg.deposit_dir == cfg.fuel_dir then return "deposit_dir and fuel_dir must differ" end
  if cfg.site ~= nil and type(cfg.site) ~= "string" then return "site must be a string" end
  if type(cfg.net) ~= "table" or type(cfg.update) ~= "table" then return "net and update must be tables" end
  return nil
end

return M
