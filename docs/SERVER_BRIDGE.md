# Server bridge: an MCP server for the colony's Claude agents

Date: 2026-11-19. Status: **built and tested locally (read-only tools); nothing deployed; alex-server untouched.**

Labels: **[verified]** read in a primary source this session (jar bytecode via `javap`, live config over read-only ssh, official docs); **[inferred]** follows from verified facts; **[assumed]** not checked, must be confirmed before relying on it.

---

## 1. Summary

- `serverbridge/` is a Python MCP server (`turtlebridge`, official MCP Python SDK 2.3.0) with **15 tools, all read-only**. Each one is annotated `readOnlyHint: true`. It answers questions from local files only: the pack recipe/loot index, the Star closure, copies of server config files, a **copy of the world save** (blocks, heightmaps, chests and machines, FTB claims) and the JSON snapshots that an optional KubeJS script would export.
- It runs over **stdio for Claude Code**, and over **streamable HTTP behind HTTPS with a bearer token** for the Anthropic Messages API MCP connector. In the HTTP setup Anthropic calls the bridge, so turtles never contact it directly and the CC `$private` deny rule doesn't matter.
- **Recommendation:** first run the offline-copy approach (option A in §3): no server mod or script, no lag, nothing on the server changes. Add the KubeJS exporter (option B) later, and only if you approve it, for live data (TPS, loaded chunks, current inventories). Leave RCON (option C) for later, behind an allowlist and your approval.
- **No world-affecting tools were built.** §6 lists them with their risks; each one needs your explicit approval.
- Tests: `25 passed` (`serverbridge/tests`, no game server and no network; a socket guard fails any test that tries to connect).

## 2. Research findings

### 2.1 Live server (read-only ssh)

| Fact | Status |
|---|---|
| Runs in Docker (`itzg/minecraft-server:latest`, `AUTO_CURSEFORGE`, watchtower auto-updates), game port published as 25566 | verified (`compose.yaml`, secrets redacted when read) |
| `enable-rcon=true`, `rcon.port=25575`, **not** published to the host (only 25565 listens). itzg ships `rcon-cli` inside the container; watchtower already uses it | verified |
| BlueMap is installed and published at a public HTTPS hostname through the `swag` reverse proxy, so a proxy path for a public bridge already exists | verified (compose comments, `bluemap/web/maps/*`) |
| KubeJS `kubejs/config/web_server.json`: built-in web server `enabled: false` | verified |
| FTB Chunks claims in `world/ftbchunks/<team>.snbt` (`chunks: {dim: [{x,z,time,force_loaded?}]}`), team names in `world/ftbteams/party/*.snbt` | verified |
| Modded dimensions save to `world/dimensions/<ns>/<path>/region`, the Nether to `DIM-1/region`, the End to `DIM1/region` | verified |
| CC computer files are on disk at `world/computercraft/computer/<id>/` | verified (listing only) |
| `server_banlist_config.json` (pack banlist): empty, so no CC/AP items are banned | verified |
| `spark` is installed, so `spark tps` gives detailed TPS through RCON | verified (jar present) |
| CC HTTP config: `$private` deny, `*` allow, 16 MB download, 4 MB upload, 4 websockets. CC 1.120.2 has **no per-rule timeout**; the timeout is the per-request value the Lua code passes | verified (config + `PartialOptions` bytecode) |

### 2.2 KubeJS 2101.7.2-build.381 (Rhino 2101.2.8), read from the jar

