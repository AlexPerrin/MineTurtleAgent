# M3 design: self-replication (crafting turtle + the user's ME system)

Status: **approved 2026-11-21 (decisions below). M3a passed in game 2026-11-22 (0.3.0-m3a). M3b passed in game 2026-11-22 (0.3.1-m3b). M3c passed in game 2026-11-23 (0.3.3-m3c). M3d built and sim-tested (0.3.4-m3d); in-game check pending.** Decisions already made with the user:
- A crafting turtle is fine short term; long term crafting goes through AE2 (ATM10 is built around it).
  So crafting sits behind one backend-neutral call, `craft(item, n)`.
- The colony may use the user's **existing ME system** (drive at 865,67,394) for now.
- Code is hosted in the private GitHub repo; only the coordinator holds the token (`install`).

Facts below were checked on 2026-11-21 against the live server's mod list (AP 0.8.2a, AE2 19.2.19,
ExtendedAE 2.2.43, Ender Storage, DimStorage, FTB Chunks, CC:Tweaked 1.120.2), the pack's jars and KubeJS
scripts, and the CC ROM. **[verified]** = read in a primary source this session; **[unverified]** = must be
checked in game or in the simulator before relying on it.

## Goals and acceptance

M3 acceptance (Phase 0): **a new turtle is crafted from gathered materials and joins the colony.**

1. Crafting: the colony asks for "N of item X" and gets it. The ME backend is preferred; the turtle backend
   (3x3 grid + furnace) covers anything without a pattern or anything the ME may not be used for.
2. Birth: a fabricator turtle builds a mining turtle, equips it (pickaxe + wireless modem), installs the code
   and the new turtle registers with the coordinator. No human hands.
3. Work without config edits: the coordinator hands new turtles boxes from a user-approved **mining zone**,
   so adding a turtle doesn't need a new site in the config.
4. Shared space: turtles share a hub and corridors with no collisions (M2 avoided this with disjoint sites).
5. Everything the colony takes from the ME is logged and capped by policy.
6. All of it is tested in the simulator first (crashes at any operation, lossy network), like M2.

## The bill of materials (one mining turtle)

| Part | Recipe (verified, no KubeJS change) |
|---|---|
| `computercraft:turtle_normal` | 7 iron ingot, 1 `computer_normal`, 1 wooden chest |
| `computercraft:computer_normal` | 7 stone, 1 redstone, 1 glass pane |
| `minecraft:diamond_pickaxe` | 3 diamond, 2 stick |
| `computercraft:wireless_modem_normal` | 8 stone, **1 ender pearl** |

Raw total: 7 raw iron, 15 cobblestone (smelted to stone), 6 sand (glass, 15 panes spare), 1 redstone,
3 diamond, 3 logs, 4 coal for 28 smelts, **1 ender pearl**. Everything is craftable with a 3x3 grid and a
furnace except the ender pearl (a mob drop). That one comes from the ME. [verified: jars + vanilla jar]

**Two upgrade slots only.** A mining turtle is pickaxe + wireless modem; there is no room for a chunk
controller (chunky turtle) or a crafting table. So chunk loading can't come from the workers themselves
(see "Chunk loading"), and the fabricator is a different build: crafting table + wireless modem, no pickaxe.

## Architecture

```
 user's base (claimed)                          colony (underground, ~230 blocks west)
 ┌────────────────────────┐                     ┌──────────────────────────────────────────┐
 │ ME drive / AE2 grid    │                     │ HUB                                      │
 │   └ ExtendedAE         │  wireless connector │  ExtendedAE connector ─ cable ─ ME bridge│
 │     wireless connector │ ═══════════════════ │  delivery chest  deposit chest(+import   │
 └────────────────────────┘   (same grid)       │                   bus)  fuel chest        │
                                                │  FABRICATOR turtle (craft table + modem) │
                                                │  furnace  disk drive + floppy  birth cell │
                                                │  docks (one parking cell per worker)     │
                                                └──────── corridors ── mining boxes ───────┘
 coordinator (650,64,439) ── rednet ── fabricator, workers          GPS hosts (unchanged)
```

