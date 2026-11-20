# Phase 0: Feasibility report, autonomous turtle colony → ATM Star

Date: 2026-11-19. Status: **for your review, nothing has been built.**

Confidence labels used below: **[verified]** I read it in a primary source this session (path/URL given), **[inferred]** follows from verified facts, **[unverified]** from memory or guesswork and must be checked before we rely on it.

---

## 1. Verdict (read this first)

**Crafting the ATM Star with zero human interaction is, on current evidence, not achievable as specified.** Some of what blocks it is hard engineering, but at least three blockers look like real walls:

1. **Four Dragon Eggs.** `allthetweaks:mini_exit` needs `4x minecraft:dragon_egg`, and `mini_exit` is an input to `dimensional_seed`, which **route A** needs (route B does not use the seed at all, see §3). A normal world has one egg, from the first Ender Dragon kill. Unless the pack has a legitimate renewable source (I have not found one), this can't be satisfied by turtles, and may already be consumed on a shared server. **[verified recipe; renewability unverified]**
2. **Boss and unique-mob chains.** Required inputs include a Twilight Forest Snow Queen trophy, Cataclysm items (`void_forge`, `meat_shredder`, `abyssal_sacrifice`), an Ender Dragon Hostile Neural Networks data model, Occultism dragon familiar, Piglich hearts, plus Wither kills for nether stars. Turtles can't fight bosses in any reliable way I can currently justify. **[verified that the items are in the recipes; how each is obtained is unresolved until mod data is extracted]**
3. **Scale.** The Star Altar (route A) alone consumes 28 Unobtainium-Allthemodium alloy blocks and 15 `nether_star_block_3x`. If a compression level is 9× (the usual All The Compressed ratio, **[unverified]**), 15 of those is ~98,000 nether stars. Alloys cost billions of FE each in Powah (`1e9` FE per Vibranium-ATM ingot, `9e9` per block, **[verified]** atm_alloys.js).

### 1a. Update after closing the tree from the jars (supersedes parts of the list above)

Full analysis: `docs/TREE_ANALYSIS.md`; data in `data/` (80,940 recipes indexed, closure and raw totals). I spot-checked the key claims against the generated index.

- **Dragon eggs are NOT a wall.** `mekanism:nucleosynthesizing/dragon_egg` makes one from an egg plus 4 mB antimatter (also Mystical Agradditions, Theurgy, HNN). Item 1 above is superseded. Antimatter supply is the real cost (unverified source).
- **Route B is circular.** `allthetweaks:atm_star_shard` has no crafting recipe. Only sources: Mekanism crushing **an ATM Star** into 5 shards, or a Productive Bees centrifuge on a Starry comb (5% per comb; the Starry bee needs a Patrick bee plus an ATM Star Block). FTB quests reward some shards (when they trigger is unverified). So route B can't bootstrap without already having a Star, unless the bee route or quest rewards work. This undoes the "route B looks promising" idea in §9.
- **Route A scale confirmed:** 98,415 nether stars (9³ × 15 blocks × 9 stars each), plus the Allthemodium alloys. Raw totals are in `data/atm_star_raw_totals.json` (e.g. ~531k netherrack, ~98k netherite dust for route A, mostly from the compressed blocks).
- **Hard single-source items:** `deeperdarker:heart_of_the_deep` drops only from the Warden; `twilightforest:snow_queen_trophy` has no recipe (boss loot only); the Star Altar controller needs an Eternal Starlight unrealium block or a Lunar Monstrosity loot bag.
- **Gaps in that analysis:** vanilla recipes, loot tables and many `c:` tags aren't in the pack files and were guessed; Modern Industrialization machine-part recipes are generated at runtime (about 86 route-A nodes unresolved); depth cutoff at 12 truncates 35 nodes; loot chances are not modelled.

**Net effect:** route A is the only candidate, it needs ~98k Wither-grade nether stars (via the Oritech particle recipe, a machine, not a boss kill, per the analysis; unverified in game) and a long list of boss/loot items that need a human. It is a multi-month industrial build even with human help for bosses.

I would rather tell you this now than in month three. **Recommendation:** pursue a reduced, honest scope (§9) and decide *with you* which blockers a one-time human supply is acceptable for.


### 1b. Online verification of the shard route (primary source: ATM10 FTB Quests text)

Source: `config/ftbquests/quests/lang/en_us/chapters/achapter_2r_6the_atm_star.snbt` in the pack repo (read by a research agent).

