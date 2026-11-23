# PROGRESS

Last updated 2026-11-21. Pack: ATM10 8.6 (NeoForge 21.1.266, MC 1.21.1). See `docs/PHASE0_REPORT.md`
for the feasibility report and `docs/TREE_ANALYSIS.md` for the closed recipe tree.

## Milestone status

| Milestone | Status |
|---|---|
| Phase 0 research + feasibility | done, reviewed with the user |
| M1 one durable turtle | **done in the real game (2026-11-20): two full mining runs, 3 interrupt tests passed; see below** |
| M2 coordinator + workers + GPS | **done in the real game (2026-11-21): 2 workers, 3 boxes, ledger == chests; see below** |
| M3 self-replication | design + zone/hub approved 2026-11-21; **M3a passed in game 2026-11-22 (0.3.0-m3a); M3b passed in game 2026-11-22 (0.3.1-m3b); M3c passed in game 2026-11-23 (0.3.3-m3c); M3d passed on the dev server; M3e passed on the dev server 2026-11-23 (0.3.5-m3e)** |
| M4 storage + autocraft (AE2 via me_bridge) | not started |
| M5+ progression | not started |

## M1: what works (tested)

- `colony/lib/store.lua`: two-slot checksummed persistence. Crash at every operation of a save never loses the last good state.
- `colony/lib/nav.lua`: dead reckoning with a write-ahead intent record. After a crash the fuel counter tells whether the last move happened. Region gate and liquid refusal on every step.
- `colony/lib/region.lua`: hard geofence. Nothing outside the approved box (plus the home cell) is entered or dug. Protected block names (chests, spawners, machines...) are never dug.
- `colony/lib/fuel.lua`, `inv.lua`: refuel from inventory and from the fuel chest, deposit into the deposit chest only. Items are never dropped into the world.
- `colony/skills/mine_region.lua`: serpentine layer mining; progress is one integer saved per cell.
- `colony/core.lua` + `startup.lua`: boot, reconcile, calibrate, run. Any doubt means halt and report (no prompts).
- `sim/mockcc.lua`: deterministic CC turtle simulator with crash injection before/after any turtle call or file write.
- Real CC runtime check: all modules load and the store round-trips under CraftOS-PC (Cobalt).

### Test results (`lua5.2 tests/run_tests.lua`)

- 12 tests pass. Mining clears the region, accounts for every item, never touches anything outside the box, skips lava, never digs a chest in the region, halts cleanly with no fuel or a full chest.
- Crash injection, sampled (every ~13th op, before and after): 550 scenarios, 0 halts, all correct.
- Crash injection, **exhaustive** (`EXHAUSTIVE=1 lua5.2 tests/run_tests.lua recovery`): 7,132 scenarios, all correct except **16 safe halts (0.2%)**. Cause: a crash during a *turn* at a spot where the turtle knows nothing about its neighbours, so facing cannot be re-learned from detect(). The turtle stands still and reports. GPS (M2) removes this case.

## M1 in-game result (2026-11-20, site A, computer id 5)

- First attempt (computer 9): halted with "too many unreachable cells". Cause found by reading its log from the server: every cell failed with "No tool to dig with" (pickaxe not equipped). Nothing outside the box was touched. Code changes made because of it: the turtle now halts after 5 identical non-obstacle failures (or at once for a missing tool) without marking the cell done, and `colony/reset` clears a halt while keeping the position.
- Second attempt (computer 5, pickaxe equipped, empty fuel tank): learned its facing from the nook, refuelled from the chest, mined all 108 cells (6x9x6 box), 0 skipped cells, serviced at home (deposit + refuel to 1791 fuel) and logged "mine task complete", ending at home (636,26,440). About 4.5 minutes of game time.
- Not yet verified in game: no blocks mined outside the box and all items in the deposit chest (needs a look in game or a read of the saved world); the interrupt tests (the mining task is finished, so they need fresh ground: a second region). The server is live with other players, so NO server restart: use an in-game reboot (Ctrl+R) and a chunk-unload test (walk away mid-dig, come back), and check the state after any natural restart.

## M1 in-game acceptance (2026-11-20) -- result: PASS