### The ME link (recommended: ExtendedAE wireless connector pair)

The colony hub becomes part of the user's AE2 grid through a pair of `extendedae:wireless_connect`, bound
with `extendedae:wireless_tool`. Then an AP `me_bridge` at the hub sees the whole grid. [verified: items and
recipes exist in the jars; range config default ~1000 blocks [unverified]; same dimension only]

- Why this one: the colony gets real AE2 crafting (`craftItem`, `getItems`, `exportItem`, `importItem`)
  with no extra protocol and no computer at the base. It is also the long-term AE2 direction, so nothing is
  thrown away in M4.
- Cost (crafted once by the user from the ME): 1 craft gives 2 connectors (machine frame, 2 smart dense
  cable, 2 wireless receivers, 3 wireless boosters; needs a crystal assembler). ME bridge: peripheral casing,
  4 interfaces, 4 fluix blocks. Power and channels come from the base grid; the bridge uses 1 channel.
- Needs both connector chunks loaded (the connector warns when its partner's chunk is unloaded).
- Power (from the ExtendedAE 2.2.43 jar): each connector idles at max(1, d*ln(d)) * (1 - 0.1*energy cards
  - 0.2*MEGA greater energy cards) AE/t, d = distance in blocks (config: range 1000, multiplier 1.0). Base
  (865,67,394) to hub (640,18,442): d = 235, about 1284 AE/t per connector, roughly 2570 AE/t for the pair,
  drawn from the base grid once linked. 4 upgrade slots: 4 greater energy cards cut it to about 257 AE/t each.

**Fallback** if the connector is impractical: an Ender Storage ender chest pair per direction (deposits,
deliveries) with an AE2 import bus and export bus at the base, plus a base computer with the ME bridge and an
**ender modem** (`wireless_modem_advanced`: 8 gold + 1 ender eye, unlimited range [verified recipe]) talking
to the coordinator. Rednet's normal range of 64 can't span 230 blocks. It costs more code (a request protocol
to the base) and the base computer must stay loaded, so it's second choice.

### Crafting: `colony/lib/craft.lua`

One call, `craft(item, n) -> job`, routed in this order:
1. **Stock**: the item is already in the ME (`getItem`) and policy allows taking it: export it.
2. **ME autocraft**: `isCraftable(item)`, then `craftItem`, wait for it, then export.
3. **Turtle recipe book**: a small recipe table for the turtle tree only (turtle, computer, glass pane,
   chest, planks, sticks, pickaxe, modem, disk drive, furnace), plus furnace smelts. It is **generated from the
   pack's recipes** by a tool (`tools/make_recipe_book.py`), not hand-typed, so it matches this pack. Source:
   the live server's jars and KubeJS, read-only (the local `~/atm10-data` copy was deleted 2026-11-21;
   `data/recipe_index.json` lacks vanilla recipes), and the result is committed so turtles never need the jars.
   The fabricator plans the tree, fetches the inputs (from the ME or from mined stock), crafts or smelts each
   step and reports.

The ME backend runs on whoever is next to the bridge. That's the fabricator: the bridge is attached to it
and exports straight into the turtle (a turtle is an inventory) or into the delivery chest. The ME bridge's
direction argument format differs between AP 0.7 docs (`"north"`/`"front"`) and what the 0.8.2a jar shows
(`"front"`, `"top"`, ...; earlier audit saw `"@north"`), so all bridge calls go through one thin adapter that
is checked in game on day one. [unverified]