- **Crusher:** the quest itself says crushing a Star gives 5 shards but a new Star needs 262, "so why would you?" Deliberately net-negative, not a loop.
- **Intended automation:** Patrick Bee (rare, from fishing in Warm Oceans) + ATM Star Block gives a Starry Bee; Starry Combs go through a Centrifuge for shards ("rarely"); shards -> Runic Star Altar -> Star. The bee steps consume ATM Star Blocks (one to convert, one to pollinate). The ~5% comb chance is only in the local recipe data, not in the quest text.
- **Quest rewards** give shards: 50 for "Fully Automated ATM Star" and 10 for "Star Shards" (submit 1 shard). So a human-progressed quest book can seed the loop; whether quest rewards count as fair play is your call.
- **Star Altar controller (conflict resolved by reading the ritual file):** the `mi_star_altar` Hephaestus Forge ritual (kubejs controllers.js) needs forge tier 5 with four enhancers, essences (aureal 5000, blood 5000, souls 100, experience 2500) and as first input `eternal_starlight:unrealium_block` (or an Eternal Starlight loot bag), plus enderio z_logic_controller x2, enderium gear x2, mundabitur dust x2, a quantum injector, with polished darkstone as main ingredient. The online agent did not find this; the file is authoritative.
- **Unverified:** the Oritech `particle/nether_star` recipe as a scalable nether-star source is not documented online. It comes from the jar-based analysis only; confirm in JEI before relying on it.

---

## 2. What exists in the repo today

- The repo directory was **empty**: `claude.lua`, `learner.lua`, `body.lua` are not in it. I couldn't review or reuse them. I need them added (question Q1).
- No Lua interpreter on the machine. I installed **CraftOS-PC 2.8.3 (ComputerCraft 1.112.0) headless** for test runs, in `~/.local/opt/craftos-pc`, wrapper `~/.local/bin/craftos`. SHA-256 checked against the published list. libpulse0 and libxss1 were unpacked locally because `sudo` needs a password. CraftOS-PC does **not** provide the `turtle` API, so the simulated world in §7 is still needed.

---

## 3. The ATM Star recipe (from the pack's own scripts)

Source: `kubejs/server_scripts/modpack/runic_multis/recipes/star_altar.js` and `att_items.js` in github.com/AllTheMods/ATM-10 (HEAD = changelog 8.6). **[verified]** Machine-readable data: `data/atm_star_tree.json` (levels 0–2).

Two Star Altar recipes both produce `allthetweaks:atm_star`, each at 2048 EU/t for 200 ticks:

**A, component route:** 28 Unobtainium-Allthemodium Alloy Block, 15 `nether_star_block_3x`, 2 Awakened Unobtainium-Vibranium Alloy Block, plus one each of Oblivion Shard, Creative Essence, Nexium Emitter, Wither's Compass, Improbable Probability Device, Dragon Soul, Philosopher's Fuel, Pulsating Black Hole, Dimensional Seed, Patrick Star.

**B, shard route:** Lens of the Killer, five ATM Star Fragments (48/52/52/52/52 ATM Star Shards each plus a Forbidden Arcanus prism), Mundabitur Dust, Corrupti Dust, Infused Patrick Star (itself 36 shards + more). About **292 ATM Star Shards**; the shard recipe is not in the KubeJS scripts (it is in the AllTheTweaks jar), so route B's cost is **unknown**. The pack changelog describes this route as "can be fully automated", but that is a claim from the pack's notes (via search), not something I verified.

Note route B does **not** use the Dimensional Seed, so it avoids the Dragon Egg requirement entirely. The Infused Patrick Star needs a Patrick Star (concrete only, Star Altar or Create mechanical crafting), 36 shards, 12 Infused Breath, 4 Mending books and three ATM alloy ingots. So **route B avoids the Dragon Egg wall**, though it still pulls in the Awakened-alloy/ATM-alloy ingots and Infused Breath (a dragon-breath item, so possibly dragon-linked; unresolved). That's the first thing worth resolving, and it requires the AllTheTweaks jar recipe for the shard.

Level-2 grid recipes (all 3×3 shaped, so `turtle.craft` can do the final step if every ingredient is in inventory) pull in ~60 distinct items from ~30 mods. Full details in the JSON.

