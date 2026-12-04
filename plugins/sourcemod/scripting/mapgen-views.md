# mapgen_* views - insurgency-mapgen's contract with the stats database (issue #113)

insurgency-mapgen reads the database-side data of issue #113 through read-only views named
`mapgen_*`. These views are the contract between the two projects:

- `stats_14_traces.sql` creates them. Each view names its columns, so adding a column to a table
  doesn't change a view.
- **Change them only in a new migration**, and keep their existing columns and meanings. mapgen's
  queries depend on them.
- They hold no names, IP addresses or chat. SteamIDs appear as stored. If mapgen wants anonymous ids
  for training, it hashes them on its side.

## Where they are and how to connect

The views sit **beside the tables, in each server's own stats schema**:

| Server | Schema | Example |
| --- | --- | --- |
| main | `public` | `public.mapgen_rounds` |
| test | `insurgency-test` | `"insurgency-test".mapgen_rounds` |

Each server's migrator creates its own copy when that server migrates, so test has them first. Both
schemas are in the same database (`sourcemod-insurgency-stats`), so one connection reads both.

- **Role:** `mapgen-reader`, logged in with an mTLS client certificate (no password). It's a member
  of `pg_read_all_data`, so it can read any table, but its queries should stick to the views.
- **Endpoint:** the read-only pooler, `insurgency-postgres-pooler-ro.tug2.svc`. That's the replica, so
  reads never load the primary.
- **Always use schema-qualified names.** The pooler doesn't keep `search_path`, so an unqualified
  `mapgen_rounds` won't resolve.

To treat the two servers as one, union them, with a column saying which server each row came from:

```sql
SELECT 'main' AS server, * FROM public.mapgen_rounds
UNION ALL
SELECT 'test', * FROM "insurgency-test".mapgen_rounds;
```

Ids (`round_id`, `map_run_id`, `vote_id` and the rest) are separate sequences in each schema. Join
them only within one schema, or carry `server` along as part of the key.

## The views

Times are `timestamptz`. Positions are world units. A `control_point` counts objectives from 0.

| View | One row per | Columns |
| --- | --- | --- |
| `mapgen_map_runs` | map run | `map_run_id, started_at, game_over_at, map_name, game_mode, theater, theater_version_id, map_version_id, objective_layout_id` |
| `mapgen_rounds` | round | `round_id, map_run_id, round_number, started_at, live_at, ended_at, winner, end_reason` |
| `mapgen_sessions` | connection | `steam_id, connected_at, disconnected_at, disconnect_reason` |
| `mapgen_map_votes` | end-of-map vote | `vote_id, map_run_id, started_at, ended_at, result, winner_option, humans_present, voters` |
| `mapgen_map_vote_options` | option of a vote | `vote_id, option_index, map_name, game_mode, votes` (a voter's last ballot counts) |
| `mapgen_map_vote_ballots` | ballot cast | `vote_id, option_index, steam_id, voted_at` (a changed vote adds a row) |
| `mapgen_map_change_retention` | person at a map change | `map_run_id, next_map_run_id, steam_id, status`: `stayed`, `left` or `joined`, judged 3 minutes into the next map |
| `mapgen_objective_zone_visits` | stay in the active objective's zone | `round_id, control_point, steam_id, bot_name, team, entered_at, left_at` |
| `mapgen_capture_progress` | capture start or interruption | `round_id, control_point, at, kind, attackers_alive` |
| `mapgen_objective_events` | objective captured, neutralized or destroyed | `objective_event_id, round_id, at, kind, control_point, team, weapon_name, attackers_alive` |
| `mapgen_counterattacks` | counterattack | `round_id, control_point, started_at, ended_at, finale` |
| `mapgen_bot_stuck_spells` | bot stuck for 15 s or more | `round_id, bot_name, started_at, ended_at, x, y, z, control_point, nav_area_id` |
| `mapgen_bot_spawn_exits` | bot life | `round_id, bot_name, bot_class_id, spawned_at, left_spawn_at, first_engaged_at, first_enemy_seen_at, ended_at` |
| `mapgen_round_perf` | round | `round_id, frames, frame_ms_mean, frame_ms_max, frames_over_tick, max_living_bots` |
| `mapgen_trace_rounds` | traced round | `round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots, json_key, json_bytes, uploaded_at` |
| `mapgen_hits` | hit that didn't kill | `round_id, hit_at, victim_*/attacker_* (steam_id, bot_name, team, x, y, z), weapon_name, inflictor, hitgroup, damage, damagebits` |

Every column carries a `COMMENT ON` copied from its source table. `\d+ public.mapgen_hits` shows them.

### Meanings worth knowing

- **Votes:** `result` is one of:
  - `map`: an offered map won (`winner_option`);
  - `same_map`: this map again;
  - `no_votes`: nobody voted, and the game starts another vote with new options;
  - `cut_short`: an admin changed the map mid-vote.

  Negative option indexes are special options such as "this map again". They have no map.
- **Retention:** `left` versus `stayed` separates people who left at the map change from those who
  stayed. `joined` is someone new in the next map. Leaving mid-map is `sessions.disconnected_at`
  falling before `rounds.ended_at`.
- **`bot_spawn_exits`:**
  - `first_engaged_at` is the bot's first shot, hit or hit taken.
  - `first_enemy_seen_at` is checked once a second, and only while the bot is still in its spawn zone.
- **`round_perf.frames_over_tick`** counts frames that came more than 1.5 tick intervals after the one
  before.
- **Caches destroyed by a defender:** `mapgen_objective_events.team` is the team of the player the
  game credits, so a defender whose own grenade, rocket or fire set the cache off shows as
  `insurgents`. `attackers_alive` is still the attacking side's count.
- **Caches the game credits to nobody** (a suicide bomber's IED has no thrower, so the game fires no
  event) are recorded too, from the cache's damage. `team` is the team of whoever owned what hit it
  (the bomber's), or `security` when nobody did, and `weapon_name` is the inflictor's class.
- **Only played rounds** (a person on a team) have rows in these tables.

## Traces

The per-round traces themselves are in the private trace bucket, not the database. See
`gg2_trace.md`. `mapgen_trace_rounds` is the index: `trace_round` is the trace's `round` id, and
`json_key` is its object key once uploaded.
