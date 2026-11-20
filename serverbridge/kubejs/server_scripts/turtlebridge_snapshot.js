// turtlebridge_snapshot.js
//
// STATUS: UNTESTED and NOT DEPLOYED. Optional. Installed only by the owner with
// serverbridge/deploy/install-kubejs-exporter.sh (see docs/SERVER_BRIDGE.md).
//
// ACTIVATION: takes effect on the NEXT SERVER RESTART. Do not use /reload for it.
// Nothing here depends on /reload: the exports start from ServerEvents.loaded, which
// KubeJS fires from NeoForge's ServerStartingEvent (KubeJSServerEventHandler.serverStarting,
// checked with javap), i.e. once per server start and NOT on /reload. Tick and command
// handlers are registered when the script loads at startup. If someone else runs
// /reload later, recipe_ids.json is not refreshed until the next restart.
//
// Written against the versions installed on the server:
//   KubeJS 2101.7.2-build.381, Rhino 2101.2.8-build.91, NeoForge 21.1.266, MC 1.21.1.
// API facts this relies on (checked by reading those jars with javap, not by running it):
//   - JsonIO.read(path) / JsonIO.write(path, obj); paths resolve against the game dir and
//     KubeJS refuses paths outside it (KubeJSPaths.verifyFilePath). The pack's own
//     banlist_script.js uses the same calls.
//   - ServerEvents.loaded / ServerEvents.tick / ServerEvents.basicCommand exist; basicCommand
//     requires permission level 2 (op) on a dedicated server.
//   - MinecraftServer: getTickCount(), getAverageTickTimeNanos(), getPlayerCount(),
//     getMaxPlayers(), getServerVersion(), getAllLevels(), getRecipeManager().getRecipeIds().
//   - Level: dimension().location(), isLoaded(BlockPos), getGameTime(),
//     getCapability(BlockCapability, BlockPos, ctx) (NeoForge ILevelExtension).
//   - Capabilities$ItemHandler.BLOCK, Capabilities$EnergyStorage.BLOCK (NeoForge).
// Assumed (standard KubeJS behaviour, not verified here): kjs$-prefixed methods are callable
// without the prefix (level.getBlock(pos).id, stack.id).
//
// WHAT IT DOES (read-only):
//   - every TB_INTERVAL_TICKS ticks, and on the op command `/kjs turtlebridge_snapshot`
//     (command root inferred from bytecode, check in game), writes
//     kubejs/exported/turtlebridge/server_snapshot.json
//   - once at server start, writes kubejs/exported/turtlebridge/recipe_ids.json
//   - reads the watch list from kubejs/config/turtlebridge_watch.json:
//       { "watch": [ { "name": "fuel_chest", "dimension": "minecraft:overworld",
//                      "x": 100, "y": 64, "z": -20 } ] }
// It never changes blocks, inventories or entities, never runs commands, and never loads
// chunks: a watched position in an unloaded chunk is reported as loaded=false.

const TB_DIR = 'kubejs/exported/turtlebridge/'
const TB_WATCH_FILE = 'kubejs/config/turtlebridge_watch.json'
const TB_INTERVAL_TICKS = 1200 // 60 s at 20 TPS
const TB_MAX_WATCH = 64
const TB_MAX_SLOTS = 54

const $BlockPos = Java.loadClass('net.minecraft.core.BlockPos')
const $ItemHandler = Java.loadClass('net.neoforged.neoforge.capabilities.Capabilities$ItemHandler')
const $EnergyStorage = Java.loadClass('net.neoforged.neoforge.capabilities.Capabilities$EnergyStorage')

function tbLevels(server) {
  let out = {}
  let it = server.getAllLevels().iterator()
  while (it.hasNext()) {
    let level = it.next()
    out[String(level.dimension().location())] = level
  }
  return out
}