| Capability | Finding | Status |
|---|---|---|
| Custom commands | `ServerEvents.commandRegistry` (raw brigadier), plus `ServerEvents.basicCommand(id)` (requires **permission 2 / op** on a dedicated server) and `basicPublicCommand(id)` (anyone). The basic commands are registered under a `kjs` root; the exact syntax is untested | verified (bytecode); syntax inferred |
| File I/O | `JsonIO.read/write(path, obj)`; string paths resolve against the game dir, and `verifyFilePath` throws *"You can't access files outside Minecraft directory!"*. `write` is delete-then-write (**not atomic**). The pack's `banlist_script.js` uses it in production | verified |
| Network | Class filter denies `java.net`, `java.io`, `java.nio`, `io.netty`, `sun`. **Scripts cannot make HTTP calls or open sockets** | verified (`kubejs.classfilter.txt`) |
| Java access | `Java.loadClass` allowed for `net.minecraft.*`, `net.neoforged.*` (except fml/coremod), `java.util`, `dev.latvian.mods.kubejs.*` | verified |
| Events | `ServerEvents.loaded/tick/afterRecipes/commandRegistry`, `LevelEvents.tick/loaded/saved`, `BlockEvents.*`, plus native NeoForge events (the pack uses `NativeEvents` with `ChunkEvent$Load`) | verified |
| World queries | `level.getBlock(pos)` returns `LevelBlock` (id, properties, `getEntity`, `getEntityData` NBT, `getInventory`); `server.getLevel(rl)`, `getPlayers`, `runCommandSilent` (world-affecting!) | verified |
| Inventories/energy | NeoForge `level.getCapability(Capabilities$ItemHandler.BLOCK / $EnergyStorage.BLOCK, pos, ctx)`; `IItemHandler.getSlots/getStackInSlot`, `IEnergyStorage.getEnergyStored/getMaxEnergyStored` | verified (NeoForge 21.1.266 jar) |
| Load safety | `Level.isLoaded(BlockPos)` exists. `getBlock` on an unloaded position would load the chunk, so it must be guarded | verified API; load behaviour inferred |
| Recipes | `RecipeManager.getRecipeIds()` / `byKey()`; KubeJS adds `getRecipeIdMap()`. This tells us which of the index's 9,256 `condition_unevaluated` recipes really loaded | verified |
| TPS | `MinecraftServer.getAverageTickTimeNanos()`, `getTickTimesNanos()`, `getPlayerCount()` | verified (MC 1.21.1 jar) |
| Built-in web server | `LocalWebServer` (tinyserver) with `/api/registries`, `/api/tags`, `/api/browse/{dir}` (logs, scripts), **`/reload`**. It binds 127.0.0.1 unless `public_address` or `auth` is set. Scripts cannot add endpoints (Java plugin only) | verified (strings); not tried |
| `/kubejs eval` | Exists (op only): runs arbitrary JS. **Anyone with RCON can run code on the server** | verified (command tree strings) |
| Calling `kjs$` methods without the prefix (`block.id`, `stack.id`) | standard KubeJS behaviour | assumed |

### 2.3 MCP and the Anthropic API

- Python SDK 2.3.0: `MCPServer`, `@mcp.tool(annotations=ToolAnnotations(...))`, `run()` (stdio) or `streamable_http_app(transport_security=...)`. The DNS-rebinding guard returns 421 for unknown `Host` headers, so a public hostname must be allowlisted. **[verified, Context7 + installed package]**
- **MCP connector** (Messages API, beta header `mcp-client-2025-11-20` or the newer `mcp-client-2026-09-15`): the request needs `mcp_servers: [{type: "url", url: "https://...", name, authorization_token}]` **plus** `tools: [{type: "mcp_toolset", mcp_server_name}]`. The URL must start with `https://` and be publicly reachable. Only tool calls are supported. Not ZDR-eligible. **[verified, platform.claude.com docs]**

## 3. Architecture options

| | Option | How | Pros | Cons |
|---|---|---|---|---|
| **A** | **Offline reads of copies** (built) | rsync world region files, `ftbchunks/`, `ftbteams/` and CC/AP configs from the server to a bridge directory every N minutes; the bridge parses Anvil/SNBT/TOML | Zero load on the game; no server code; works today; read-only by construction | Up to one autosave interval stale (~5 min, plus the sync period); copying a region file mid-write can catch a torn chunk (reported as unreadable, not fatal) |
| **B** | **KubeJS exporter** (script written, untested) | `serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js` writes `kubejs/exported/turtlebridge/*.json` every 60 s and on an op command; the bridge reads the files (`server_snapshot` tool) | Live TPS/players, real inventories and energy of *loaded* watched blocks, real loaded-recipe list | Code running inside the server thread (small, capped, try/catch); a pack update may touch `kubejs/`; needs your approval and a restart or `/reload` |
| **C** | **RCON, allowlisted** (not built) | Bridge sends only fixed read-only commands (`list`, `spark tps`, `forceload query`, `data get block X Y Z`, `execute if loaded`) through `docker exec atm10 rcon-cli` or a localhost-published RCON port | Fresh data on demand without a script | **RCON is full op** (it can run `/kubejs eval`, `/give`, `/tp`), so a bug or a leaked password is total compromise; the allowlist is the only safety; needs a config change |
| D | KubeJS built-in web server | Enable `web_server.json` | Registry/tag queries for free | Exposes `/reload` and file browsing; dev feature; no custom endpoints. **Not recommended** |
| E | Server mod or plugin with its own HTTP API | Java mod | Most capable | Out of scope: Java build, update burden with the pack, highest risk |
| F | BlueMap data | Read the public map's tiles/markers | Already public; terrain overview | Tiles are rendered geometry, not block ids; `live/players.json` leaks player positions |
| G | Turtle-observed map | Turtles post `inspect`/geo-scanner results; the bridge stores them and plans on them | Fair by construction (only what turtles saw) | Partial coverage; needs an ingestion endpoint (a write to bridge state, not to the world) |