**Resolved from the 0.8.2a jar (2026-11-21, bytecode):** type `"me_bridge"`; every method costs one tick;
errors are returned (`nil, "NOT_CONNECTED"`, `nil, "ITEM_NOT_FOUND"`, `nil, "INVENTORY_NOT_FOUND"`,
`nil, "NOT_CRAFTABLE"`), not thrown. **`exportItem(target, filter)` / `importItem(target, filter)`: target
first**; target = `"@<dir>"` (absolute `north/south/east/west/up/down`, or `front/back/top/bottom/left/right`
relative to the bridge block) or a wired peripheral name; a bare `"up"` is taken as a peripheral name.
`filter.count` = max to move, returns the number moved. `getItem` returns a table, or a single `nil` for a
valid id with no stock and no pattern. `craftItem(filter[, cpu])` is asynchronous (job object, `ae_crafting`
event); the adapter does not rely on either (lost on reboot) and polls `isCrafting` + stock instead. All of this
is in `colony/lib/mebridge.lua`; `colony/mecheck` confirms it in game. Still unverified: whether a turtle
accepts items from `exportItem` (CC turtles expose an item handler, so expected yes; mecheck tests it).

### M3a hub placement (for the in-game check)

On the floor of box B (floor is y 17 rock, so these stand at y 18/19; easy to place by hand):
ME bridge (639,18,442); fabricator on top of it (639,19,442) facing north; buffer chest in front
(639,19,441) with any block under it; ExtendedAE wireless connector touching the bridge, e.g. (640,18,442).
The fabricator is 46 blocks from the coordinator (rednet range 64). Docks and the rest of the hub: M3d.

### M3b furnace route (built 2026-11-22)

A vanilla furnace only takes input through its top, gives output through its bottom and fuel
through the sides, so a turtle that stays in one cell cannot run it. The fabricator keeps facing
north (it never turns) and makes a fixed 10-move round trip (`colony/lib/furnace.lua`):

```
 y22   E  D        E (639,22,441) above the furnace: dropDown -> input
 y21   F  C        F (639,21,441) furnace
 y20   B  A        B (639,20,441) under it: suckUp <- output, dropUp -> fuel (coal)
 y19 chest H       H (639,19,442) home on the bridge, chest (639,19,441) in front
     z441 z442     A, C, D (639,20..22,442) and B, E must stay air
```

H up A forward B [collect, fuel] back A up C up D forward E [load] back D down C down A down H.
Only "away" is persisted; after a crash the way home is read from the surroundings (furnace above or
below, or a block below that is not home: step back; otherwise down), at most 1 back and 3 down
moves. Counts are measured (furnace input/fuel via the generic inventory peripheral, outputs in
turtle + chest), so a crash repeats at most a round. A round loads `target - have - in furnace`,
fuel `ceil(load / 8)` minus the coal already there, and the next round is due when that batch is
done (10 s per item).