function tbReadWatch() {
  let cfg = null
  try {
    cfg = JsonIO.read(TB_WATCH_FILE)
  } catch (e) {
    console.warn('[turtlebridge] cannot read watch list: ' + e)
  }
  if (cfg == null || cfg.watch == null) return []
  let out = []
  for (let i = 0; i < cfg.watch.length && out.length < TB_MAX_WATCH; i++) {
    let w = cfg.watch[i]
    if (w == null || w.name == null || w.dimension == null) continue
    let x = Number(w.x), y = Number(w.y), z = Number(w.z)
    if (isNaN(x) || isNaN(y) || isNaN(z)) continue
    out.push({ name: String(w.name), dimension: String(w.dimension), x: Math.floor(x), y: Math.floor(y), z: Math.floor(z) })
  }
  return out
}

function tbInspect(levels, w) {
  let entry = { name: w.name, dimension: w.dimension, x: w.x, y: w.y, z: w.z, loaded: false }
  let level = levels[w.dimension]
  if (level == null) {
    entry.error = 'unknown dimension'
    return entry
  }
  let pos = new $BlockPos(w.x, w.y, w.z)
  if (!level.isLoaded(pos)) return entry // never force-load
  entry.loaded = true
  let block = level.getBlock(pos)
  entry.block = String(block.id)
  let be = block.getEntity()
  entry.block_entity = be == null ? null : String(block.getEntityId())

  let items = level.getCapability($ItemHandler.BLOCK, pos, null)
  if (items != null) {
    let slots = items.getSlots()
    let list = []
    for (let s = 0; s < slots && s < TB_MAX_SLOTS; s++) {
      let stack = items.getStackInSlot(s)
      if (!stack.isEmpty()) list.push({ slot: s, id: String(stack.id), count: stack.getCount() })
    }
    entry.inventory = { slots: slots, items: list, truncated: slots > TB_MAX_SLOTS }
  }
  let energy = level.getCapability($EnergyStorage.BLOCK, pos, null)
  if (energy != null) {
    entry.energy = { stored: energy.getEnergyStored(), max: energy.getMaxEnergyStored() }
  }
  return entry
}

function tbWriteSnapshot(server) {
  let levels = tbLevels(server)
  let mspt = server.getAverageTickTimeNanos() / 1000000.0
  let watch = []
  let entries = tbReadWatch()
  for (let i = 0; i < entries.length; i++) {
    try {
      watch.push(tbInspect(levels, entries[i]))
    } catch (e) {
      watch.push({ name: entries[i].name, error: String(e) })
    }
  }
  let overworld = levels['minecraft:overworld']
  JsonIO.write(TB_DIR + 'server_snapshot.json', {
    schema: 'turtlebridge.snapshot/1',
    generated_at_ms: Date.now(),
    tick: server.getTickCount(),
    game_time: overworld == null ? null : overworld.getGameTime(),
    server: {
      version: String(server.getServerVersion()),
      player_count: server.getPlayerCount(),
      max_players: server.getMaxPlayers(),
      mspt: Math.round(mspt * 100) / 100,
      tps: Math.round(Math.min(20, 1000 / Math.max(mspt, 0.001)) * 100) / 100
    },
    dimensions: Object.keys(levels),
    watch: watch
  })
}

function tbWriteRecipeIds(server) {
  let ids = []
  let it = server.getRecipeManager().getRecipeIds().iterator()
  while (it.hasNext()) ids.push(String(it.next()))
  JsonIO.write(TB_DIR + 'recipe_ids.json', { generated_at_ms: Date.now(), count: ids.length, ids: ids })
}

ServerEvents.loaded(event => {
  try {
    tbWriteRecipeIds(event.server)
    tbWriteSnapshot(event.server)
  } catch (e) {
    console.warn('[turtlebridge] startup export failed: ' + e)
  }
})

ServerEvents.tick(event => {
  let server = event.server
  if (server.getTickCount() % TB_INTERVAL_TICKS != 0) return
  try {
    tbWriteSnapshot(server)
  } catch (e) {
    console.warn('[turtlebridge] snapshot failed: ' + e)
  }
})

ServerEvents.basicCommand('turtlebridge_snapshot', event => {
  try {
    tbWriteSnapshot(event.getLevel().getServer())
    event.respond(Text.of('turtlebridge snapshot written'))
  } catch (e) {
    event.respond(Text.of('turtlebridge snapshot failed: ' + e))
  }
})