**What I could not do:** close the tree to raw materials. Mod recipes live in mod jars, which aren't in the repo. Closing it needs the ATM10 server pack (a CurseForge download of several GB, which I did not fetch) and an extraction script that reads `data/*/recipe*/` from the jars. Please say if I should go ahead (Q4). I deliberately did **not** produce a guessed full tree.

---

## 4. What turtles can and cannot do here

Versions: the pack repo doesn't pin mod versions. CC:Tweaked source I read is branch `mc-1.21.x`; latest Advanced Peripherals for 1.21.1 seen in search was 0.7.62b (Modrinth). **Exact versions on your server: Q2.**

| Capability | Finding | Confidence |
|---|---|---|
| `turtle.craft` | Uses `RecipeType.CRAFTING` on a 3×3 grid only (`TurtleInventoryCrafting.java`). Modded shaped/shapeless recipes registered as normal crafting work (including the KubeJS ones). **Create mechanical crafting, MI machines, Powah energizing, Ars apparatus, Star Altar do not.** | verified |
| Tool upgrades | Data-driven (`turtle_upgrade` JSON). CC ships diamond pickaxe/axe/shovel/hoe/sword, crafting table, modems, speaker. The pack's `kubejs/data` has **no** computercraft entries, so no pack tools are turtle-usable. Allthemodium/Vibranium/Unobtainium ores need higher-tier tools than diamond (**[unverified]**, but the pack's design is that tier gate), so turtles probably can't mine them. | partly verified |
| Fuel | Pack config (`config/computercraft-server.toml`): `need_fuel = true`, normal turtle limit 20,000, advanced 100,000. Server may override. Coal/charcoal via furnace refuel handler. | verified (defaults) |
| HTTP | Enabled; `$private` denied, `*` allowed, 16 MB download / 4 MB upload per request, 16 concurrent requests. Good for the Anthropic API. | verified (defaults) |
| Modems | Range 64, high altitude 384 (default config). | verified (defaults) |
| Automata cores | Weak core: dig, `useOnBlock`, item collection, `feedSoul`, charge from an energy cell. Husbandry soul = feed 3 cows, 3 sheep, 3 chickens to a weak core. **End soul = feed 10 endermen**; End Automata has `savePoint` / `warpToPoint` with fuel cost and cooldown. Overpowered variants never lose durability but have a small random chance to break forever. `feedSoul` is a turtle function, so a turtle can craft its own souls with no player, *if* it can bring the mobs in front of itself. (AP docs repo, 0.7 branch: `turtles/metaphysics/*.md`.) | verified for 0.7 docs; 1.21.1 docs may differ |
| Cooldowns | World-changing automata ops have cooldowns; raising consumption rate shortens them at superlinear fuel cost. | verified |
| Geo Scanner | `scan(radius)` costs FE; geoscanner turtle exists. | verified |
| Chunk loading | Chunky Turtle loads its own chunk; the AP docs say it can be disabled in config. Server limits unknown. | verified (docs); server config Q2 |
| ME/RS Bridge, Inventory Manager, Block Reader, Environment Detector | Exist in AP. ME Bridge exposes item/fluid/chemical counts and crafting (storage system functions). | verified (names only; behaviour not tested) |
| Portals / dimensions | Plain CC movement stays in one level (`teleportTo(level, pos)`), so a turtle cannot *walk* through a portal. **CORRECTION (AP 0.8.2a audit):** the **End automata** has `preparePortalWarp(direction)` and `activePortalWarp(warpId)`: a turtle ender pearl is launched through a portal and the turtle then warps to the far side, **across dimensions** (docs `end_automata.md` + jar class strings). Config cost: prepare 600 fuel / 3 s cooldown, activate 1 fuel / 60 s cooldown. Not yet tested in game, and unknown whether the Allthemodium mining-dimension portal qualifies. This was wrong in my first draft, which said portals were impossible. | docs + class strings verified; behaviour untested |
| `warpToPoint` across dimensions | Not verified; assume no. Portal warp is the cross-dimension route. | unverified |
| Versions | Live server runs **AP 0.8.2a** (peripheral names are snake_case: `weak_automata`, `end_automata`, `me_bridge`...). AP 0.8.2a requires CC ≥ 1.119, so the pack's second jar **cc-tweaked 1.120.2** must be the one that loads (inferred: AP loaded fine in the live log; I did not see an explicit CC version line). The stale 1.113.1 jar is also present, which is worth telling the pack maintainers. CraftOS-PC emulates 1.112, so avoid newer APIs (`turtle.getEquippedLeft/Right` is 1.116+) in code tested locally, or guard them. | inferred |
| GPS | Needs ≥4 stationary computers with modems at varied positions. In range 64 (384 at altitude). | well-known, unverified this session |
| Self-replication | Turtle recipe needs a computer, chest and an iron/gold ring of ingots; all craftable by `turtle.craft`. Tools and modems also. Not read this session. | unverified |
| GUI machines | Turtles can't open GUIs. They interact through inventories (`turtle.drop/suck`, peripheral wrapping `pushItems`) and `useOnBlock`. Works for machines that expose inventories; fails for ones that need GUI configuration. | verified for the API shape |