Second box (B: x637..642 y18..26 z440..445, dug through the home's east wall, digging real rock):
- 108/108 cells, 0 skips, serviced at home, `mine task complete`. Interrupt tests, all resumed from the saved cell with correct position and facing, no cell lost or repeated: chunk unload/off for about a minute (cell 26 -> 34), in-game reboot mid-dig (boot log: `resuming ... cell 85/108, recovery=ok`).
- World diff (saved region file before vs after, read-only): all 324 cells of box B are air (andesite 156, stone 122, diorite 37, iron 5, antimony 4); no fluids; nook walls and both chests intact; the turtle's coal went 62 -> 8 and the 54 surplus coal blocks are in the deposit chest; item counts in the chest match box B's drops (cobblestone +122, andesite +156, raw_iron +5, raw_antimony +4, diorite +40 = 37 + 3 from old box A).
- Resolved (user confirmed they placed those blocks): 14 other blocks changed at z=439 (old box A's south edge) and one at (636,17,437): a cobblestone column (636,18..24,439), a diagonal dirt/diorite staircase (637..641, 18..23, 439) and one stone cell below the box. The turtle cannot have placed blocks (no place calls in colony code) and can only dig inside its configured box, so the cobblestone and (636,17,437) were not the turtle; the staircase cells were inside old box A and were probably dug by the turtle's repeat run over box A after someone else had built them. The user confirmed they placed them, so nothing outside the approved boxes was changed by the turtle. Also: ~62k "changes" in chunks (36,20)/(37,20) 100 blocks away are most likely a parsing artifact.
- Limitation: a before/after diff cannot say WHO changed a block. Proposed: a capped dig log (every dig coordinate) so the turtle's own record can prove what it touched.
- Bugs found and fixed through in-game runs: no pickaxe halting (early halt + reset tool), fuel hoarding, partial-deposit check, boot logging, home with two exits.

## M3a: ME link, craft(), fabricator, ME ledger (2026-11-21) -- simulator done, not in game yet

Zone + hub approved by the user (see `docs/M3_DESIGN.md`, "Mining zone and hub").

### What was built
- `colony/lib/mebridge.lua`: the only code that calls the AP ME bridge. API read from the 0.8.2a jar
  (bytecode): **target first** in `exportItem(target, filter)`, `"@<dir>"` targets, errors returned as
  `nil, "STATUS"`, `getItem` plain `nil` = none and no pattern. Never throws.
- `colony/lib/craft.lua`: `craft(item, n)` as a persisted plan of steps: `fetch` (ME stock, else ME autocraft
  via `craftItem` + polling `isCrafting`/stock, at most 2 orders) and `grid` (turtle recipe book: ingredients
  fetched recursively, unrelated items parked in a buffer chest because CC needs every non-grid slot empty,
  `turtle.craft`). Progress is measured from inventory counts against a saved base, never from return values,
  so a crash anywhere resumes without double-taking. Withdrawal policy hook: unlimited (log only).
- `colony/lib/recipes.lua`: the turtle recipe book, **empty until M3b** (it will be generated from the pack's
  recipes, not hand-typed). Tests use a small book of their own.
- `colony/fabricator.lua` (role `fabricator`): job_request -> craft -> `me_ledger` entries + `job_done`
  through a persisted outbox (ledger entries never dropped); reuses the worker's request/flush/self-update.
  Sets `shell.allow_disk_startup = false` (it will sit next to the birth disk drive).
- Coordinator: craft `jobs` (from config, stable ids; `C.addJob` for M3c births), handlers `job_request`,
  `job_done`, `me_ledger` (counted once per sender seq), an ME section in `status.txt` (totals out/in + last
  entries with job and reason). Old M2 saved states are upgraded in place.
- Simulator: mock AE2 grid + AP ME bridge (jar semantics, every call a crash point, async crafting with
  `ae_crafting` events), `turtle.craft` with CC's rules, `transferTo` now a crash point.
- `colony/mecheck.lua`: the in-game adapter check (below). Bundles `dist/colony_fabricator.lua` and
  `dist/colony_coordinator_m3a.lua` (coordinator config with the two M3a jobs; overwrites config, keeps .bak).

### Test results (`lua5.2 tests/run_tests.lua`)
- Full suite: 68 passed, 0 failed (~2.3 min). New suite `test_m3a` (12 tests): adapter semantics; mecheck finds `@up` and puts its test item back;
  **M3a acceptance** (4 iron via ME autocraft + 1 pearl from stock arrive, ledger shows both with reason and
  route, ME stock exact); book route (8 sticks from 1 log, nothing else withdrawn, buffer empty); parking of
  unrelated items; job with no route fails with a reason and the next job runs; ME offline 60 s; ME autocraft
  missing items -> failed after 2 tries; 20% loss/10% dup/delays + coordinator reboot.
- Crash injection: `EXHAUSTIVE=1`: every fabricator op, before and after: acceptance 246 scenarios,
  book route 172 scenarios, **0 wrong**. Sampled coordinator crashes: 0 wrong.
- CraftOS-PC (Cobalt): new modules load; mecheck fails cleanly with no bridge.
- Not covered: relative bridge targets (`@front`...) and peripheral-name targets are not modelled in the sim;
  real AE2 crafting timing; a turtle as the export target (mecheck checks it in game).

### In-game steps for M3a (the user)
1. Craft the ExtendedAE wireless connector pair (one craft gives 2) and an AP ME bridge from your ME;
   place one connector touching your ME network at the base, bind both with the wireless tool.
2. In box B: ME bridge at (639,18,442), the other connector touching it (e.g. (640,18,442)); a crafty
   wireless turtle (turtle + crafting table + wireless modem) ON TOP of the bridge at (639,19,442) facing
   north; a chest in front of it at (639,19,441) (any block under it).
3. Fabricator: drag `dist/colony_fabricator.lua` onto it, run it. Before rebooting it, run `colony/mecheck`.
   Claude reads `/colony/mecheck.txt` from the server (read-only) and confirms the target string.
4. Coordinator: drag `dist/colony_coordinator_m3a.lua` onto it and run it (code 0.3.0-m3a + config with the
   two M3a jobs; the old config is kept as config.cfg.bak); reboot it. (`install` from GitHub gives the same
   code but does not change the config.)
   Workers 5 and 9 then self-update to 0.3.0-m3a (no behaviour change for them).
5. Reboot the fabricator. Expect `status.txt`: jobs m3a-iron and m3a-pearl done; ME withdrawals iron 4,
   ender pearl 1, each with its reason. The iron goes through ME autocraft only if your ME has fewer than 4
   ingots and a pattern; otherwise from stock.

## M2 in-game result (2026-11-21) -- PASS

Coordinator id 15, workers: turtle 5 (site A, converted from M1) and turtle 9 (site S, new).
- Tasks A#1 (old box B, walked through), A#2 (box C) and S#1 all done, each completed exactly once.
- Ledger == deposit chests: both chests (Sophisticated Storage) read from the saved world (r.1.0.mca),
  all 14 item types and counts identical to the coordinator ledger (e.g. cobblestone 684, andesite 399, raw copper 40).
- Lease of S#1 expired while turtle 9 was unloaded (> 5 min) near the end; it resumed, finished, counted once.
- Coordinator updated through GitHub `install` to 0.2.1-m2; workers update from it over rednet.
- Setup problems hit: both turtles first had no wireless modem ("worker: no wireless modem"); the site S
  config declared the box side of the nook open while it was solid ("no candidate fits"), fixed in 980424e.
- Observed: some boots log "gps unavailable" (likely GPS hosts' chunks not loaded yet at that moment);
  harmless here (saved position + dead reckoning), but turtles far from the player need GPS hosts that stay loaded.

## M2: coordinator, workers, GPS, ledger, self-update (2026-11-20)

Status: implemented and tested in the simulator and (module level) in CraftOS-PC. **Not run in the real game yet.**

### What was built
- `sim/mockcc.lua`: multi-machine simulator: one world, virtual clock, cooperative scheduler; every machine runs
  its program as a coroutine with its own globals and its own `require` that loads code from its own virtual disk
  (so self-update really changes what runs after a reboot). Wireless rednet (range 64, rising to 384 at altitude),
  seeded loss/duplication/delay, `host`/`lookup`, `gps` (nil with fewer than 4 hosts in range), computers, crash
  injection on any machine at the Nth operation (before/after), reboots keeping the disk. CC event semantics:
  messages that arrive during a turtle action or sleep are discarded, as in CC. The M1 single-machine API is unchanged;
  crashes in it are now sticky (a crash swallowed by a `pcall`, e.g. inside the log writer, re-fires at the next
  operation; before, such crash points silently did not crash, which weakened the M1 crash tests).
- `colony/lib/net.lua`: protocol "colony1" (request/reply with rid, retries, exponential backoff, size/shape checks),
  persisted bounded outbox (coalesces progress and audited snapshots), coordinator reply cache.
- `colony/lib/nav.lua` + `core.lua`: GPS check at boot (adopt GPS if it is an allowed cell, else permanent halt);
  facing candidates are tracked (a crash in a turn leaves 2, not 4); calibration stops as soon as one candidate fits;
  with GPS it steps into a neighbour that is allowed under every candidate (digging it first if it is a box cell)
  and reads the facing from the GPS delta. Without GPS the M1 path runs.
- `colony/coordinator.lua`: tasks (one per box) with leases, worker registry, site ownership, ledger (per chest,
  per-worker sequence numbers), idempotent handlers + persisted reply cache (state and reply saved before replying),
  `/colony/status.txt` (and a monitor if attached), file server for self-update, config validation (no overlapping boxes).
- `colony/worker.lua`: hello, version check/self-update, task_request, mines the box with the M1 skill, progress every
  8 cells, chest audit after each deposit (`peripheral.wrap("top").list()`, delta fallback), task_done, halt reports.
  Refuses (halts) an assigned box outside its own configured `region` or a different home.
- `colony/lib/update.lua`: verify-all, `.new` files, commit file, swap; finished or cleaned up at boot. The bundle uses
  the same protocol. `colony/lib/diglog.lua`: `/colony/digs.log`, capped with one rotation.
- `startup.lua` picks the role; turtles without `site` in their config run M1 unchanged.

### Test results (`lua5.2 tests/run_tests.lua`: 54 passed, 0 failed, about 2.5 min)
- M1's 18 tests still pass (one test changed minimally: it now compares the learned facing with the true facing,
  because calibration no longer turns back to where it started).
- GPS in the M1 scenario: crash at every turn operation (78 scenarios): **0 halts with GPS**, 4 safe halts without.
  **Exhaustive (`EXHAUSTIVE=1`, crash at every one of 4545 operations, both phases = 9090 scenarios): 0 halts with GPS.**
  The same exhaustive run without GPS (M1 path): 16 safe halts (0.18%), all "facing ambiguous (2 candidates)" at the
  same two turn spots (start of a new layer, nothing known around). GPS removes exactly these.
- M2 scenario (2 workers, coordinator, 4 GPS hosts, 2 sites x 2 boxes): all boxes mined, no region violation,
  no turtle bumps, ledger == audited chest == world, each task completed exactly once, dig log covers every dig.
  Also: coordinator reboots, coordinator down 10 minutes, no inventory peripheral (delta ledger), site conflict,
  assignment outside the approved region, no GPS hosts.
- Fuzz (default): 60 single crashes (each machine, both phases), 8 lossy runs (20% loss, 10% dup, delays up to 1.5 s,
  coordinator reboot and a worker crash), 4 runs with a machine crash every 90 s: all finished correctly, 0 safe halts.
  `FUZZ=1`: 360 + 60 + 20 runs, all finished correctly, 0 safe halts, 0 wrong.
- Self-update: update + reboot + finish; corrupted chunks never install (worker keeps mining on old code);
  crash at each of the 136 operations of the update window ends on the new code, never a mix; no update without a
  pinned coordinator id.

### Real-runtime check (CraftOS-PC, Cobalt)
All new modules load; store round trip, checksum identical to lua5.2; net send/receive (loopback), timeouts,
`rednet.host/lookup`; update install/finishPending/cleanup on the real fs; dig log rotation; coordinator handling a
real `task_request` over rednet (and the same rid answered from its cache) with state saved; the coordinator
bundle installs, writes the marker, boots and writes status.txt; the worker bundle refuses to install on a computer.
Differences from the simulator: CraftOS-PC only emulates **wired** modems (`isWireless()` is false), so wireless
range, `gps.locate` trilateration and two separate computers talking were NOT checked in a real runtime (only in the sim).
Hence the new `net.modem_side` option. Real `gps.locate` returns floats: positions are rounded and rejected if
more than 0.1 from a block centre.

### Known gaps / honest limits
- Collisions are avoided by construction (disjoint sites, one worker per site); no shared corridors or locks (M3).
- Rednet sender ids can be spoofed with the raw modem API; the protocol is not authenticated. Self-update only
  trusts a pinned `net.coordinator` id, which stops accidental cross-talk, not a malicious player.
- The ledger tracks deposit chests only (audits are the truth; items taken by players show at the next audit).
- The dig log is written before each dig, so it may list a dig that a crash prevented (never misses one).
- Self-update ships `.lua` files under `/colony` only; it never deletes old files; configs are not distributed;
  the coordinator itself is updated by hand (bundle).
- Without GPS, a turn crash where nothing around is known can still halt (16 of 9090 exhaustive crash points).
- A worker whose site is complete asks again every 60 s; there is no way yet to add boxes without editing the
  coordinator config and rebooting it (new boxes are picked up at its boot).

### Decisions for the user to review
- A worker accepts only boxes inside its own configured `region` (the coordinator cannot widen what a turtle may dig).
- Finished boxes of the same site may be passed through (not dug), so boxes further from home are reachable.
- Self-update needs `net.coordinator = <id>` in the worker config; without it workers mine but never update.
- `deploy/coordinator.cfg` example re-lists the already-mined box B as site A's first box (passage to new boxes
  x643..654). Check these coordinates before use; site B is a template that refuses to start until filled in.
- The M1 bundles in `dist/` were regenerated with the M2 code (M1 behaviour kept for configs without `site`).

## Known gaps / not done (M1)

- **Not run in the real game.** The simulator models CC semantics from the CC:Tweaked source but is not the game. First in-game test is the M1 acceptance test below.
- Facing recovery without GPS can halt (above). Home facing is learned from the home nook (3 walls + open exit), which is a bootstrap requirement.
- Mining only; no charcoal/wood fuel loop yet (fuel comes from coal ore it mines and a fuel chest). Smelting needs a furnace, planned for M1.5/M2.
- No Claude calls, no rednet, no coordinator yet. `claude.lua`/`learner.lua`/`body.lua` are untouched in the repo root; see the reuse guide notes below.
- The repo is not a git repo, so the one-line installer has no URL yet (decision needed).

## Decisions made (no need to ask)

- State format is a checksummed two-slot Lua-literal file, not textutils (portable, testable).
- Chests are above/below the home cell so facing does not matter for chest access.
- Layers three levels thick: the turtle walks the middle layer and digs up and down.
- Never `turtle.back()`: reverse by turning, so every step can be inspected for liquids first.

## Reuse of the existing programs (from review)

Copy: `toAscii`, `splitMessage`, `parseChat` (AP event arg-order workaround), inventory helpers, the `callClaude` request shape (add retry/backoff, usage logging, daily cap). Rewrite: persistence, movement, `run_lua` (needs a sandbox; it can read the API key), memory (unbounded growth). Bugs found: Ctrl+T swallowed in body.lua's tool loop; no usage/budget tracking in learner.lua.

## M1 acceptance test (in game, needs the user)

1. Build the bootstrap: a 6x6x9 region, home nook next to it, chests above and below home (see README).
2. Place the turtle in the nook, stock the fuel chest, install, let it run.
3. Interrupt it mid-dig twice: once with an in-game reboot (hold `Ctrl+R`) and once with a server restart. Expect it to resume, finish, and touch nothing outside the box.

## M3a in-game result (2026-11-22)

- Hub as planned: ME bridge (639,18,442), fabricator = computer 16 on top (bridge on its bottom, workbench
  right, modem left), Sophisticated Storage chest in front. ExtendedAE connector pair base <-> hub linked.
- mecheck (`/colony/mecheck.txt` on 16): isConnected/isOnline true; getItem as the jar said (plain nil for a
  valid id with no stock, `nil, ITEM_NOT_FOUND` for an unknown id); 0 crafting CPUs; no iron ingot pattern.
  exportItem/importItem reach the turtle with `"@up"` (and `"@top"`); every other target gives
  INVENTORY_NOT_FOUND. Config `me.target = "@up"` confirmed.
- First run happened before the connectors were linked (ME showed 0 of everything): both jobs failed cleanly
  with "no route" and stayed failed (no retry by design). Rerun as `m3a-iron-2` / `m3a-pearl-2`: both done
  in under a second, ledger #1 out 4 iron_ingot via stock, #2 out 1 ender_pearl via stock, each with its
  reason, shown in the coordinator's status.txt.
- Workers 5 and 9 self-updated to 0.3.0-m3a.
- Lessons: a job that fails because the ME link is down should wait, not fail (the bridge said isOnline
  false at first). The connector pair draws about 1284 AE/t each at 235 blocks (see `docs/M3_DESIGN.md`).

## M3b: recipe book, furnace route, ME-free crafting (2026-11-22)

Built:
- `tools/make_recipe_book.py` -> `colony/lib/recipes.lua` (24 recipes) from the vanilla data jar,
  NeoForge (c: tags) and CC:Tweaked 1.120.2 (the loaded one; 1.113.1 also sits in mods/, unused). Tags
  become alternative lists. KubeJS checked: no change to these recipes (crafting_table redefined identically).
- Furnace route `colony/lib/furnace.lua` (layout in `docs/M3_DESIGN.md`, "M3b furnace route"): fixed
  10-move round trip, no turns, way home read from the surroundings after a crash.
- `craft.lua`: inventory-first planning, tag alternatives, `smelt` steps (+ coal), `no_me` jobs, waits
  while the ME is offline (bridge `online()` now also checks `isOnline`).
- Coordinator passes `no_me` to the fabricator. Bundle/manifest tools ship only git-tracked files
  (untracked `colony/skills/rexcavate*.lua`, `rectq.lua` appeared on 2026-11-22, not ours; left alone).

Tests: 11 new (book shape, planner, alternatives, furnace route 20 iron, no furnace, no fuel, ME offline
at plan time, acceptance, lossy + coordinator reboot, crash sweeps). Sampled sweeps: furnace route 432
scenarios, acceptance 122, 0 wrong. Not covered: mirrored shaped recipes, modded tag members, a player
or mob standing on the route (moves retry 6 s, then the round fails and is retried).

In-game steps (user):
1. Furnace at (639,21,441) (two above the buffer chest). Keep (639,20,441), (639,22,441) and
   (639,20..22,442) air.
2. Buffer chest: 7 raw iron, 15 cobblestone, 6 sand, 3 oak logs, 1 redstone, 3 diamonds, 10 coal,
   1 ender pearl (the 4 iron + 1 pearl from M3a in the turtle are used first).
3. Coordinator: run `colony_coordinator_m3b.lua`, reboot (adds jobs m3b-turtle, m3b-pick, m3b-modem,
   all `no_me`). Fabricator and workers self-update to 0.3.1-m3b; reboot the fabricator.
4. Expect: all three jobs done, no new ME withdrawals, turtle + pickaxe + modem in the fabricator.

In-game result (2026-11-22): passed. Fabricator 16 self-updated to 0.3.1-m3b and ran m3b-turtle (7 steps:
smelt glass, panes, smelt stone, computer, planks, chest, turtle; the iron was already on hand so no iron
smelt), m3b-pick (3 steps) and m3b-modem (2 steps) in 386 s total, all done, got 1 each. No new ME
withdrawals (ledger still the 2 M3a entries). Workers 5 and 9 self-updated to 0.3.1-m3b. The real
furnace faces, the generated recipes and turtle.craft behaved as in the sim.

## M3c: birth (2026-11-22)

Built: `colony/lib/birth.lua` (fabricator birth step), `colony/bootstrap.lua` (floppy startup) +
`colony/mkfloppy.lua`, coordinator `born` -> `you_are`, birth jobs (`kind = "birth"`, `site`),
`state.births`, nursery sites (no boxes), `retired` boxes. Sim: a turtle placing a turtle creates a
new machine, drop into a turtle, the `computer` peripheral (turnOn/getID), equip/getEquipped, disk drive
+ CC's disk-first boot order.

Tests (9): acceptance (birth -> install -> registered as N1 -> mines its box), birth from raw
materials with no ME, no floppy then a floppy later, occupied birth cell, a stranger turtle at the
floppy is never installed, lossy network, an installed machine next to a floppy runs its own code,
crash sweeps, exhaustive (fabricator 176, newborn 1716 scenarios, 0 wrong; without GPS a crash mid-turn deep in a
box halts with "facing ambiguous", as in M2, so the test world has GPS like the hub).
Unverified in game: a turtle placing a turtle item, turnOn/getID on it, dropping into it, the
newborn's facing (the worker calibrates it anyway).

In-game, first try (2026-11-23):
- The coordinator bundle was first run on computer 12 (GPS host G3, (656,65,445)): it replaced the
  `gps host` startup and started a second coordinator, which stopped at once ("Hostname in use").
  The user restored 12's startup. Installers now refuse to replace a foreign /startup.lua (unless run
  with `force`), check free space first, and delete themselves after installing (checked in CraftOS-PC).
