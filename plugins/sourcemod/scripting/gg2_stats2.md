# gg2_stats2 - stats v2 recorder (issue #44)

Records raw game facts into the stats v2 tables, in each server's own schema (`public` on main,
`insurgency-test` on test). It replaced the old stats plugins (gg2_mstats2, gg2_medic_tracker,
map_logger, gg2_connection_tracker); their tables stay as read-only history that the views read
(`stats_15_retire_old.sql`). Every total (lifetime kills, K/D, wins, accuracy, killstreaks, play
and medic time, ...) is a view in
`configs/sql-init-scripts/pgsql/stats_05..07_views.sql`. The design and its reasoning are in
issue #44.

The one thing kept that could be derived is a cache: each finished round's per-player results
(`player_round_results`, `stats_03_results.sql`), so lifetime totals add up rounds instead of every
raw kill. The plugin recomputes a round's cache in every flush once the round is over; rounds not
cached yet are computed live by the views, and a boot recomputes every round when the definitions
change. Any row can be rebuilt from the raw tables, and the schema test checks it is.

## What it records

| Table | From |
| --- | --- |
| `server_builds`, `server_boots` | `configs/gg2_build.cfg` (written into the image from the Makefile's `GIT_COMMIT` / `IMAGE_VERSION`), engine uptime |
| `map_runs`, `rounds` | map start/end, `round_start`, `round_freeze_end`, `round_end` (winner, reason), `game_end`, the game's round MVP (`CINSServerGameStats::FindTopPlayers`) |
| `survival_levels`, `counterattacks` | `round_level_advanced`; `m_bCounterAttack` polled every second |
| `sessions`, `name_changes` | first admin check per SteamID, `player_disconnect`, `player_changename`. Names are kept without bm2_respawn's class tags (`[ADMIN]`, `[MEDIC]`, `[SGT]`, `[MG]`), so a tag change isn't a name change |
| `player_spans` | `player_team`, `player_pick_squad`, round start/end, disconnects |
| `spawns`, `spawn_items` | `player_spawn` + 0.5 s: gear by theater name, weapons by classname. A kit handed over within 10 s of the spawn (`CINSPlayer::Resupply` detour: a LoadoutSaverSlots load, or the buy menu in the spawn zone) replaces the recorded items and upgrades (issue #147) |
| `kit_changes` | each change to a life's kit after its spawn kit (issue #148): a `CINSPlayer::Resupply` (detour) or a weapon pickup or drop (SDKHooks) schedules a check 0.1 s later, which compares the kit with the one last recorded and writes only the items and upgrades added or removed. Events inside one check are one change, with the strongest cause (resupply, then pickup, then drop). The kit at a moment is `stats_kit_at(steam_id, at)` |
| `kills`, `team_kill_forgives` | every `player_death`, bots' included (each side's team, positions, assister, deathflags, last hitgroup, killer's stance and aim), and the killing blow's damage from its `player_hurt`; `TeamKill_OnForgiven` |
| `hits` | every other `player_hurt` with a human on either side: both sides, positions, weapon, hitgroup, damage, health left, damage bits, attacker's stance and aim |
| `objective_events`, `objective_participants` | `controlpoint_captured` / `_neutralized` (cappers), `object_destroyed`, plus a cache's own damage hook for caches the game credits to nobody (a bomber's IED) |
| `revives`, `revive_helpers`, `heals`, `heal_holds` | bm2_respawn's `Stats_OnRevive`, `Stats_OnHealTick`, `Stats_OnHealHold` |
| `fire_support_calls` | FireSupport's `FireSupport_OnCallResult`, `FireSupport_OnRefund` |
| `player_rounds` | the game's round stats (score, capture ticks, resets) as deltas; suppressions, flashes |
| `player_round_weapons` | shots and shots that hit (as gg2_mstats2 attributes them), `weapon_reload`, `weapon_deploy`, `time_weapon` |
| `map_run_cvars` | the cvars listed in `configs/gg2_stats2_cvars.txt`, at map start |
| `theater_versions`, `theater_*`, `map_runs.theater_version_id` | the theater file the engine loaded, read again at map start (see Theaters) |
| `punitive-persistence.player_connections` | the client's IP at each new session |
| `hits.inflictor` | the damage's inflictor class (`SDKHook_OnTakeDamage`) when it was not the attacker: a grenade, rocket or cache (issue #113) |
| `objective_events.attackers_alive` | the attacking team's living players when the objective fell. For a cache that is the team that doesn't own it, even when a defender's own grenade, rocket or fire set it off. `team` is then the defender's team: the game credits whichever player it scores the kill to |
| `capture_progress` | the active objective's `m_iCappingTeam`, polled 4 times a second: capture starts and interruptions |
| `objective_zone_visits` | `controlpoint_starttouch` / `_endtouch` on the active objective; closed by death, disconnect, the objective changing or the round ending |
| `bot_stuck_spells` | each living bot's position once a second during live play: under `gg2_stats2_stuck_distance` (32) units for `gg2_stats2_stuck_seconds` (15) |
| `bot_spawn_exits` | each bot life: the spawn-zone player flag (0x800) polled 4 times a second, its first shot or hit, and an enemy in line of sight while in spawn (once a second) |
| `map_votes`, `map_vote_options`, `map_vote_ballots` | the end-of-map vote: `CMapVoting::StartVote` / `RegisterVote` / `EndVote` detours and the `MapVoteStart` user message; a vote still open at map end is `cut_short` |
| `round_perf` | the time between server frames during live play, and the most bots alive |
| `player_feedback` | `!fb <text>` (once per 30 s per player), with where they stood and looked |
| `admin_actions` | `OnLogAction`: every line a plugin logs with `LogAction` against a player, a human by SteamID or a bot by name (issue #123) (slay, ignite, slap, kick, mute, rename, from a command or the admin menu), with the verb between the two players as the action and what follows as details; `round_id` NULL between rounds (issue #121) |
| `admin_action_deaths` | `player_death`: a death in the same tick as an action on the player (slay and slap kill inside the call that logs them), or one whose killing blow's inflictor is the `entityflame` an ignite created in its tick (`OnEntityCreated` + `m_hEffectEntity`). Bots' deaths are linked by name. TimeBomb and FireBomb deaths aren't linked |
| `trace_rounds` | gg2_trace's `Trace_OnRoundStart` / `Trace_OnRoundEnd`; the trace-uploader fills in the object key (see `gg2_trace.md`) |

The forwards it listens to are declared in `include/gg2_stats.inc`. Everything added for issue #113
is written only for rounds with a person on a team, like the round row itself. insurgency-mapgen reads
it through the `mapgen_*` views (`mapgen-views.md`).

### Damage

A hit's damage is the health it took. `player_hurt`'s `dmg_health` is that for a hit the victim
survives, but on a killing blow it is the whole uncapped damage: one rifle headshot on a bot reported
561050, and M107 kills 5000-77000 (measured on test, 2026-11-28). So the plugin reads the victim's
health in an `OnTakeDamage` hook, which runs just before the game applies the hit and fires
`player_hurt` in the same tick, and records health before minus health after.

Each hit is stored once: a killing blow as its `kills` row (`kills.damage`), any other as a `hits`
row. Damage dealt and taken, and hits by body part, are added up from the two by the per-round
cache, not counted separately.

Two things the game reports need correcting:

- `player_hurt`'s `hitgroup` is the victim's last hit location, even for damage that has none (a fall
  after a bullet hit came through as `right_arm`). Only bullets and melee keep it; anything else is
  `generic`, for hits and for the kill's hitgroup.
- A restart or crash ends every session without a `player_disconnect`. When the plugin first reaches
  the database after a boot, it closes sessions earlier boots left open at this boot's start, with
  `disconnect_reason` `server restarted`.

### Loading mid-map

A plugin loaded during a map (`sm plugins load`, or a changed `.smx` reloaded at a map change once
players are in) cannot know what the earlier instance wrote. It:

- skips the `OnMapStart` SourceMod calls right after `OnPluginStart`, which would start the map over;
- reads players' SteamIDs before the round's score baselines, so the round's score is not counted
  twice;
- writes nothing until it has read from the database, for this boot and map, the open map run, the
  round's start and live times, and the open sessions, and then carries on with those rows. The map
  start cannot be worked out on the server: game time stands still while the server is empty, so it
  came out 150 s off on test, outside `stats_round_id`'s 5 s match.

It counts as mid-map only with a client in the game, because `GameRules_GetProp` is a native error
until the map has loaded (gg2_hostname_rounds measured the same). A load with nobody in the game
starts a new map run. `sm_stats2_status` (server console) prints the plugin's state.

### Theaters

Each map run records which theater content it used (issue #87), so costs, class restrictions and
upgrade fits can be read for any run, and the Discord bot can read the current rules without a copy
of the theater in its image. The tables are in `stats_11_theaters.sql`.

Once per map, after `gg2_theater_items` has read the engine's tables (`TheaterItems_OnReady`):

1. **The file.** `scripts/theaters/<mp_theater_override>_<mode>.theater`, or
   `<mp_theater_override>.theater` if that does not exist: the order the engine tries them in
   (inferred, not read from the binary). On test that is gg2_fastdl's content-hashed copy; main's
   playlist forces a name that already ends in `_checkpoint`, so main reads the bare name from the TUG
   workshop item. `KeyValues.ImportFromFile` reads through the engine's file system, so it finds the
   workshop copy and merges `#base` as the game does.
2. **Import.** Each definition is merged over the one it imports, recursively, its own keys winning:
   `tools/theater-build`'s merge (`MergePairs`). Only what `stats_theater_rows` reads is kept: every
   leaf of a definition and a few blocks (`allowed_weapons`, `allowed_items`, `weapon_slots`, ...).
   A conditional block (`"?nightmap" { "ins_nightvision" { ... } }`) is registered by the game as an
   item itself, named `?nightmap` (gear 16 on test, on a day map), and its contents only where the
   condition holds. Both are recorded, with their `condition`, when `gg2_theater_items` shows the game
   registered them.
3. **The check.** The names read in each category (weapons, upgrades, explosives, gear) must be
   exactly the ones `gg2_theater_items` read from the engine, and the engine's ids come from it. Any
   difference means the file was read differently from the game: the theater is not recorded for
   that map, the cvars still are, and the log says which name or count differed. Classes cannot be
   checked; `gg2_theater_items` cannot read their names.
4. **Sending it.** The document (~230 KB of JSON, the same one
   `tools/stats-schema-test/theater_doc.py` makes from a file) is appended in ~33 pieces to the
   transaction-local setting `stats.theater`, and `stats_record_theater()` reads it. That happens in
   the map run's first flush with round rows, since the call names the run through the round key.
   The function reuses one of the server's 10 most recently used versions if the contents match
   (~200 ms on the database), and otherwise inserts a new version (~2,200 rows). It never fails the
   flush: an error is logged in the database log as a warning and that run's theater stays NULL.

`sm_stats2_status` prints whether this map's theater has been read and is waiting for a flush.

## Enabling it on a server

1. Nothing to create by hand: the `stats_*.sql` files make the tables in the database user's own
   schema, where its unqualified names resolve. Until the tables exist, the plugin records nothing
   and logs why (it checks again each map start).
2. The server's `database-migrations.cfg` lists `stats_00_legacy_rename.sql` first, the other
   `stats_*.sql` files after the old ones (`stats_04_old.sql` builds views over the old tables), and
   `player_connections.sql` under `punitive-persistence`. While the old plugins still wrote, four v2
   tables were `maps`, `player_rounds`, `player_round_weapons` and `fire_support_calls`;
   `stats_00_legacy_rename.sql` renamed the old ones to `legacy_*` and gave v2 the names.
3. The image ships `gg2_stats2.smx` (the `sourcemod-plugins-gg2-stats2` stage).
4. Once, by hand, copy the old IP history across (the command is at the top of
   `player_connections.sql`), check it, then drop the old table with `retire_connection_log.sql`.

## Testing

`tools/stats-schema-test/run.sh` (docker + psql) builds a database laid out like production, applies
every file twice the way DatabaseMigrator does, checks the views' arithmetic against old data written
by both systems, and replays two of this plugin's flushes statement for statement. `theaters.sql`
records test's checkpoint and survival theaters as this plugin sends them, and checks the version
reuse, the lists, the views, and that a theater the schema cannot take leaves the flush alone. `results.sql`
checks the per-round cache: killstreaks built from rounds equal the plain definition over every
kill, caching changes no view's output, and every cached row equals its round's live computation.

## Still to confirm on the test server

These come from reading `server_srv.so`, not from watching a live game:

- `m_iCurrentStance` values 0/1/2 = standing/crouched/prone.
- `m_iPlayerFlags` bits 0x1 iron sights, 0x2 bipod, 0x20 focus (from `SetIronsightsState`,
  `SetBipodState`, `CINSPlayerShared::SetFocusMode`).
- `time_weapon`'s `weapon` and `weapon_deploy`'s `weaponid` being theater weapon ids.
- The order SourceMod runs `OnMapEnd` and `OnClientDisconnect` at a map change (either order is
  handled, but worth a look in the data).
- `admin_actions` (issue #121) with a person: the rows and their links, and that Core's log and
  gg2_admin_logger's Discord post still happen. The engine side was confirmed with bots on test
  (2026-12-16): `sm_slay` and `sm_slap` deaths fire in the action's tick, `sm_burn` makes its flame in
  its tick and that flame is the inflictor of the burning death, a second `sm_burn` reuses the first
  flame, and players `gg2_burn` set alight by spreading fire aren't linked.
- The theater capture's first run on each server: the `Theater ... read` log line, no name-check
  error, and a `theater_version_id` on the map run. Main is the real test of reading the workshop
  copy through `ImportFromFile` with its `#base` chain.