---

### 4a. Addendum: AP 0.8.2a facts that change the plan (verified from the jar and 0.8 docs)

- **Souls need no recipe:** End core = feed 10 endermen to a weak core; husbandry = 3 cows + 3 sheep + 3 chickens. Overpowered cores = matching core + 1 nether star. Weak core is craftable by `turtle.craft` (shaped `RAR/DSD/RLR`: redstone block, peripheral casing, diamond, soul lantern, long-regeneration potion).
- **Dimensions are reachable** with an End automata plus a physical portal (see table above). Colonies in the Nether/End/mining dimension are feasible in principle, each needing portal access.
- **Autocrafting is exposed:** `me_bridge.craftItem(filter)`, `isCrafting`, `getCraftingTasks`, `getCraftableItems`, `importItem`/`exportItem` (`"@north"` for directions, bare names for peripherals). RS bridge is the same API.
- **Config on the live server** (read-only): AP automata ops dig 1 s / useOnBlock 5 s / captureAnimal 50 s + 100 fuel; chunky turtle loads only its own chunk; CC config = pack defaults.
- Still true: the pack's KubeJS has no `computercraft` turtle upgrades, so only vanilla diamond tools plus CC/AP upgrades are available to turtles.

## 5. Gap analysis

Legend: **OK** turtles can do it · **M** doable but needs a machine chain the colony must build · **H** hard/unreliable · **X** blocked as known.

| Node | Class | Why |
|---|---|---|
| Wood, coal, stone, iron, copper, plain ores | OK | pickaxe turtle, furnaces |
| Vanilla/modded crafting-table recipes (many Star level-2 final crafts) | OK | `turtle.craft` |
| ME/AE2 storage + autocraft | M | AE2 is craftable; bridge gives control |
| Power generation, Mekanism, MI, Create chains | M | very large build projects from blueprints; blueprint design is the real cost |
| Allthemodium/Vibranium/Unobtainium ores | H | tier-gated mining and the "mining dim" (`miningDim.js`); a turtle could reach it via End-automata portal warp (untested), but diamond tools probably can't mine the ores |
| Piglich hearts (alloys, Dragon Soul) | H/X | mob drop in a dimension I'm not sure turtles can reach |
| Nether stars ×~98k (A route, if 9× ratio) | X | Wither farm at that scale is not credible |
| Snow Queen trophy (Twilight Forest) | X | boss + dimension |
| Cataclysm `void_forge`, `meat_shredder`, `abyssal_sacrifice` | X/H | recipes unresolved, likely boss-linked |
| Ender Dragon data model, `infused_breath` | X/H | dragon kill; data model also needs Hostile Neural Networks simulation chamber (M) |
| 4× Dragon Egg (`mini_exit`) | **X** | one egg per world |
| Occultism dragon familiar, stable wormhole | H | ritual chains with mob sacrifices; turtles can place items but rituals need activation items on pentacles: via `useOnBlock` maybe |
| Powah 1e9–9e9 FE alloy energizing | M/H | needs an absurd power build and Energizing Orb wiring |
| Hephaestus Forge ritual to make the Star Altar | H | Forbidden Arcanus altar ritual and structure |
| Evilcraft, Roots, Ars Nouveau apparatus recipes | M/H | multiblock-ish interactions via `useOnBlock` |

**Human required (honest list):** killing the Ender Dragon, Wither, Snow Queen and Cataclysm bosses; supplying Dragon Eggs (or finding a renewable source). I can't promise any of these are doable by turtles. Even if the colony could fight, I'd have to see the server's mob rules first.

---

## 6. Bootstrap list (proposed, minimal)

1. One advanced turtle with: pickaxe, wireless modem; **plus** a chest of starter fuel and a few logs.
2. A **host computer** + monitor at the base running the coordinator, with an ender or wireless modem, **chunk-loaded** (needs a player or a server rule).
3. API key set via `settings set` on the coordinator (not in repo).
4. Approved work region coordinates (and approved mining areas), given as a config file.