- On computer 15 the install hit "Out of space" (CC limit 1 MB; four old installers held 538 KB);
  nothing was swapped in, rerun after deleting them worked.
- The coordinator came up on 0.3.2-m3c while the fabricator still ran 0.3.1-m3b; the old fabricator took
  `m3c-birth-1` as "craft 1 turtle" (crafted one from ME stock: 1 computer, 1 chest, 3 iron, logged) and
  reported it done; no birth. Fix (0.3.3-m3c): the coordinator hands jobs only to a fabricator on its own
  code version and tells an older one to update first. Retry job `m3c-birth-2`.

In-game result (2026-11-23, 0.3.3-m3c): passed. The fabricator updated itself before taking
`m3c-birth-2`, took 10 coal from the ME (logged), placed the turtle at (639,20,440), loaded it, turned it
on; job done 18 s after it started. The newborn got computer id 18; bootstrap.log: asked once before the
fabricator had reported it, then "I am worker 18, site N1", 25 files (0.3.3-m3c), installed, rebooted.
Worker boot: fresh start at home, facing recovered 0 (north: a placed turtle faces like the
placer). Coordinator: worker 18 site N1 at 639,20,440, fuel 400; "births: turtle 18 -> site N1, config
sent". Site N1 has no boxes yet (M3d). The installer on computer 15 deleted itself as intended.

