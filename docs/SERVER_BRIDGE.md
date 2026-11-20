# Server bridge: a read-only MCP server for the colony's Claude agents

Revised 2026-11-20 with the owner's decisions. Status: **built and tested locally; nothing deployed; alex-server untouched** (read-only ssh only).

Labels: **[verified]** checked this session in a primary source (jar bytecode via `javap`, live files over read-only ssh, official docs, local test); **[inferred]** follows from verified facts; **[assumed]** not checked.

---

## 1. Decisions applied

| # | Decision | What changed |
|---|---|---|
| 1 | World tools may read all regions and dimensions | Per-region approval gate removed. Size limits kept: surface ≤ 64×64, scans ≤ 64³, claims ≤ 1024 per side, paths ≤ 256 per axis and ≤ 30k search nodes |
| 2 | Saved-world planning is fair; no cheating | Ores are always `hidden:ore`, and there is no CLI switch to reveal them. `find_blocks` refuses ores, spawners, `lootr:*`, suspicious sand/gravel, vaults and other structure markers. Unopened loot (`LootTable`) and other teams' containers never show contents. No "nearest X" tools |
| 3 | KubeJS exporter goes live on the next restart | Script and doc say "restart, never `/reload`". The exports start from `ServerEvents.loaded`, which KubeJS fires from NeoForge `ServerStartingEvent` **[verified, javap of `KubeJSServerEventHandler.serverStarting`]** |
| 4 | Claude Code-only for now; swag later | Stdio over ssh now. The HTTP + bearer-token transport is kept, with a systemd unit template marked "later" |
| 5 | No RCON | No RCON code; it is out of the architecture (§3) |
| 6 | Never write to the world | `test_no_tool_opens_anything_for_writing` runs every tool, intercepts `open`/`io.open`/`os.open` and the delete/rename/mkdir calls, and asserts that nothing opens for writing and every file is byte-identical with an unchanged mtime |
| 7 | Server-side MCP, live data, no client copies | The bridge runs on alex-server and reads `/opt/minecraft/atm10/data/{world,config,kubejs/exported/turtlebridge}` directly, read-only. Claude Code connects with `ssh alex-server … turtlebridge-stdio`. No rsync of the world |

## 2. Architecture

```
PC: Claude Code --stdio over ssh--> alex-server: ~/turtlebridge/bin/turtlebridge-stdio
                                     └ python -I -m turtlebridge.server (read-only)
                                        ├ ~/turtlebridge/data/*.json        (pack recipe/loot/closure index)
                                        ├ /opt/minecraft/atm10/data/world   (region .mca, ftbchunks, ftbteams)
                                        ├ /opt/minecraft/atm10/data/config  (allowlist: CC + AP only)
                                        └ …/kubejs/exported/turtlebridge    (optional exporter output)
Later: turtle coordinator -> api.anthropic.com -MCP connector-> https://<swag host>/mcp -> 127.0.0.1:8765
```

- **Live files, read-only:** region files are opened `rb` only, with no locks. A torn read (truncated payload or bad zlib) is retried 3 times, 50 ms apart, then reported as `unreadable chunk` instead of failing. The chunk cache is keyed on the region file's mtime and size, so rewrites by the game are picked up. Claims are re-read every 30 s. **[verified by tests]**
- **Freshness:** world answers reflect the last autosave (~5 min in vanilla **[assumed default, not checked on this server]**) and carry `file_age_seconds`. Turtles re-check with `turtle.inspect()` before digging.
- **Config tool allowlist:** only `computercraft-server.toml` and `Advancedperipherals/*.toml`. `server.properties` holds the RCON password and is never readable.
- **`$private` rule:** irrelevant now (Claude Code over ssh). Later, the Messages API MCP connector requires a public `https://` URL (beta header `mcp-client-2025-11-20`, or `mcp-client-2026-09-15`) **[verified, platform docs]**: Anthropic calls the bridge through swag, and turtles never call it directly.

## 3. Options considered

