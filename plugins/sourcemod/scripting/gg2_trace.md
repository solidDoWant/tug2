# gg2_trace - per-round traces for insurgency-mapgen (issue #113)

gg2_trace records every round as a **human trace, version 2**, the format insurgency-mapgen defines in
its `docs/dev/human-trace.md`. That document is the source of truth for the fields: this plugin follows
it on master, not the wording of issue #113. Each trace holds:

- Every person's position, view, velocity, stance, lean, sprint, held buttons, weapon, rounds in the
  weapon and health. People are sampled 32 times a second and bots 4 times.
- The rounds in each magazine carried for the primary weapon, once a second.
- Each life's kit.
- The round's events: shots with each pellet's direction, damage and kills named by what actually dealt
  them, throws (cooked, cancelled, dropped on death), reloads, racks, drops and pickups, doors,
  breakables, fire support, objectives, the round clock, jumps, flashbangs, lights and night vision.

The traces are training data for mapgen's player model. They hold no names, SteamIDs or IP addresses;
a person is a random id that is new on each connection and on each team change.

## Pipeline

```
gg2_trace ──JSON lines──▶ spool volume ──▶ trace-uploader ──gzip──▶ private bucket ──▶ mapgen ingest
    │                                           │
    └─ Trace_OnRoundStart/End ─▶ gg2_stats2 ─▶ trace_rounds ◀─ json_key, json_bytes, uploaded_at
```

1. **gg2_trace** writes `<sm_trace_dir>/<round>.jsonl.part` while the round is played. When the round
   ends it renames the file to `<round>.jsonl`. A round with no person on a team is deleted instead.
   The line format is described at the top of `gg2_trace.sp`.
2. **gg2_stats2** writes the round's `trace_rounds` row: the trace's ids, rates and player counts. It
   takes them from the `Trace_OnRoundStart` and `Trace_OnRoundEnd` forwards in `include/gg2_stats.inc`.
3. **trace-uploader** (`tools/trace-uploader`, a sidecar sharing the spool volume) does the rest:
   - assembles the round into the spec's single JSON object, with events sorted by time;
   - gzips it and uploads `v2/YYYY/MM/DD/<round>.trace.json.gz` (the round's UTC start date);
   - sets `json_key`, `json_bytes` and `uploaded_at` on the round's `trace_rounds` row.

   If the row isn't there yet, it keeps `<round>.indexed.json` and retries for up to 7 days. A
   `.part` file nobody has written to for 30 minutes is a round the server never finished, because it
   stopped or crashed. The uploader closes it at its last record with a `round_end` of reason
   `other`. A file it cannot read is kept as `<round>.jsonl.bad`.
4. **insurgency-mapgen's ingest** (mapgen's side) reads new objects and validates them. It writes the
   Parquet copy beside each JSON, or `rejected/<round>.json` with the reason. It never deletes or
   moves the JSON. Writer bugs it finds come back here.

No mapgen code runs in tug2. The CI side pins mapgen's validator: `make -C tools/trace-uploader
check` assembles synthetic rounds that cover every line kind and event type, then runs `mapgen-trace
check` on them.

## The bucket stays private

Keep the bucket private, with no public read, even though traces hold no identities. The
`trace_rounds` table links each trace to its database round, and positions and times in a trace could
in principle be matched against `hits` and `kills`, which name SteamIDs. Only the uploader (write) and
mapgen's build workers (read/write) have access. Objects are kept forever, with no lifecycle rule.

## Settings

| Cvar | Default | Meaning |
| --- | --- | --- |
| `sm_trace_enabled` | 1 | Record traces at all. |
| `sm_trace_dir` | empty | The spool directory, shared with the uploader. Empty: record nothing. |
| `sm_trace_rate` | 32 | Samples per second for people. Must divide the tickrate (64). |
| `sm_trace_bot_rate` | 4 | Samples per second for bots, 0 for none. Must divide the tickrate. |

Both servers set `sm_trace_dir "/traces"` in `cfg/sourcemod/gg2_trace.cfg`. SourceMod's file functions put the game directory in front of any path not starting with `file://`, so the plugin passes an absolute directory as `file:///traces`.
Each server has its own spool volume and uploader. The image creates `/traces` owned by the server's user, so a named volume mounted
there starts out writable. The uploader runs as the same user (1000) because it renames and deletes
the server's files.

## Where each piece comes from

Every hook was seen working on the test server in issue #113's Phase 0. The hooks are listed in
`gamedata/tug2.games.txt`, and the reasoning is in issue #113's plan. A few details explain odd
values in the output:

- **Time zero is the round_start event**, the start of the freeze. The spec's `round_start` event is
  written when the freeze ends. Times are game ticks divided by the tickrate, so sample times are
  exact.
- **`clip` counts the chambered round** for weapons that track it. Grenades and other weapons with no
  magazine are -1.
- **Magazines** are read from the player's magazine map, only through the slots the game itself treats
  as valid. Reading past them crashed the test server once. Shotguns and other weapons loaded one
  shell at a time write `[]`.
- **`damage.weapon`** is the inflictor's class when something other than the attacker dealt the damage
  (`grenade_m67`, `rocket_rpg7`, `obj_weapon_cache`). Otherwise it's the attacker's weapon.
- **`kit_change`** is written for every resupply that hands over a different kit from the last one
  written for the life: a kit confirmed in the buy menu, and (since issue #148) one handed over any
  other way, such as a LoadoutSaverSlots `!loadlo`. A resupply that leaves the kit as it was is a plain
  `resupply`.
- **`rack`** is the first draw after a spawn or resupply, which chambers a round. A weapon that was
  picked up was always already loaded.
- **Fire modes** other than semi, burst and auto (rapid, slow, bolt, pump) are not written; the format
  has no value for them.
- **`throw.cooked`** counts from the moment the spoon flies. A grenade dropped live by its dying holder
  is a throw with `dropped` and no direction.
- **Doors and breakables** carry `hammer`, the map's own id, which stays the same across map runs.
- **Caches:** `cache_destroyed.by` is whoever the game credits, so it can be a defender whose own
  grenade, rocket or fire set the cache off. The game credits nobody, and fires no event, when what
  destroyed the cache has no player behind it in the game's eyes. A suicide bomber's IED (gg2_bomber)
  is one: an IED has no thrower. The plugin writes those from the cache's own damage hook instead,
  with `by` the owner of what hit it (the bomber), or null.
  Each hit that lowers a cache's health writes a `cache_damaged` event: `stage` (the objective nearest
  the cache), `weapon` (the inflictor's class for a grenade, rocket, fire or explosion, else the
  weapon's item name), `amount` (health lost) and `by` (the player, else the owner of what hit it; left
  out when nobody). A cache's health is CBaseObject's own float (200 when full), read at its offset;
  its `m_iHealth` is always 0.
  The game ignores club, crush and slash damage on caches, and bullets unless the cache allows them,
  so those write nothing.
- **Fire deaths:** gg2_burn renames the kill feed's `entityflame` to `Burnt Up`; the trace writes
  `entityflame`.

## Testing on the test server

- `ls /traces` inside the test container shows the round being written, as a `.part` file.
- The uploader's log (`docker logs` of its container) shows one `uploaded` line per round, with its
  size.
- The round's row: `SELECT * FROM trace_rounds ORDER BY round_id DESC LIMIT 5`.
- Validate an uploaded round yourself with `mapgen-trace check <file>` (see the Makefile for the pinned
  version).

Measured on test before main (mapgen asked for these): see issue #113 for the gzipped trace size per
round and the server's frame time with gg2_trace loaded and unloaded (`round_perf`).