In-game steps (user):
1. Craft a floppy disk and a disk drive. Put a disk drive next to the coordinator (computer 15) with
   the floppy in it, run `colony/mkfloppy` there (after step 3's update), take the floppy out.
2. At the hub: disk drive at (640,20,440) with that floppy; a chest (or barrel) at (639,21,440)
   (deposit, above the birth cell) and one at (639,19,440) (fuel, below it) with some coal. Keep the
   birth cell (639,20,440) empty.
3. Coordinator: run `colony_coordinator_m3c.lua`, reboot (adds site N1 and job m3c-birth-1; box B
   marked retired). The fabricator self-updates to 0.3.2-m3c and still holds the M3b turtle, pickaxe
   and modem; 16 coal come from its stock or the ME.
4. Expect: a new turtle at (639,20,440); status.txt "births: turtle <id> -> site N1, config sent";
   the newborn's /bootstrap.log ends "installed; rebooting"; it then shows as a worker of site N1,
   idle ("site complete") until M3d gives it boxes.

## M3d: shared zone, docks, travel leases (2026-11-23)

Layout approved by the user 2026-11-23 (fuel chest filled by hand). Built: `colony/lib/zone.lua`
(boxes, hub graph, routes), `colony/lib/travel.lua` (legs, waiting at turtles, clearing fallen gravel),
`colony/miner.lua` (role miner), coordinator zone mode (zone tasks, docks, travel lease with stranded-turtle
priority, routes), region `cells`/`clear`/extra protected cells, mine_region service hooks, bundle role
`miner` + `--fresh-state`, `deploy/miner.cfg`.

Tests (9): real zone validates (40 boxes, entry Z1.2.1); 3 miners clear a scaled zone (8 boxes) with every
block accounted for and nothing outside zone + hub touched; 1 miner; lossy network + coordinator reboot;
a miner killed on the lift (others wait at it, never dig it; after its reboot all finish); fallen gravel in
a passage; a newborn walking the nursery path to a dock; random crashes of miners + coordinator (6 seeds);
crash sweep on one miner. Bugs found on the way: deadlock when a turtle sat in
shared space without the lease (fixed: renew on any message + stranded priority), a returning miner's
expired box ("not your box"), a GPS facing probe that stepped into another miner's box (boot gate
narrowed), fuel after a reboot mid service trip.