| Option | Verdict |
|---|---|
| **Server-side MCP reading live files** (built) | **Chosen.** Adds no game load and needs no game code |
| KubeJS exporter (`serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js`) | **Optional add-on**, untested: TPS/MSPT, player count, the loaded-recipe list, live inventory/energy of ≤ 64 watched positions in loaded chunks. Active from the next restart |
| RCON | **Rejected** (decision 5). It is op-level: `/give`, `/tp`, `/kubejs eval` |
| KubeJS built-in web server | Rejected: exposes `/reload` and file browsing |
| Java mod with an HTTP API | Out of scope |
| Turtle-observed map | Possible later as a fairness upgrade; it would need an ingestion endpoint (writes bridge state only) |

KubeJS facts behind the exporter (javap on 2101.7.2-build.381): `JsonIO.read/write` are restricted to the game dir, and `write` deletes then rewrites (not atomic; the bridge keeps the last good copy). The class filter denies `java.net`/`java.io`/`java.nio`, so scripts have no network access. `basicCommand` requires op. `Level.isLoaded`, NeoForge `getCapability(ItemHandler/EnergyStorage.BLOCK, pos, ctx)`, and `RecipeManager.getRecipeIds()` all exist. **[verified]** Calling `kjs$` methods without the prefix (`block.id`, `stack.id`) is **[assumed]**.

## 4. Tool catalogue (all READ-ONLY INFO)

| Tool | Answers | Source |
|---|---|---|
| `recipe_lookup` | Recipes with machine, `turtle_craft`, ingredients, params, conditions, status, `loaded_in_game` (with exporter) | recipe index |
| `recipe_tree` | Ingredient tree with craft counts, depth ≤ 8 | recipe index + closure |
| `item_sources` | Loot tables, loot modifiers, HNN drops, closure class | loot index |
| `item_tags` | Item ↔ tag | recipe index |
| `star_status` | ATM Star route A/B summary | closure |
| `server_config` | CC/AP config + CC summary (HTTP rules, `$private`, fuel) | live `config/` (allowlist) |
| `server_snapshot` | TPS, players count, watched inventories/energy, staleness | exporter output |
| `bridge_info`, `world_info` | Versions, inputs, fair-play rules, limits | — |
| `block_at` | Block + properties + claim, any dimension | live world |
| `block_entity_at` | Saved inventory/energy; contents hidden for unopened loot and other teams' claims | live world |
| `surface_map` | Heights + top blocks, ≤ 64×64 | heightmaps |
| `find_blocks` | Non-oracle blocks in a ≤ 64³ box; skips other teams' claims | live world |
| `claims_in_area` | FTB claims/force-loads, own vs other team | `ftbchunks/`, `ftbteams/` |
| `plan_path` | Run-length turtle route; never digs block entities, protected blocks, other teams' claims or outside the build height | live world + claims |

**World-affecting tools: none built.** Give/set-block/command/teleport/force-load/`/reload`/writing turtle files would each need explicit approval. Risks: cheating, destroying other players' builds, TPS cost, and full-op exposure through any command channel.

## 5. Deployment checklist (the USER runs these; each step needs your OK)

**On the PC** (copies the code and the static data only, not the world):

```bash
cd ~/MineTurtleAgent/serverbridge && .venv/bin/python -I -m pytest -q tests     # expect 32 passed
rsync -a --delete --exclude .venv --exclude '*.egg-info' --exclude __pycache__ \
  ~/MineTurtleAgent/serverbridge ~/MineTurtleAgent/data alex-server:turtlebridge-src/
```

**On alex-server** (installs into `~/turtlebridge`; writes nothing under `/opt/minecraft`; needs PyPI access):

```bash
ssh alex-server
TB_OWN_TEAM=<colony FTB team uuid, or leave empty> bash ~/turtlebridge-src/serverbridge/deploy/install.sh ~/turtlebridge-src
# prints a read-only self-check (world readable, region count, claims, visible configs)
```

**On the PC, connect Claude Code:**