Planning (M3b): inventory first (turtle + buffer chest, never the job's own item), then the ME
(unless the job has `no_me`), then the book. A book cell is an item id or a list of alternatives
(a tag); the planner tries the one most on hand first. A smelt step also plans `ceil(n / 8) + 1`
coal (the +1 is for the fabricator's own moves). If the ME bridge says the grid is offline (not
linked or no power), planning waits instead of failing.

Recipe book: `tools/make_recipe_book.py` reads the vanilla data jar, the NeoForge jar (c: tags) and
the loaded CC:Tweaked jar (1.120.2) and writes `colony/lib/recipes.lua` (24 recipes: the turtle tree,
every vanilla planks type, iron/stone/glass smelts). KubeJS was checked: nothing changes these
recipes. Mod-added tag members (modded planks, pearls, chests) are not in the book's alternatives.

### ME withdrawal policy (the colony uses the user's items)

- **Unlimited** (user decision 2026-11-21): the colony may take any item in any amount. No allowlist or caps;
  the policy hook stays in the code (one function) so limits can be added later without a redesign.
- Every withdrawal and deposit is logged in the ledger (item, count, why: "birth of turtle 21").
- Deposits of mined items go back into the ME through the hub deposit chest (AE2 import bus, no code). The
  ledger counts them from what workers dropped (the M2 delta ledger), since the bus empties the chest.

### Fabricator turtle (new role)

Crafting table + wireless modem. It lives at the hub and never digs. Around it: the ME bridge, the delivery
chest, a furnace, the disk drive, the birth cell. Its jobs: crafting jobs from the coordinator, smelting,
feeding the hub fuel chest from the ME (coal), and births.

### Birth of a turtle

1. Coordinator decides a turtle is needed (queue longer than workers; below the turtle cap) and asks
   the fabricator for a `birth`.
2. Fabricator gets the parts via `craft()`: turtle, diamond pickaxe, wireless modem, plus 16 coal.
3. It places the turtle into the birth cell (`turtle.place`), drops pickaxe, modem and coal into it (a
   turtle is an inventory), then turns it on (`peripheral.call(side, "turnOn")`). [unverified: turnOn on a
   placed turtle; test in CraftOS-PC and in game]
4. The disk drive next to the birth cell holds a floppy with a **small bootstrapper**. A disk's startup
   overrides the computer's own startup [verified in the CC ROM `startup.lua`], so a blank turtle runs it.
   It equips the pickaxe and modem from its inventory, refuels, then asks the coordinator for code over
   rednet (the existing self-update protocol: chunks, checksums, atomic swap) and for its config (dock and
   approved zone). The floppy limit is 125,000 bytes and the code is 94 KB, so the floppy carries only the
   bootstrapper, not the code. [verified: config + `du`]
5. The new turtle reboots into normal worker code and leaves the birth cell for its dock.

Danger: the fabricator is also next to the disk drive and would run the disk startup on its own reboot.
The bootstrapper therefore exits immediately on any machine that already has `/colony/config.cfg`, and the
fabricator also sets `shell.allow_disk_startup = false`.

The floppy needs a dye (not minable); it is made once from the ME and reused for every birth.

### M3c birth as built (2026-11-22)

- **Birth cell = the newborn's home.** The fabricator stays north-facing: from B (639,20,441), the cell
  under the furnace on its furnace route, it places the turtle into the cell in front, (639,20,440). Then
  it drops in the pickaxe, the modem and 16 coal, calls `turnOn` and `getID` through the `computer`
  peripheral, and goes home. Saved facts: turtles on board before placing, "placed", and the newborn id.
  A crash anywhere resumes, and nothing is placed twice (`colony/lib/birth.lua`).
- **Floppy** (`colony/mkfloppy` on the coordinator writes `colony/bootstrap.lua` with the coordinator id)
  in a disk drive east of the birth cell (640,20,440). That cell is next to no fabricator route cell.
  CC runs a disk startup INSTEAD of `/startup.lua` (checked in the 1.120.2 ROM;
  `shell.allow_disk_startup` defaults to true on non-command computers), so the bootstrapper hands over
  to `/startup.lua` on an installed machine. The fabricator also turns disk startup off.
- **Bootstrapper**:
  1. Waits for the pickaxe and the modem, then equips them (`getEquippedLeft/Right` exist in 1.120.2).
  2. Refuels to 400.
  3. Asks the coordinator `born`. The answer is `you_are` with a store-serialised worker config, given
     only to an id that a birth job reported.
  4. Downloads every colony file with `version?` / `file_get`, checksummed.
  5. Writes the files, then `/startup.lua`, then VERSION, and the config LAST as the "installed" mark.
  6. Reboots.

  A turtle the coordinator does not know keeps asking and is never installed.
- **Coordinator**: a `kind = "birth"` job names a site. `job_done` carries the newborn id, which goes
  into `state.births`. The worker config is: home from the site (needs `f`, optional `exits`), region =
  home + the site's boxes, GPS on, the coordinator pinned. A site may have no boxes (a nursery), and a
  `retired = true` box (finished hub space) may contain homes.
- In game, the first newborn's site N1 has no boxes yet: it registers and waits. Mining needs M3d
  (zone boxes, docks, corridor leases), because a worker's region gate only allows its home and its own
  site's boxes.

### Mining zone, docks and corridors (replaces hand-made sites)

- The user approves one **mining zone** box (in unclaimed ground) and the hub position. Every turtle's
  region gate becomes "the zone + the hub", instead of one site.
- The coordinator carves the zone into 6x6x9 boxes along a **corridor** grid and hands them out as tasks.
  Workers no longer have their own nook: their home is a **dock** cell at the hub, next to the shared
  deposit and fuel chests. Sites A and S keep working as they are until they are migrated.
- Hazards: a box is surveyed before it is handed out. M3 uses the worker's own inspection plus the rule that
  a box with open floor or liquids on its boundary is marked "hazard" and skipped, and the reason is logged.
  This is how box D was rejected by hand, now automatic. A survey through the server bridge comes later.
- **Corridor locks**: corridors and the hub are shared. The coordinator leases corridor **segments**
  (a few cells each) to one turtle at a time, with the same lease and expiry rules as M2 tasks. A turtle
  without a lease waits at the segment boundary. If the coordinator is silent, turtles stay put; they never
  move into an unleased shared cell. A turtle finding another turtle in its way (a blocked move) waits and
  retries; it never digs a turtle.

### M3d as built (layout approved 2026-11-23)

Hub floor y19 (x across, z down):
```
        x: 637 638 639 640 641 642 643 644 645 646 647 648
z440       .   n   X   I   .   .   .   .   .   .   .   .     X = birth cell, n = nursery path
z441       .   n   B   J   .   .   .   .   .   .   .   .
z442       .   n   F   .   .   .   .   .   .   .   .   S     S = service (648,19,442): fuel chest below, deposit above
z443       .   n   .   .   .   .   .   .   .   .   .   s
z444       .   L   L   L   L   L   L   L  [U]  L   L   L     L = lane, U = lift (645,19..26,444) -> entry box
z445       .   .   .   .   .   .   D   D   D   D   D   D     D = docks (643..648,19,445)
```
- Zone x643..666 y27..44 z434..463 = 40 boxes 6x6x9 (`colony/lib/zone.lua`), ids `Z<c>.<r>.<l>`. Entry box
  Z1.2.1 (x643..648 y27..35 z440..445) above the hub. A box is handed out when it is the entry box or
  touches a finished box; nearest to the entry first; a miner's own old box first after an outage.
- Routes (coordinator, `zone.route`): the hub as a graph of straight lines (lane, dock steps, service leg,
  lift, nursery) + finished-box centres (centre-to-centre legs stay inside air). Every leg changes one
  axis. Leaving the own box: dig towards a finished neighbour (or EP for the entry box).
- **Travel lease**: one mover in shared space. Any message from the owner renews it (120 s). A turtle that
  asks while standing in shared space is *stranded*: remembered, routes never cross it, it goes first; an
  owner blocked by a turtle for 20 s gives the lease up while somebody is stranded; a stranded turtle whose
  way is blocked gets a detour to its own dock. A dead turtle in a lane: movers wait at it (never dig it).
- **Miner** (`colony/miner.lua`, role "miner"): gate = hub lines + own work box + granted route + current
  cell (never other boxes); digs only its box and fallen gravel/sand on a route. Docks: a turtle standing
  on a free dock gets it; others (newborns) get the far end first. Service at S between and after boxes;
  after a reboot outside its box it finishes a service trip first. Facing probe after a crash: steps only
  inside its gate; in a fresh box it digs one neighbour that is in the box under every candidate facing.
- Births with `site = "zone"` give newborns the miner config; they walk the nursery path to a dock.

### Chunk loading

The colony only works when its chunks are loaded. Today that's when the user is nearby (M2 showed leases
expiring while turtles were unloaded, handled correctly). Workers can't be chunky turtles (two upgrade
slots). Recommendation: **FTB Chunks force-load** of the hub chunk, the mining-zone chunks (the current
area is about 6 chunks including the GPS hosts and the coordinator) and the base connector chunk. This is a
human bootstrap step on the user's own claims, kept small. Alternative: only work while the user is nearby
(slow but zero footprint).