Exhaustive crash sweep (`EXHAUSTIVE=1 ONLY="crash at any" SHARD=i/16`, 16 processes, ~13 min; crash
at every op of miner 1 of 3, before and after, ~7,580 scenarios). First run: **59 wrong**, all one cause:
a crash mid-turn while passing through a finished box (at its centre or on the lift column) left the
miner with air all around, so only a GPS probe step can settle the facing, and the boot gate (hub, route
line, own box) gave it no step: it halted. Fix: the finished boxes the saved trip passes through (a
route enters a finished box only at its centre) are in the boot gate and known air. Second run: **7,578 scenarios, 0 wrong**.
The sampled sweep (244) had missed this. Note: op counts differ by ~0.4% between processes (Lua's
per-process table-order seed), so a `CRASH=after@N` replay may land on a neighbouring op.

In-game steps (user):
1. Place a chest at (648,18,442) with coal (fuel) and a chest at (648,20,442) (deposit; an AE2 import bus
   on it is optional). Keep the lane (z444, x638..648, y19), the lift (645,19..26,444), the docks
   (643..648,19,445) and the service leg (648,19,442..443) clear.
2. Coordinator: run `colony_coordinator_m3d.lua`, reboot (adds the zone; sites A/S/N1 stay but have no work).
3. Pick up turtles 5 and 9 and place them on docks (643,19,445) and (644,19,445). Turtle 18 stays on the
   birth cell (it walks the nursery path to a free dock: the far end, 648). On each of the three run
   `colony_miner.lua` (new config, saved state cleared), then reboot it.