```bash
# 1. stdout must be clean over ssh (a chatty ~/.bashrc breaks MCP): expect a line starting with {"jsonrpc"
printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' \
  | ssh -T -o BatchMode=yes alex-server turtlebridge/bin/turtlebridge-stdio | head -c 80; echo
# 2. register
claude mcp add --scope user --transport stdio turtlebridge -- \
  ssh -T -o BatchMode=yes -o ServerAliveInterval=30 alex-server turtlebridge/bin/turtlebridge-stdio
claude mcp list
```

**Optional, separate step: KubeJS exporter** (the only step that writes into the server dir; it asks for `yes`):

```bash
ssh alex-server
less ~/turtlebridge-src/serverbridge/kubejs/server_scripts/turtlebridge_snapshot.js   # review first
bash ~/turtlebridge-src/serverbridge/deploy/install-kubejs-exporter.sh ~/turtlebridge-src
nano /opt/minecraft/atm10/data/kubejs/config/turtlebridge_watch.json                  # your positions
# active on the NEXT SERVER RESTART (do not /reload); afterwards:
ls /opt/minecraft/atm10/data/kubejs/exported/turtlebridge/ && grep turtlebridge /opt/minecraft/atm10/data/logs/latest.log
```

**Later (swag):** create a token (`openssl rand -hex 32 > ~/turtlebridge/token; chmod 600`), put the public host into `deploy/turtlebridge-http.service`, enable it as a user unit, and add a swag `proxy_pass` to the host's `127.0.0.1:8765` (swag runs in Docker, so it needs a route to the host). This is not needed now.

## 6. Rollback

- PC: `claude mcp remove --scope user turtlebridge`.
- Server bridge: `bash ~/turtlebridge-src/serverbridge/deploy/uninstall.sh` (deletes `~/turtlebridge` after a `yes`), then `rm -rf ~/turtlebridge-src`. The game is unaffected, because the bridge only ever read files.
- Exporter: `bash ~/turtlebridge-src/serverbridge/deploy/install-kubejs-exporter.sh ~/turtlebridge-src --uninstall`, then restart the server. Optionally delete `kubejs/config/turtlebridge_watch.json` and `kubejs/exported/turtlebridge/`. A replaced older copy is kept as `*.bak.<time>`.

## 7. Risks

- **Load:** the bridge competes for disk reads only (the 64³ scan cap, the 30k-node path cap, and cached chunks). The exporter does one capped scan every 60 s plus one recipe-id dump (~80k strings) at start.
- **Security:** stdio over ssh uses your existing key; no new port. The later HTTP mode is protected only by its token, and leaking it exposes read-only information (base layouts, own chests).
- **Fair play:** decisions 1 and 2 are encoded in code and tests. Searches that skip block entities are cheap, but a determined caller could still map terrain with many `block_at` calls; that is accepted per decision 2.
- **Pack updates:** itzg `AUTO_CURSEFORGE` and watchtower update unattended; whether the extra `kubejs/` files survive an update is **[assumed]** yes, unverified.

## 8. Not verified

- The exporter has never run (no test server); `kjs$` prefix-less calls are assumed. The `basicCommand` path is assumed to be `/kjs turtlebridge_snapshot`. Whether all levels exist at `ServerStartingEvent` is **[inferred]**.
- `install.sh`, the launcher and the exporter installer were tested locally against a fake server dir, not on alex-server. PyPI reachability from alex-server and `~/.bashrc` stdout cleanliness over ssh are unchecked.
- Torn-read handling is tested with simulated corruption, not against a live autosave.

## 9. Files

`serverbridge/turtlebridge/{server,data,configs,snapshot}.py`, `serverbridge/turtlebridge/world/{nbt,anvil,claims,service}.py`, `serverbridge/kubejs/…` (exporter + watch example), `serverbridge/schema/` (snapshot schema + sample), `serverbridge/deploy/{install.sh, install-kubejs-exporter.sh, uninstall.sh, turtlebridge-http.service, requirements.lock}`, `serverbridge/tests/`.