## Milestones inside M3 (each with a test)

| Step | What | Acceptance |
|---|---|---|
| M3a | ME link + `craft()` with the ME backend; adapter checked in game; withdrawal ledger | Coordinator asks for 4 iron ingots and 1 ender pearl; they arrive in the fabricator; the ledger shows both with their reason |
| M3b | Turtle recipe book (generated) + furnace smelting + fabricator role | From raw iron, cobblestone, sand, logs, redstone, diamond, coal and 1 pearl in its chest, the fabricator crafts a turtle, a pickaxe and a modem with no ME crafting |
| M3c | Birth: place, equip, bootstrap from floppy, code over rednet, register | A turtle built in M3b becomes worker N and mines a box; a crash at any step of the birth leaves a turtle that resumes or a clear halt, never a half-installed one |
| M3d | Mining zone, docks, corridor leases | 3+ workers in one zone, shared hub and corridors, no collisions and no region violations in the simulator fuzz (crashes + lossy network) and in game |
| M3e | Autonomy loop: the coordinator orders births up to a cap | Starting from 2 turtles and a stocked hub, the colony grows to the cap with no human input other than chunk loading |

## Simulator work (before any in-game step)

New mocks: `turtle.craft` (recipe book), furnace inventory with burn time, disk drive + floppy mount and the
ROM's disk-startup rule, `turtle.place` of a turtle (spawns a new machine) and `turnOn`, `me_bridge` over a
mock grid (stock, patterns, crafting delay, export), turtle-blocks-turtle moves, corridor lease scenarios.
M1 and M2 tests must keep passing.