4. Expect: status.txt "zone: docks 1=turtle 5, ...", travel grants in the coordinator log, the entry box
   Z1.2.1 mined first, then its neighbours; cobblestone etc. in the deposit chest.

## M3e: autonomy loop, births up to the cap (2026-11-23)

Built (0.3.5-m3e): coordinator `births = { cap, no_me, backoff_s, max_failures, stuck_s, warmup_s }`
(`deploy/coordinator.cfg`: `births = { cap = 6 }`). Every loop it orders one zone birth (`auto-birth-<n>`,
id from a saved counter: a reboot never orders twice) while: no birth job is open, live turtles
(miners + M2 workers + newborns) < cap, the zone has more unfinished boxes than turtles, every newborn has
reported a position away from the birth cell (or `stuck_s` passed), no backoff after a failure
(`backoff_s`), fewer than `max_failures` failures in a row, and `warmup_s` (60) after a coordinator boot
(turtles say hello first; without it the first order went out at "0/6"). status.txt: `autonomy:` line.
New `zone.solid` (cells known solid): the hub room leaves the birth cell open west AND south, so a newborn
halted "facing ambiguous (2 candidates)"; with the disk drive (640,20,440) and the rock (639,20,439) known
solid it settles at once. Tests: tests/test_m3e.lua (8), full suite passes.

