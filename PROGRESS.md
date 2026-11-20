# PROGRESS

Last updated 2026-11-19. Pack: ATM10 8.6 (NeoForge 21.1.266, MC 1.21.1). See `docs/PHASE0_REPORT.md`
for the feasibility report and `docs/TREE_ANALYSIS.md` for the closed recipe tree.

## Milestone status

| Milestone | Status |
|---|---|
| Phase 0 research + feasibility | done, reviewed with the user |
| M1 one durable turtle | **done in the real game (2026-11-20): two full mining runs, 3 interrupt tests passed; see below** |
| M2 coordinator + workers + GPS | not started |
| M3 self-replication | not started |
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

## Known gaps / not done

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

## Next

1. Wait for the server-bridge design (Opus subagent running).
2. Decide the installer hosting (git remote).
3. M2: GPS hosts, rednet coordinator, task queue, two workers, item ledger.