**Recommendation:** run **A** now (built and tested), restricted to approved regions with `hide_ores` on. Add **B** after you review the script; it closes the "is this recipe really loaded" gap and gives live inventories. Treat **C** as a later step that needs approval, used only for `spark tps`/`list` if B isn't enough. Keep **G** as the long-term fair-play source of truth, with A for planning (the world-tool API is the same either way).

### Reaching the bridge from turtles (the `$private` rule)

```
turtle (CC) --http.post--> api.anthropic.com  (public; allowed by "*")
                               | MCP connector, Authorization: Bearer <token>
                               v
        https://<bridge public host>/mcp   (swag reverse proxy on alex-server, TLS)
                               v
        turtlebridge --transport http on 127.0.0.1:8765 (reads copies only)
```

Turtles never call the bridge, so `$private` doesn't need to change. The coordinator's Lua request adds `mcp_servers` + `mcp_toolset` and the beta header. Keep the Lua request's timeout under the 60 s budget: bridge tools answer in milliseconds (measured: world queries < 0.1 s, the first recipe query ~0.4 s while the 34 MB index loads), so the model's own time dominates. Alternatives: (1) the coordinator calls Claude, and only Claude Code on your PC uses stdio; (2) allow one specific host in CC's HTTP rules (a config change; it widens what every computer on the server can reach, so it is not recommended).

## 4. Tool catalogue

All tools below are **READ-ONLY INFO**. None changes the world, sends a command, or loads a chunk.