## Human bootstrap steps (to list and later eliminate)

1. Craft the wireless connector pair and the ME bridge from the ME; place one connector at the base grid,
   one at the hub; bind them.
2. Dig the hub room and place the fabricator (a crafty wireless turtle), the furnace, chests and disk drive
   per the layout the code ships. A one-time floppy with a dye.
3. FTB Chunks force-load of the hub, zone and base connector chunks (if approved).
4. Approve the mining zone and the hub position (coordinates checked read-only against the world, as before).

## Decisions (user, 2026-11-21)

1. **ME withdrawals: unlimited.** Every withdrawal is still logged in the ledger with its reason.
2. **ME link: ExtendedAE wireless connector pair** + AP ME bridge at the hub.
3. **Chunk loading: FTB Chunks force-load** of the hub, mining-zone and base-connector chunks (human step).
4. **Turtle cap 6.** Claude proposes the mining zone and hub coordinates near sites A and S after a read-only
   world check; the user confirms them before use.

## Mining zone and hub (approved by the user 2026-11-21)

From a read-only world check (region r.1.0.mca + FTB claim files copied from alex-server, analysed locally):
- **Zone: x 643..666, y 27..44, z 434..463** (overworld): 4 x 5 x 2 = 40 boxes of 6x6x9 before corridors.
  Inside: 0 air, 0 liquid. Its 1-block shell: no liquid; the only air is 42 cells at y 26, the ceilings of
  dug boxes B/C (the hub). >= 16 blocks of rock above. Unclaimed (no claims within ~6 chunks).
- **Rednet range sets the depth**: every zone cell is <= 51.8 blocks from the coordinator and all 4 GPS hosts
  (range 64). Only y >= 11 is in range at all; y 2..16 has a large water body and caves, so nothing deeper.
- **Hub: old boxes B + C, x 637..648, y 18..26, z 440..445** (already empty, joins homes A and S and the
  user's shafts at x 636..637). Machines on y 26 in the B half, docks on y 26 in the C half (under the zone;
  turtles enter the zone by moving up). Exact cell layout ships with M3d.
- **Force-load (FTB Chunks, claim first)**: chunks (39,27), (40,27), (41,27), (40,28), (41,28), plus (39,28)
  until site S is retired. The base connector chunk (54,24) is already claimed by the user's team and force-loaded.
- Later expansion: y 18..26, x 643..666, z 452..463 is also clean.

## Not in M3

Claude API calls by the colony, the colony's own AE2 network (M4), power (M5), other dimensions, tree farm /
charcoal loop (fuel comes from mined coal and the ME), and scanning ores through the server bridge.