Items to eliminate later: hand-placed GPS hosts (can be self-built by turtles once >1 exists), fuel chest, the chunk loader (Chunky Turtle may remove it).

---

## 7. Architecture challenge, and testing plan

I broadly agree with the planner/executor split, coordinator, durable state, ME backbone. Challenges:

- **Claude does not have to be online for routine work, and shouldn't be.** Skills are deterministic Lua; Claude is called only on failure, planning checkpoints and new-skill writing. Hard caps per hour/day in config, with a model per role, as you specified.
- **Coordinator failure:** workers keep running their current skill, queue results locally, and retry; on prolonged coordinator loss they park in a safe state (no digging beyond a threshold). A cold standby coordinator is a later milestone.
- **The 60 s HTTP limit:** keep Claude requests small, no server-side tools that take long; use streaming off, `max_tokens` bounded.
- **Blueprints beat free-form building.** Claude writes blueprint data (layer lists), a verified deterministic builder places them.
- **Region safety is a hard gate in the movement layer**, not in the skills: any `turtle.dig/place/move` outside the approved box is refused.
- **Testing:** the simulated world in plain Lua 5.2 (grid, blocks, inventory, fuel, reboot, rednet), run under the installed CraftOS-PC for fidelity. Working invocation is recorded in `craftos --headless --rom <share/craftos> --mount-rw smoke=$PWD --exec '...'`.
- **Installer:** one-line `wget run` from GitHub raw; versioned manifest; turtles self-update from the coordinator.

---

## 8. Milestones (proposed, each with an acceptance test)

| # | Milestone | Acceptance test |
|---|---|---|
| M1 | One durable turtle | In sim and in game: refuels itself, mines within region, deposits, survives forced reboot mid-dig and server restart with zero lost items and correct position |
| M2 | Coordinator + workers | 2 workers, no collisions in 1000 simulated ticks, item ledger matches reality |
| M3 | Self-replication | New turtle crafted from raw gathered materials and joins the colony |
| M4 | Storage + autocraft | AE2 system built by the colony; a request for N of an item is fulfilled |
| M5 | Power + first machine chains | measured FE/t and a machine line producing steadily |
| M6+ | Tree walk by mod | each step gated by the extracted tree; **stop and report at the first X node** |

---

## 9. Recommended reduced scope

Do M1–M4 (a genuinely useful, safe automation colony), then M5+ as far as the extracted tree allows, with the colony reporting the **first blocked node** instead of flailing. Route B is circular (see §1a), so the Star target is route A only. Before committing months, verify in game (JEI) that the Oritech nether-star particle recipe, Mekanism antimatter and Hostile Neural Networks paths are enabled, since the whole plan rests on them.

---

## 10. Questions for you

- **Q1.** Where are `claude.lua`, `learner.lua`, `body.lua`? The repo was empty. Please add them.
- **Q2.** Exact pack version and CC/AP versions on the server, and whether `computercraft-server.toml` and the AP config differ from the pack defaults (HTTP rules, fuel, `enableChunkyTurtle`).
- **Q3.** Server rules: chunk loading limits, FTB Chunks claims, region coordinates and size, max concurrent turtles, and whether mob farms or spawning large amounts of mobs are allowed.
- **Q4.** Do I download the ATM10 server pack (~several GB) to extract every recipe from the jars and close the tree?
- **Q5.** API budget (per day and per month), and which models you want per role.
- **Q6.** Is a human-supplied one-off (dragon egg, boss drops) acceptable, or does "no human interaction" mean none ever?

## 11. Sources

- ATM10 repo: https://github.com/AllTheMods/ATM-10 (paths cited inline)
- CC:Tweaked source, branch `mc-1.21.x`: https://github.com/cc-tweaked/CC-Tweaked (`TurtleInventoryCrafting.java`, `TurtleBrain.java`, `TurtleTool.java`, generated `turtle_upgrade` JSON)
- Advanced Peripherals docs repo, branch 0.7: https://github.com/IntelligenceModding/Advanced-Peripherals-Documentation
- Advanced Peripherals releases (search result): https://modrinth.com/mod/advancedperipherals/changelog
- CraftOS-PC 2.8.3: https://github.com/MCJack123/craftos2/releases/tag/v2.8.3