**Dev server run (devserver/scenarios/m3e.py, live layout + fabricator nook + ME under the hub, stocked
with parts): from turtles 5 and 9 the colony grew to 6 (4 births, 0 failures), all docked and mining,
104 s after the warm-up at tick rate 100.** Found on the way (dev server, not in the sim):
- newborn facing in the open hub room (fixed with `zone.solid`, above);
- **the deposit chest fills**: a netherite Sophisticated chest held ~26 boxes, then miners halt "deposit chest
  full". Live needs an AE2 import bus on it (or the colony must empty it) before ~26 boxes;
- M3d: turtles placed on docks 1/2 step off them during the facing probe and end on other docks (harmless).

In-game steps for live (user), after M3d runs: run `colony_coordinator` 0.3.5-m3e (adds `births`), keep
turtles, pickaxes, modems and coal (or their patterns) in the ME, an import bus on the deposit chest.

## Dev server (2026-11-23)

`devserver/` (README "Local dev server"): ATM10 in Docker (same image + 451 jars as live), driven over RCON.
`harness.py` builds scenes (machines with ids/upgrades/fuel, ME networks stocked by a loader computer,
floppies written straight to disk), `scenarios/m3d.py` and `m3e.py` run milestones end to end with no
human steps. `--rate 100` ~5x faster.

## M4: the colony's own AE2 grid (2026-11-23)

Design approved (`docs/M4_DESIGN.md`):
- The user's ME supplies the AE2 parts as a stopgap. The final goal is the Star from a single turtle start, which needs a meteorite hunt later.
- No patterns: turtles do all the crafting.
- The colony has its own grid.
- Layout approved: a vertical column behind the fabricator at (639,18..23,443).

M4a probes on the dev server (`devserver/scenarios/m4_probe.py`):
- An ad-hoc grid needs no controller and no cables.
- An interface used as the deposit sends items straight into storage.
- The inscriber's faces were mapped (top, side and bottom slots). A turtle made a logic processor, charged certus, and made fluix by dropping items in water.
- The vibration chamber is too hungry: about 2 coal per game minute. It was replaced by the fuel-free crystal resonance generator (20 AE/t).

**M4c (0.4.0-m4c) passed on the dev server.**
- The fabricator builds the column itself: fuel chest, interface, colony ME bridge, ME chest and generator.
- The coordinator moves the miners' service cell onto it.
- Miners deposit into the colony grid.
- A request job delivers 32 crafted items into it.