| Tool | What it answers | Backed by |
|---|---|---|
| `recipe_lookup(item, include_inactive, limit)` | JEI-style recipes: machine (recipe type), `turtle_craft`, ingredients, machine params, NeoForge conditions, status (active / conditional_unevaluated / disabled / removed by KubeJS), `loaded_in_game` when B is deployed | `data/recipe_index.json` (+ `recipe_ids.json`) |
| `recipe_tree(item, depth≤8, count)` | Ingredient tree, one recipe per node (the closure's choice, else own-mod crafting first), craft counts, stop reasons | recipe index, closure |
| `item_sources(item)` | Mob/block/chest loot tables, loot modifiers, HNN fabricator drops, Star-closure classification | `data/loot_index.json`, closure |
| `item_tags(item_or_tag)` | Tags of an item / members of a tag | recipe index tags |
| `star_status(route, limit)` | Route A/B summary: node counts by method and turtle class, blocked/hard list, top raw materials | `atm_star_closure.json`, raw totals |
| `server_config(name)` | List or read CC/AP config copies; CC summary (HTTP rules, `$private`, fuel) | `--config-dir` copy |
| `server_snapshot(watch_name)` | Live TPS/MSPT, players count, watched blocks' inventory/energy, staleness | option B files |
| `bridge_info()` | Versions, which inputs are configured | — |
| `world_info()` | Approved regions, `hide_ores`, own team | `--world-policy` |
| `block_at(dim,x,y,z)` | Block id + properties + chunk claim | world copy |
| `block_entity_at(dim,x,y,z)` | Saved inventory slots and energy-like numbers of a chest/machine | world copy |
| `surface_map(dim,x0,z0,x1,z1)` | Heights + top blocks, ≤ 64×64 | world copy heightmaps |
| `find_blocks(dim, c1, c2, id, limit)` | Positions of a block id in a box ≤ 64³; **ore searches refused** while `hide_ores` is on | world copy (palette pre-filter) |
| `claims_in_area(dim, …)` | FTB claims/force-loads, own vs other team | `ftbchunks/`, `ftbteams/` copies |
| `plan_path(dim, start, goal, allow_dig, avoid_fluids)` | Turtle route as run-length moves (`+x`×5…), dig count; never enters block entities, bedrock-like blocks, other teams' claims or unknown chunks | world copy + claims |

Guards for every world tool: the query must lie inside an approved region from the policy file (`serverbridge/world_policy.example.json`); results are size-capped; ores show as `hidden:ore` unless you set `hide_ores: false`; data is untrusted (bounded NBT/SNBT parsers, nothing is executed).

## 5. Running it locally

```bash
cd ~/MineTurtleAgent/serverbridge
python3 -m venv .venv && .venv/bin/pip install -e '.[test]'
.venv/bin/python -I -m pytest -q tests                        # 25 passed
```

Add to Claude Code (stdio, project scope):

```bash
cd ~/MineTurtleAgent
claude mcp add --scope project --transport stdio turtlebridge -- \
  serverbridge/.venv/bin/python -I -m turtlebridge.server \
  --data-dir data --config-dir serverbridge/config-copy \
  --snapshot-dir serverbridge/snapshots --world-policy serverbridge/world_policy.json
```

The optional inputs can be left out; tools that need them then return a clear error. To get the copies, run these on your PC; they only read from alex-server:

```bash
mkdir -p serverbridge/config-copy serverbridge/world-copy
rsync -a alex-server:/opt/minecraft/atm10/data/config/computercraft-server.toml serverbridge/config-copy/
rsync -a alex-server:/opt/minecraft/atm10/data/config/Advancedperipherals serverbridge/config-copy/
# only the regions covering your approved area, e.g. r.1.0 = blocks x 512..1023, z 0..511
rsync -a alex-server:/opt/minecraft/atm10/data/world/region/r.1.0.mca serverbridge/world-copy/region/
rsync -a alex-server:/opt/minecraft/atm10/data/world/ftbchunks alex-server:/opt/minecraft/atm10/data/world/ftbteams serverbridge/world-copy/
cp serverbridge/world_policy.example.json serverbridge/world_policy.json   # edit regions + own_team
```

`world-copy/`, `config-copy/`, `snapshots/` and `.venv/` are git-ignored. No API keys are in the repo; the HTTP mode reads its token from `TURTLEBRIDGE_TOKEN`.

## 6. World-affecting tools: NOT built, need your explicit approval

| Proposed tool | Risk |
|---|---|
| `run_command(cmd)` (RCON / KubeJS `runCommand`) | Full op: `/give`, `/tp`, `/fill`, `/kubejs eval`. One prompt-injected or mistaken call can wreck the world or other players' bases. Never with free-form input |
| `give_item`, `set_block`, `fill` | Obvious cheating; can delete other players' builds; bypasses the colony's own effort, which is the point of the project |
| `teleport_turtle` / `forceload` | Bypasses travel and chunk-loading rules; force-loading costs server TPS for everyone and FTB limits it per team (25) |
| `/reload` (KubeJS or vanilla) | Lag spike for all players; a broken script can disable pack recipes |
| Writing turtle files directly in `world/computercraft/computer/<id>` | Bypasses CC; files are cached while computers run, so writes can be lost or corrupt state |
| Ingestion endpoint for turtle observations (option G) | Writes only bridge state, not the world; still needs auth and rate limits. Low risk, but say yes before I build it |

## 7. Deployment the USER would run (each step needs your approval; none has been done)

**Step 1, bridge as a localhost service on alex-server, fed by copies (option A).**

```bash
ssh alex-server
mkdir -p ~/turtlebridge && cd ~/turtlebridge
git clone <your repo> repo && python3 -m venv .venv && .venv/bin/pip install -e repo/serverbridge
# periodic read-only copy of the approved region files + claims (adjust r.X.Z list):
crontab -e   # add:
# */5 * * * * rsync -a /opt/minecraft/atm10/data/world/region/r.1.0.mca ~/turtlebridge/world-copy/region/ && rsync -a /opt/minecraft/atm10/data/world/ftbchunks /opt/minecraft/atm10/data/world/ftbteams ~/turtlebridge/world-copy/
openssl rand -hex 32 > ~/turtlebridge/token && chmod 600 ~/turtlebridge/token
TURTLEBRIDGE_TOKEN=$(cat ~/turtlebridge/token) .venv/bin/python -I -m turtlebridge.server \
  --transport http --host 127.0.0.1 --port 8765 --allowed-host <bridge.public.host> \
  --data-dir repo/data --world-policy ~/turtlebridge/world_policy.json
```

**Step 2, public HTTPS via the existing swag proxy.** Add a `proxy_pass http://<host-ip>:8765;` site for a new subdomain. Swag runs in Docker, so it needs the host's IP on its network, or the bridge must bind that interface. The bearer token is the only auth, so keep it out of logs and rotate it if leaked. Optionally add an nginx `limit_req`.

**Step 3, optional KubeJS exporter (option B).** Review `serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js` first; it is **untested**.

```bash
cp repo/serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js /opt/minecraft/atm10/data/kubejs/server_scripts/
cp repo/serverbridge/kubejs/config/turtlebridge_watch.example.json /opt/minecraft/atm10/data/kubejs/config/turtlebridge_watch.json  # edit positions
# takes effect on next restart (preferred) or `/reload` as op (lag spike)
# then add: --snapshot-dir /opt/minecraft/atm10/data/kubejs/exported/turtlebridge
```

Check the server log for `[turtlebridge]` warnings after the first start.

## 8. Risks

- **Lag:** option A adds none. B adds one capped scan per 60 s (≤ 64 positions × ≤ 54 slots, loaded chunks only) and one recipe-id dump (~80k strings) at start. C's `locate`-style commands can stall a tick, so they are excluded from any allowlist.
- **Security:** a public bridge is protected only by its bearer token plus the Host allowlist; every tool is read-only, so a leak exposes information (base layout, chest contents), not control. RCON and `/kubejs eval` together mean RCON access equals code execution on the server. The pack's local `kubejs/config/web_server.json` carries an `auth` value; leave the KubeJS web server disabled.
- **Staleness:** copies lag behind the game. Every world answer includes `copy_age_seconds`; turtles must re-check with `turtle.inspect()` before acting.
- **Cheating / fair play:** reading the save is omniscient. Mitigations: region gating, `hide_ores` (ore search refused, ores masked), other teams' claims are no-go, no world-affecting tools. Your call: is planning on save data acceptable, or should the world tools switch to turtle-observed data only (G)?
- **Privacy:** claim results include other teams' display names (visible in game on the map anyway); no player names or positions are exported (the snapshot has only a player *count*).
- **Pack updates:** itzg `AUTO_CURSEFORGE` and watchtower may update the pack/image unattended; whether custom `kubejs/` files survive an upgrade is **[assumed]** yes, but unverified.

## 9. Open questions for you

1. Approve option A as is (offline copies + region gating + `hide_ores`)? Which region(s) and dimensions, and which FTB team is the colony's?
2. Is planning on save data fair play, or should world tools use only what turtles have observed (G)?
3. Deploy the KubeJS exporter (B)? Restart or `/reload`?
4. Expose the bridge publicly through swag for the MCP connector (which subdomain?), or keep it Claude-Code-only on your PC?
5. RCON: keep it out entirely, or allow a fixed read-only list (`list`, `spark tps`, `forceload query`)?
6. Any world-affecting tool from §6 you'd ever want? The default is none.

## 10. Files

- `serverbridge/turtlebridge/server.py`: MCP server, CLI, HTTP bearer middleware
- `serverbridge/turtlebridge/data.py`: recipe/loot/closure queries
- `serverbridge/turtlebridge/configs.py`, `snapshot.py`: config copies, KubeJS snapshot reader
- `serverbridge/turtlebridge/world/{nbt,anvil,claims,service}.py`: NBT/SNBT, region reader, FTB claims, policy-gated world queries and A* path planning
- `serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js` (**untested, not deployed**), `serverbridge/kubejs/config/turtlebridge_watch.example.json`
- `serverbridge/schema/server_snapshot.schema.json` + `server_snapshot.sample.json`
- `serverbridge/world_policy.example.json`, `serverbridge/tests/`