Sim: `tests/test_m4.lua` (250 crash points, 0 wrong), full suite passes.

**M4d (0.4.1-m4d) passed on the dev server.**
- Crafting draws on the colony grid's own stock first (on hand, then colony, then the user's ME, then turtle recipes).
- A furnace request was crafted from mined cobblestone in the colony grid and delivered back into it.

Live rollout steps are in `docs/M4_DESIGN.md` "Rollout on live". Next: M4b (machine skills: inscriber, charger,
water), which is needed to drop the ME stopgap for the AE2 parts.

## M5: power + the first machine chain (2026-11-23)

Design approved (`docs/M5_DESIGN.md`):
- Route A needs steel, Mekanism circuits and alloys before Oritech or MI, so the **metallurgic infuser** comes first.
  The **enrichment chamber** follows, built from the infuser's own steel and circuits.
- **Power: a Galore diamond generator.**
- **Ore-hammer doubling** goes in the planner.
- Layout: the machine column at (639,23..25,441), in front of the fabricator's shaft.
- The builder role is deferred to M6.

M5a probes on the dev server (`devserver/scenarios/m5_probe.py`):
- **Measured FE/t:** AA coal generator 20; Galore copper 8, iron 16, gold 32, diamond 64, obsidian 128 (123k FE per
  coal). Galore generators push FE into every neighbour and only light a coal when it fits the buffer.
- **Mekanism machines expose a CC peripheral.** `setMode` switches a face (EXTRA for coal, INPUT_OUTPUT to load and
  collect), so one face does everything. 2 iron became 2 steel dust in 42 s through one face. Auto-eject works.
- **The ATO ore hammer** gives raw ore to 2 dust on the turtle grid; a copper hammer lasts 64 crafts and `turtle.craft(k)` keeps it.

**M5 (0.5.0-m5) passed on the dev server** (`devserver/scenarios/m5.py --rate 100`):
- The user's ME held plain materials only.
- The fabricator crafted the copper hammer, the generator's whole tier chain and the infuser: **stage 1 at 160 s**.
- It then made steel and circuits in the infuser for the casing and the chamber: **stage 2 at 454 s**.
- Standing orders delivered 8 steel, 4 alloy, 4 circuits and 16 iron into the colony grid.
- The generator burned 3 coal for about 100k FE.
- **The line is bound by the fabricator, not by power** (single furnace, sequential trips): about 25 game minutes for 8 steel from raw iron.

Sim: `tests/test_m5.lua` (12 tests). Exhaustive crash sweeps found 0 wrong:
- machine column + steel: 4,588 scenarios
- hammer: 1,378 scenarios

The full suite passes.

Live rollout steps are in `docs/M5_DESIGN.md` "Rollout on live" (after M3d, M3e and M4 are live).

## Next

1. **M3 approved** (`docs/M3_DESIGN.md`, decisions 2026-11-21: unlimited ME withdrawals, ExtendedAE connector
   link, FTB force-load OK, cap 6). Zone + hub approved 2026-11-21 (zone x643..666 y27..44 z434..463, hub =
   boxes B+C, force-load chunks listed in `docs/M3_DESIGN.md`; the user force-loaded them, 2026-11-22). **M3a and M3b passed in game 2026-11-22, M3c (birth)
   on 2026-11-23: turtle 18 is the worker of site N1. M3d (zone, docks, travel leases) built and
   sim-tested (0.3.4-m3d); next: the user's M3d steps (section "M3d"), then M3e (births up to the cap).**
2. Turtles 5 and 9 are idle: no boxes left in sites A and S (new boxes need a coordinator config edit + reboot
   until M3d's mining zone exists).
3. Server bridge: built and tested locally, not deployed (the user's step); needed from M3d/M4 on.
4. `~/atm10-data` was deleted (user request). Jar/KubeJS reads now go read-only to the live server.

Done: installer hosting (private GitHub repo, `install` on the coordinator, tested in CraftOS-PC);
M2 in game (see "M2 in-game result"); GitHub -> coordinator -> workers self-update to 0.2.1-m2 confirmed
(both workers updated over rednet, 2026-11-21).

## M6a: in-place speed-ups (2026-11-23)

Design approved (`docs/M6_DESIGN.md`):
- Measured: the line is 87% machine time, strictly sequential.
- M5's "25 min for 8 steel" was a 5x tick-rate artefact (real-time waits); live it is about 6.5 min.

Built (0.6.0-m6a):
- game-time machine waits
- machine stage 3: Iron Furnaces kits make F a diamond furnace; Mekanism tier installers make basic factories
- furnace fuel through the side, from C

Dev server: every standing order at 353 s (M5: 1021 s). 8 steel from ingots in 142 s (M5: 281 s). Sim suite passes;
the exhaustive M6a crash sweep: 6,826 scenarios, 0 wrong.

Next: M6b room worker, M6c room v1 (hub east wall).
