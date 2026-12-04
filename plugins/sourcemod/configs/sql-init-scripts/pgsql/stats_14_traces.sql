-- =====================================================
-- Stats v2 (issue #44), part 14: the additions of issue #113 - per-round trace files, objective
-- timelines, stuck and idle bots, map votes and rejoins, server frame time - and mapgen's read-only
-- views over them. Needs stats_01..13.
--
--   - trace_rounds: one row per round recorded by gg2_trace, pointing at the round's trace file in
--     object storage (insurgency-mapgen's docs/dev/human-trace.md, version 2). gg2_trace inserts it
--     at the round's end; the trace-uploader sidecar sets the object key once the file is uploaded.
--   - capture_progress, objective_zone_visits: how each objective was fought for (capture starts and
--     interruptions, who stood in the zone). Completions stay in objective_events, which gains
--     attackers_alive.
--   - bot_stuck_spells, bot_spawn_exits: bots that stop moving, and defenders that stay in spawn.
--     Bots have no players row, so a bot is its round and name, as in hits and kills.
--   - map_votes, map_vote_options, map_vote_ballots: every end-of-map vote.
--   - round_perf: the server's frame time per round.
--   - player_feedback: !fb text.
--   - hits.inflictor (added in stats_02, commented here): what dealt the damage when it was not the
--     attacker (a grenade, a rocket, a cache).
--
-- Totals are views (v_map_votes, v_map_vote_tallies, v_map_preference, ...), never stored. The
-- mapgen_* views at the end are insurgency-mapgen's contract (plugins/sourcemod/scripting/mapgen-views.md): change them only
-- in a new migration, and keep their columns. Comments are in this file.
-- =====================================================

DO $$ BEGIN CREATE TYPE capture_progress_kind AS ENUM ('start', 'interrupted');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN CREATE TYPE map_vote_result AS ENUM ('map', 'same_map', 'no_votes', 'cut_short');
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

-- hits.inflictor is added in stats_02_events.sql, before stats_05 recreates v_hits (which selects h.*).
ALTER TABLE objective_events ADD COLUMN IF NOT EXISTS attackers_alive SMALLINT CHECK (attackers_alive >= 0);

CREATE TABLE IF NOT EXISTS trace_rounds (
    round_id       BIGINT PRIMARY KEY REFERENCES rounds,
    trace_round    TEXT NOT NULL UNIQUE CHECK (trace_round ~ '^[0-9a-f]{32}$'),
    trace_session  TEXT NOT NULL CHECK (trace_session ~ '^[0-9a-f]{32}$'),
    format_version SMALLINT NOT NULL CHECK (format_version >= 1),
    rate_hz        SMALLINT NOT NULL CHECK (rate_hz BETWEEN 16 AND 128),
    bot_rate_hz    SMALLINT NOT NULL CHECK (bot_rate_hz >= 0 AND bot_rate_hz <= rate_hz),
    humans         SMALLINT NOT NULL CHECK (humans >= 0),
    bots           SMALLINT NOT NULL CHECK (bots >= 0),
    json_key       TEXT,
    json_bytes     BIGINT CHECK (json_bytes > 0),
    uploaded_at    TIMESTAMPTZ,
    CHECK (num_nulls(json_key, json_bytes, uploaded_at) IN (0, 3))
);

CREATE TABLE IF NOT EXISTS capture_progress (
    round_id        BIGINT NOT NULL REFERENCES rounds,
    control_point   SMALLINT NOT NULL CHECK (control_point >= 0),
    at              TIMESTAMPTZ NOT NULL,
    kind            capture_progress_kind NOT NULL,
    attackers_alive SMALLINT NOT NULL CHECK (attackers_alive >= 0),
    PRIMARY KEY (round_id, control_point, at, kind)
);

CREATE TABLE IF NOT EXISTS objective_zone_visits (
    round_id      BIGINT NOT NULL REFERENCES rounds,
    control_point SMALLINT NOT NULL CHECK (control_point >= 0),
    steam_id      BIGINT REFERENCES players,
    bot_name      TEXT,
    team          team NOT NULL,
    entered_at    TIMESTAMPTZ NOT NULL,
    left_at       TIMESTAMPTZ NOT NULL CHECK (left_at >= entered_at),
    CHECK (num_nonnulls(steam_id, bot_name) = 1)
);
CREATE INDEX IF NOT EXISTS idx_objective_zone_visits_round ON objective_zone_visits (round_id);
CREATE INDEX IF NOT EXISTS idx_objective_zone_visits_steam_id ON objective_zone_visits (steam_id) WHERE steam_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS bot_stuck_spells (
    round_id      BIGINT NOT NULL REFERENCES rounds,
    bot_name      TEXT NOT NULL,
    started_at    TIMESTAMPTZ NOT NULL,
    ended_at      TIMESTAMPTZ NOT NULL CHECK (ended_at >= started_at),
    x REAL NOT NULL, y REAL NOT NULL, z REAL NOT NULL,
    control_point SMALLINT CHECK (control_point >= 0),
    PRIMARY KEY (round_id, bot_name, started_at)
);

CREATE TABLE IF NOT EXISTS bot_spawn_exits (
    round_id            BIGINT NOT NULL REFERENCES rounds,
    bot_name            TEXT NOT NULL,
    bot_class_id        SMALLINT REFERENCES bot_classes,
    spawned_at          TIMESTAMPTZ NOT NULL,
    left_spawn_at       TIMESTAMPTZ CHECK (left_spawn_at >= spawned_at),
    first_engaged_at    TIMESTAMPTZ CHECK (first_engaged_at >= spawned_at),
    first_enemy_seen_at TIMESTAMPTZ CHECK (first_enemy_seen_at >= spawned_at),
    ended_at            TIMESTAMPTZ NOT NULL CHECK (ended_at >= spawned_at),
    PRIMARY KEY (round_id, bot_name, spawned_at)
);

CREATE TABLE IF NOT EXISTS map_votes (
    vote_id       BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    map_run_id    BIGINT NOT NULL REFERENCES map_runs,
    started_at    TIMESTAMPTZ NOT NULL,
    ended_at      TIMESTAMPTZ CHECK (ended_at >= started_at),
    result        map_vote_result,
    winner_option SMALLINT,
    CHECK ((result = 'map') = (winner_option IS NOT NULL) OR result IS NULL AND winner_option IS NULL),
    CHECK ((result IS NULL) = (ended_at IS NULL) OR result = 'cut_short'),
    UNIQUE (map_run_id, started_at)
);

CREATE TABLE IF NOT EXISTS map_vote_options (
    vote_id      BIGINT NOT NULL REFERENCES map_votes,
    option_index SMALLINT NOT NULL,
    map_name     TEXT REFERENCES v2_maps,
    game_mode    TEXT REFERENCES game_modes,
    CHECK (num_nulls(map_name, game_mode) IN (0, 2)),
    CHECK ((option_index >= 0) = (map_name IS NOT NULL)),
    PRIMARY KEY (vote_id, option_index)
);

CREATE TABLE IF NOT EXISTS map_vote_ballots (
    vote_id      BIGINT NOT NULL,
    option_index SMALLINT NOT NULL,
    steam_id     BIGINT NOT NULL REFERENCES players,
    voted_at     TIMESTAMPTZ NOT NULL,
    PRIMARY KEY (vote_id, steam_id, voted_at),
    FOREIGN KEY (vote_id, option_index) REFERENCES map_vote_options
);

CREATE TABLE IF NOT EXISTS round_perf (
    round_id          BIGINT PRIMARY KEY REFERENCES rounds,
    frames            INTEGER NOT NULL CHECK (frames > 0),
    frame_ms_mean     REAL NOT NULL CHECK (frame_ms_mean >= 0),
    frame_ms_max      REAL NOT NULL CHECK (frame_ms_max >= frame_ms_mean),
    frames_over_tick  INTEGER NOT NULL CHECK (frames_over_tick >= 0 AND frames_over_tick <= frames),
    max_living_bots   SMALLINT NOT NULL CHECK (max_living_bots >= 0)
);

CREATE TABLE IF NOT EXISTS player_feedback (
    steam_id BIGINT NOT NULL REFERENCES players,
    at       TIMESTAMPTZ NOT NULL,
    round_id BIGINT REFERENCES rounds,
    x REAL, y REAL, z REAL,
    yaw REAL, pitch REAL,
    body     TEXT NOT NULL CHECK (length(body) BETWEEN 1 AND 256),
    PRIMARY KEY (steam_id, at)
);

-- ---------------------------------------------------------------------------------------------
-- Views. Totals and joins only; nothing here is stored.

-- A voter's last ballot in each vote is the one that counts (a changed vote adds a row).
CREATE OR REPLACE VIEW v_map_vote_tallies AS
WITH last AS (
    SELECT DISTINCT ON (vote_id, steam_id) vote_id, steam_id, option_index
    FROM map_vote_ballots ORDER BY vote_id, steam_id, voted_at DESC
)
SELECT o.vote_id, o.option_index, o.map_name, o.game_mode, count(l.steam_id) AS votes
FROM map_vote_options o LEFT JOIN last l USING (vote_id, option_index)
GROUP BY o.vote_id, o.option_index, o.map_name, o.game_mode;

CREATE OR REPLACE VIEW v_map_votes AS
SELECT v.vote_id, v.map_run_id, m.map_name, m.game_mode, v.started_at, v.ended_at, v.result, v.winner_option,
       w.map_name AS winner_map, w.game_mode AS winner_mode,
       (SELECT count(DISTINCT s.steam_id) FROM sessions s
        WHERE s.connected_at >= m.booted_at AND s.connected_at <= v.started_at
          AND (s.disconnected_at IS NULL OR s.disconnected_at > v.started_at)) AS humans_present,
       (SELECT count(DISTINCT b.steam_id) FROM map_vote_ballots b WHERE b.vote_id = v.vote_id) AS voters
FROM map_votes v
JOIN map_runs m USING (map_run_id)
LEFT JOIN map_vote_options w ON w.vote_id = v.vote_id AND w.option_index = v.winner_option;

-- Who stayed across each map change: everyone connected when a map run ended, and everyone who
-- joined within n_minutes of the next run starting. A session counts only from the server boot it
-- started in (a session left open by a crash is not 'connected' after the restart). 'stayed' = connected at the end and still (or
-- again) connected n_minutes into the next run; 'left' = connected at the end but not then;
-- 'joined' = not connected at the end, connected n_minutes in.
CREATE OR REPLACE FUNCTION stats_map_change_retention(n_minutes INTEGER)
RETURNS TABLE (map_run_id BIGINT, next_map_run_id BIGINT, steam_id BIGINT, status TEXT)
LANGUAGE sql STABLE AS $$
    WITH runs AS (
        SELECT r.map_run_id, r.started_at, r.booted_at, lead(r.booted_at) OVER w AS next_booted_at,
               COALESCE(r.game_over_at, lead(r.started_at) OVER w) AS ended_at,
               lead(r.map_run_id) OVER w AS next_map_run_id,
               lead(r.started_at) OVER w AS next_started_at
        FROM map_runs r WINDOW w AS (ORDER BY r.started_at)
    ),
    at_end AS (
        SELECT DISTINCT r.map_run_id, s.steam_id FROM runs r JOIN sessions s
          ON s.connected_at >= r.booted_at AND s.connected_at <= r.ended_at
         AND (s.disconnected_at IS NULL OR s.disconnected_at > r.ended_at)
        WHERE r.next_map_run_id IS NOT NULL
    ),
    later AS (
        SELECT DISTINCT r.map_run_id, s.steam_id FROM runs r JOIN sessions s
          ON s.connected_at >= r.next_booted_at AND s.connected_at <= r.next_started_at + make_interval(mins => n_minutes)
         AND (s.disconnected_at IS NULL OR s.disconnected_at > r.next_started_at + make_interval(mins => n_minutes))
        WHERE r.next_map_run_id IS NOT NULL
    )
    SELECT r.map_run_id, r.next_map_run_id, COALESCE(e.steam_id, l.steam_id),
           CASE WHEN e.steam_id IS NOT NULL AND l.steam_id IS NOT NULL THEN 'stayed'
                WHEN e.steam_id IS NOT NULL THEN 'left' ELSE 'joined' END
    FROM runs r
    JOIN (at_end e FULL JOIN later l ON l.map_run_id = e.map_run_id AND l.steam_id = e.steam_id)
      ON r.map_run_id = COALESCE(e.map_run_id, l.map_run_id)
    WHERE r.next_map_run_id IS NOT NULL
      AND r.next_started_at + make_interval(mins => n_minutes) <= now()
$$;

-- Per map, by people present: how often it is offered and chosen in votes, and how many players stay
-- on after it. Only votes someone voted in count as offers (a no_votes vote is shown again). Buckets of people present: 1-8, 9-16, 17-24, 25+ ('all' = every vote).
CREATE OR REPLACE VIEW v_map_preference AS
WITH offered AS (
    SELECT t.map_name, v.humans_present, t.votes,
           sum(t.votes) OVER (PARTITION BY t.vote_id) AS vote_total,
           (v.result = 'map' AND v.winner_option = t.option_index) AS chosen
    FROM v_map_vote_tallies t JOIN v_map_votes v USING (vote_id)
    WHERE t.map_name IS NOT NULL AND v.result IN ('map', 'same_map')
),
offered_b AS (
    SELECT o.*, b.players FROM offered o
    CROSS JOIN LATERAL (VALUES ('all'),
        (CASE WHEN o.humans_present <= 8 THEN '1-8' WHEN o.humans_present <= 16 THEN '9-16'
              WHEN o.humans_present <= 24 THEN '17-24' ELSE '25+' END)) b(players)
),
ret_runs AS (
    SELECT m.map_name, x.map_run_id,
           count(*) FILTER (WHERE x.status = 'stayed') AS stayed,
           count(*) FILTER (WHERE x.status <> 'joined') AS at_end
    FROM stats_map_change_retention(3) x JOIN map_runs m USING (map_run_id)
    GROUP BY 1, 2
),
ret_b AS (
    SELECT r.*, b.players FROM ret_runs r
    CROSS JOIN LATERAL (VALUES ('all'),
        (CASE WHEN r.at_end <= 8 THEN '1-8' WHEN r.at_end <= 16 THEN '9-16'
              WHEN r.at_end <= 24 THEN '17-24' ELSE '25+' END)) b(players)
    WHERE r.at_end > 0
),
v AS (
    SELECT map_name, players, count(*) AS times_offered, count(*) FILTER (WHERE chosen) AS times_chosen,
           sum(votes) AS votes, sum(vote_total) AS votes_cast
    FROM offered_b GROUP BY 1, 2
),
r AS (
    SELECT map_name, players, sum(stayed) AS stayed, sum(at_end) AS at_end FROM ret_b GROUP BY 1, 2
)
SELECT COALESCE(v.map_name, r.map_name) AS map_name, COALESCE(v.players, r.players) AS players,
       COALESCE(v.times_offered, 0) AS times_offered, COALESCE(v.times_chosen, 0) AS times_chosen,
       COALESCE(v.votes, 0) AS votes, COALESCE(v.votes_cast, 0) AS votes_cast,
       COALESCE(r.stayed, 0) AS stayed, COALESCE(r.at_end, 0) AS at_end
FROM v FULL JOIN r USING (map_name, players);

-- The nav area under each stuck bot: the area of the run's nav mesh that contains the position, the
-- closest in height. NULL when the run has no nav recorded or the spot is off the mesh.
CREATE OR REPLACE VIEW v_bot_stuck_spells AS
SELECT s.*, m.map_run_id, m.map_name, m.map_version_id,
       (SELECT a.area_id FROM map_nav_areas a
        WHERE a.map_version_id = m.map_version_id
          AND s.x BETWEEN a.nw_x AND a.se_x AND s.y BETWEEN a.nw_y AND a.se_y
        ORDER BY abs(s.z - (a.nw_z + a.se_z + a.ne_z + a.sw_z) / 4) LIMIT 1) AS nav_area_id
FROM bot_stuck_spells s JOIN rounds r USING (round_id) JOIN map_runs m USING (map_run_id);

-- Each captured or destroyed objective: its first capture start, the interruptions before it fell,
-- and the attackers alive when it did.
CREATE OR REPLACE VIEW v_objective_times AS
SELECT e.round_id, r.map_run_id, m.map_name, m.game_mode, e.control_point, e.kind, e.at AS completed_at,
       (SELECT min(p.at) FROM capture_progress p
        WHERE p.round_id = e.round_id AND p.control_point = e.control_point AND p.kind = 'start' AND p.at <= e.at) AS first_capture_start,
       (SELECT count(*) FROM capture_progress p
        WHERE p.round_id = e.round_id AND p.control_point = e.control_point AND p.kind = 'interrupted' AND p.at <= e.at) AS interruptions,
       e.attackers_alive
FROM objective_events e JOIN rounds r USING (round_id) JOIN map_runs m USING (map_run_id)
WHERE e.kind IN ('captured', 'cache_destroyed') AND e.control_point IS NOT NULL;

-- Seconds each person spent in the active objective's zone, per round.
CREATE OR REPLACE VIEW v_player_round_objective_time AS
SELECT round_id, steam_id, sum(extract(epoch FROM left_at - entered_at))::real AS objective_seconds
FROM objective_zone_visits WHERE steam_id IS NOT NULL GROUP BY 1, 2;

-- ---------------------------------------------------------------------------------------------
-- insurgency-mapgen's read-only views (plugins/sourcemod/scripting/mapgen-views.md). Each names its columns, so a column
-- added to a table does not change a view. No names, IP addresses or chat.

CREATE OR REPLACE VIEW mapgen_map_runs AS
SELECT map_run_id, started_at, game_over_at, map_name, game_mode, theater, theater_version_id,
       map_version_id, objective_layout_id
FROM map_runs;

CREATE OR REPLACE VIEW mapgen_rounds AS
SELECT round_id, map_run_id, round_number, started_at, live_at, ended_at, winner, end_reason
FROM rounds;

CREATE OR REPLACE VIEW mapgen_sessions AS
SELECT steam_id, connected_at, disconnected_at, disconnect_reason FROM sessions;

CREATE OR REPLACE VIEW mapgen_map_votes AS
SELECT vote_id, map_run_id, started_at, ended_at, result, winner_option, humans_present, voters FROM v_map_votes;

CREATE OR REPLACE VIEW mapgen_map_vote_options AS
SELECT vote_id, option_index, map_name, game_mode, votes FROM v_map_vote_tallies;

CREATE OR REPLACE VIEW mapgen_map_vote_ballots AS
SELECT vote_id, option_index, steam_id, voted_at FROM map_vote_ballots;

CREATE OR REPLACE VIEW mapgen_map_change_retention AS
SELECT map_run_id, next_map_run_id, steam_id, status FROM stats_map_change_retention(3);

CREATE OR REPLACE VIEW mapgen_objective_zone_visits AS
SELECT round_id, control_point, steam_id, bot_name, team, entered_at, left_at FROM objective_zone_visits;

CREATE OR REPLACE VIEW mapgen_capture_progress AS
SELECT round_id, control_point, at, kind, attackers_alive FROM capture_progress;

CREATE OR REPLACE VIEW mapgen_objective_events AS
SELECT objective_event_id, round_id, at, kind, control_point, team, weapon_name, attackers_alive FROM objective_events;

CREATE OR REPLACE VIEW mapgen_counterattacks AS
SELECT round_id, control_point, started_at, ended_at, finale FROM counterattacks;

CREATE OR REPLACE VIEW mapgen_bot_stuck_spells AS
SELECT round_id, bot_name, started_at, ended_at, x, y, z, control_point, nav_area_id FROM v_bot_stuck_spells;

CREATE OR REPLACE VIEW mapgen_bot_spawn_exits AS
SELECT round_id, bot_name, bot_class_id, spawned_at, left_spawn_at, first_engaged_at, first_enemy_seen_at, ended_at
FROM bot_spawn_exits;

CREATE OR REPLACE VIEW mapgen_round_perf AS
SELECT round_id, frames, frame_ms_mean, frame_ms_max, frames_over_tick, max_living_bots FROM round_perf;

CREATE OR REPLACE VIEW mapgen_trace_rounds AS
SELECT round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots, json_key, json_bytes, uploaded_at
FROM trace_rounds;

CREATE OR REPLACE VIEW mapgen_hits AS
SELECT round_id, hit_at, victim_steam_id, victim_bot_name, victim_team, attacker_steam_id, attacker_bot_name, attacker_team,
       victim_x, victim_y, victim_z, attacker_x, attacker_y, attacker_z, weapon_name, inflictor, hitgroup, damage, damagebits
FROM hits;

-- ---------------------------------------------------------------------------------------------
COMMENT ON COLUMN hits.inflictor IS 'Entity class that dealt the damage when it was not the attacker: a grenade or rocket (grenade_m67, rocket_rpg7), or obj_weapon_cache for a cache blast. NULL for gunfire and melee, and for hits before issue #113.';
COMMENT ON COLUMN objective_events.attackers_alive IS 'Attackers alive when the objective fell. NULL before issue #113.';

COMMENT ON TABLE trace_rounds IS 'One row per round recorded by gg2_trace: the round''s trace file in object storage (insurgency-mapgen docs/dev/human-trace.md). Inserted at the round''s end; json_key is set once the file is uploaded. The bucket is private.';
COMMENT ON COLUMN trace_rounds.round_id IS 'rounds: the round the trace recorded.';
COMMENT ON COLUMN trace_rounds.trace_round IS 'The trace''s own random round id (32 hex digits), as in the file.';
COMMENT ON COLUMN trace_rounds.trace_session IS 'The trace''s random id of the map run (32 hex digits), the same for every round of one run.';
COMMENT ON COLUMN trace_rounds.format_version IS 'Trace format version (2).';
COMMENT ON COLUMN trace_rounds.rate_hz IS 'Samples per second for people.';
COMMENT ON COLUMN trace_rounds.bot_rate_hz IS 'Samples per second for bots; 0 means bots have no samples.';
COMMENT ON COLUMN trace_rounds.humans IS 'People in the trace.';
COMMENT ON COLUMN trace_rounds.bots IS 'Bots in the trace.';
COMMENT ON COLUMN trace_rounds.json_key IS 'Object key of the gzip JSON trace. NULL until uploaded.';
COMMENT ON COLUMN trace_rounds.json_bytes IS 'Size of the uploaded file in bytes. NULL until uploaded.';
COMMENT ON COLUMN trace_rounds.uploaded_at IS 'When the file was uploaded. NULL until then.';

COMMENT ON TABLE capture_progress IS 'Capture starts and interruptions on each objective. A completed capture is in objective_events.';
COMMENT ON COLUMN capture_progress.round_id IS 'rounds: the round.';
COMMENT ON COLUMN capture_progress.control_point IS 'Objective index, from 0.';
COMMENT ON COLUMN capture_progress.at IS 'When it happened.';
COMMENT ON COLUMN capture_progress.kind IS 'start: attackers began capturing. interrupted: the capture stopped before completing.';
COMMENT ON COLUMN capture_progress.attackers_alive IS 'Attackers alive at that moment.';

COMMENT ON TABLE objective_zone_visits IS 'Each stay of a person or bot in the active objective''s capture zone.';
COMMENT ON COLUMN objective_zone_visits.round_id IS 'rounds: the round.';
COMMENT ON COLUMN objective_zone_visits.control_point IS 'Objective index, from 0.';
COMMENT ON COLUMN objective_zone_visits.steam_id IS 'players: the person. NULL for a bot.';
COMMENT ON COLUMN objective_zone_visits.bot_name IS 'The bot''s name. NULL for a person.';
COMMENT ON COLUMN objective_zone_visits.team IS 'Their team.';
COMMENT ON COLUMN objective_zone_visits.entered_at IS 'When they entered the zone.';
COMMENT ON COLUMN objective_zone_visits.left_at IS 'When they left it: walked out, died, the objective changed, or the round ended.';

COMMENT ON TABLE bot_stuck_spells IS 'A living bot that moved less than 32 units for 15 seconds or more of live play (gg2_stats2_stuck_distance, gg2_stats2_stuck_seconds). One row per spell. v_bot_stuck_spells adds the nav area.';
COMMENT ON COLUMN bot_stuck_spells.round_id IS 'rounds: the round.';
COMMENT ON COLUMN bot_stuck_spells.bot_name IS 'The bot''s name.';
COMMENT ON COLUMN bot_stuck_spells.started_at IS 'When it stopped moving.';
COMMENT ON COLUMN bot_stuck_spells.ended_at IS 'When it moved again, died, or the round ended.';
COMMENT ON COLUMN bot_stuck_spells.x IS 'Where it stood (world units).';
COMMENT ON COLUMN bot_stuck_spells.y IS 'Where it stood (world units).';
COMMENT ON COLUMN bot_stuck_spells.z IS 'Where it stood (world units).';
COMMENT ON COLUMN bot_stuck_spells.control_point IS 'The active objective then, from 0. NULL when none.';

COMMENT ON TABLE bot_spawn_exits IS 'Each defender bot life: when it spawned, left its spawn zone, first fought, and first had an enemy in sight. Shows defenders that stand in spawn.';
COMMENT ON COLUMN bot_spawn_exits.round_id IS 'rounds: the round.';
COMMENT ON COLUMN bot_spawn_exits.bot_name IS 'The bot''s name.';
COMMENT ON COLUMN bot_spawn_exits.bot_class_id IS 'bot_classes: its class.';
COMMENT ON COLUMN bot_spawn_exits.spawned_at IS 'When it spawned.';
COMMENT ON COLUMN bot_spawn_exits.left_spawn_at IS 'When it first left the spawn zone. NULL if it never did.';
COMMENT ON COLUMN bot_spawn_exits.first_engaged_at IS 'Its first shot fired, hit or hit taken. NULL if none.';
COMMENT ON COLUMN bot_spawn_exits.first_enemy_seen_at IS 'First time an enemy was in line of sight while it was in spawn (checked once a second). NULL if never or not checked.';
COMMENT ON COLUMN bot_spawn_exits.ended_at IS 'When the life ended: death or round end.';

COMMENT ON TABLE map_votes IS 'Every end-of-map vote. A vote nobody voted in ends no_votes and the game starts another; an admin map change during a vote leaves it cut_short.';
COMMENT ON COLUMN map_votes.vote_id IS 'The vote.';
COMMENT ON COLUMN map_votes.map_run_id IS 'map_runs: the run whose end it decides.';
COMMENT ON COLUMN map_votes.started_at IS 'When the vote opened.';
COMMENT ON COLUMN map_votes.ended_at IS 'When it closed. NULL while open or if cut short.';
COMMENT ON COLUMN map_votes.result IS 'map: an offered map won (winner_option). same_map: this map again. no_votes: nobody voted. cut_short: the map changed before it closed. NULL while open.';
COMMENT ON COLUMN map_votes.winner_option IS 'map_vote_options.option_index of the winning map when result is map.';

COMMENT ON TABLE map_vote_options IS 'What a vote offered, by the index the game uses. Indexes from 0 are maps; a negative index is a special option a ballot chose (such as this map again), with no map.';
COMMENT ON COLUMN map_vote_options.vote_id IS 'map_votes: the vote.';
COMMENT ON COLUMN map_vote_options.option_index IS 'The game''s index of the option.';
COMMENT ON COLUMN map_vote_options.map_name IS 'v2_maps: the map offered. NULL for a special option.';
COMMENT ON COLUMN map_vote_options.game_mode IS 'game_modes: the mode it would be played in. NULL for a special option.';

COMMENT ON TABLE map_vote_ballots IS 'Each vote a person cast. Changing a vote adds a row; the last one counts (v_map_vote_tallies).';
COMMENT ON COLUMN map_vote_ballots.vote_id IS 'map_votes: the vote.';
COMMENT ON COLUMN map_vote_ballots.option_index IS 'map_vote_options: what they chose.';
COMMENT ON COLUMN map_vote_ballots.steam_id IS 'players: who voted.';
COMMENT ON COLUMN map_vote_ballots.voted_at IS 'When.';

COMMENT ON TABLE round_perf IS 'The server''s frame time over each round, and the most bots alive at once.';
COMMENT ON COLUMN round_perf.round_id IS 'rounds: the round.';
COMMENT ON COLUMN round_perf.frames IS 'Server frames measured.';
COMMENT ON COLUMN round_perf.frame_ms_mean IS 'Mean time between server frames, milliseconds.';
COMMENT ON COLUMN round_perf.frame_ms_max IS 'Longest time between two server frames, milliseconds.';
COMMENT ON COLUMN round_perf.frames_over_tick IS 'Frames more than 1.5 tick intervals after the previous one (the server fell behind).';
COMMENT ON COLUMN round_perf.max_living_bots IS 'Most bots alive at once.';

COMMENT ON TABLE player_feedback IS 'Text players sent with !fb, with where they stood and looked.';
COMMENT ON COLUMN player_feedback.steam_id IS 'players: who sent it.';
COMMENT ON COLUMN player_feedback.at IS 'When.';
COMMENT ON COLUMN player_feedback.round_id IS 'rounds: the round then. NULL between rounds.';
COMMENT ON COLUMN player_feedback.x IS 'Their position (world units). NULL if dead or spectating.';
COMMENT ON COLUMN player_feedback.y IS 'Their position (world units). NULL if dead or spectating.';
COMMENT ON COLUMN player_feedback.z IS 'Their position (world units). NULL if dead or spectating.';
COMMENT ON COLUMN player_feedback.yaw IS 'View yaw in degrees. NULL if dead or spectating.';
COMMENT ON COLUMN player_feedback.pitch IS 'View pitch in degrees. NULL if dead or spectating.';
COMMENT ON COLUMN player_feedback.body IS 'The text, up to 256 characters.';

COMMENT ON VIEW v_map_vote_tallies IS 'Votes for each option of each vote, counting each voter''s last ballot.';
COMMENT ON COLUMN v_map_vote_tallies.vote_id IS 'map_votes: the vote.';
COMMENT ON COLUMN v_map_vote_tallies.option_index IS 'The option.';
COMMENT ON COLUMN v_map_vote_tallies.map_name IS 'The map offered. NULL for a special option.';
COMMENT ON COLUMN v_map_vote_tallies.game_mode IS 'Its mode. NULL for a special option.';
COMMENT ON COLUMN v_map_vote_tallies.votes IS 'Voters whose last ballot chose it.';

COMMENT ON VIEW v_map_votes IS 'Each map vote with its map, winner, people connected when it opened, and voters.';
COMMENT ON COLUMN v_map_votes.vote_id IS 'map_votes: the vote.';
COMMENT ON COLUMN v_map_votes.map_run_id IS 'map_runs: the run whose end it decides.';
COMMENT ON COLUMN v_map_votes.map_name IS 'The map being left.';
COMMENT ON COLUMN v_map_votes.game_mode IS 'Its mode.';
COMMENT ON COLUMN v_map_votes.started_at IS 'When the vote opened.';
COMMENT ON COLUMN v_map_votes.ended_at IS 'When it closed.';
COMMENT ON COLUMN v_map_votes.result IS 'map, same_map, no_votes or cut_short.';
COMMENT ON COLUMN v_map_votes.winner_option IS 'Winning option index when result is map.';
COMMENT ON COLUMN v_map_votes.winner_map IS 'The winning map.';
COMMENT ON COLUMN v_map_votes.winner_mode IS 'Its mode.';
COMMENT ON COLUMN v_map_votes.humans_present IS 'People connected when the vote opened (sessions since the server''s last boot).';
COMMENT ON COLUMN v_map_votes.voters IS 'People who voted.';

COMMENT ON FUNCTION stats_map_change_retention(INTEGER) IS 'Who stayed across each map change: everyone connected when a run ended (stayed or left, by whether they were connected n_minutes into the next run) and everyone who joined by then (joined). Only changes at least n_minutes old.';

COMMENT ON VIEW v_map_preference IS 'Per map and number of people present (all, 1-8, 9-16, 17-24, 25+): how often it was offered and chosen in votes, its votes, and how many players stayed into the next map (3 minutes in). Vote share = votes / votes_cast; retention = stayed / at_end.';
COMMENT ON COLUMN v_map_preference.map_name IS 'The map.';
COMMENT ON COLUMN v_map_preference.players IS 'People present: all, 1-8, 9-16, 17-24 or 25+ (connected when the vote opened; for retention, connected when the map ended).';
COMMENT ON COLUMN v_map_preference.times_offered IS 'Decided votes that offered it (votes nobody voted in are not counted).';
COMMENT ON COLUMN v_map_preference.times_chosen IS 'Votes it won.';
COMMENT ON COLUMN v_map_preference.votes IS 'Votes it received.';
COMMENT ON COLUMN v_map_preference.votes_cast IS 'All votes cast in the votes that offered it.';
COMMENT ON COLUMN v_map_preference.stayed IS 'Players connected when it ended who were still there 3 minutes into the next map.';
COMMENT ON COLUMN v_map_preference.at_end IS 'Players connected when it ended.';

COMMENT ON VIEW v_bot_stuck_spells IS 'bot_stuck_spells with the map run and the nav area the bot stood on.';
COMMENT ON COLUMN v_bot_stuck_spells.round_id IS 'rounds: the round.';
COMMENT ON COLUMN v_bot_stuck_spells.bot_name IS 'The bot''s name.';
COMMENT ON COLUMN v_bot_stuck_spells.started_at IS 'When it stopped moving.';
COMMENT ON COLUMN v_bot_stuck_spells.ended_at IS 'When the spell ended.';
COMMENT ON COLUMN v_bot_stuck_spells.x IS 'Position (world units).';
COMMENT ON COLUMN v_bot_stuck_spells.y IS 'Position (world units).';
COMMENT ON COLUMN v_bot_stuck_spells.z IS 'Position (world units).';
COMMENT ON COLUMN v_bot_stuck_spells.control_point IS 'The active objective then.';
COMMENT ON COLUMN v_bot_stuck_spells.map_run_id IS 'map_runs: the run.';
COMMENT ON COLUMN v_bot_stuck_spells.map_name IS 'The map.';
COMMENT ON COLUMN v_bot_stuck_spells.map_version_id IS 'map_versions: the nav mesh the run used.';
COMMENT ON COLUMN v_bot_stuck_spells.nav_area_id IS 'map_nav_areas.area_id under the bot, closest in height. NULL when off the mesh or no nav was recorded.';

COMMENT ON VIEW v_objective_times IS 'Each objective captured or destroyed: when its first capture started, how many times capturing was interrupted, and attackers alive when it fell.';
COMMENT ON COLUMN v_objective_times.round_id IS 'rounds: the round.';
COMMENT ON COLUMN v_objective_times.map_run_id IS 'map_runs: the run.';
COMMENT ON COLUMN v_objective_times.map_name IS 'The map.';
COMMENT ON COLUMN v_objective_times.game_mode IS 'The mode.';
COMMENT ON COLUMN v_objective_times.control_point IS 'Objective index, from 0.';
COMMENT ON COLUMN v_objective_times.kind IS 'captured or cache_destroyed.';
COMMENT ON COLUMN v_objective_times.completed_at IS 'When it fell.';
COMMENT ON COLUMN v_objective_times.first_capture_start IS 'First capture start on it in the round. NULL for caches and before issue #113.';
COMMENT ON COLUMN v_objective_times.interruptions IS 'Capture attempts interrupted before it fell.';
COMMENT ON COLUMN v_objective_times.attackers_alive IS 'Attackers alive when it fell.';

COMMENT ON VIEW v_player_round_objective_time IS 'Seconds each person spent in the active objective''s zone in each round.';
COMMENT ON COLUMN v_player_round_objective_time.round_id IS 'rounds: the round.';
COMMENT ON COLUMN v_player_round_objective_time.steam_id IS 'players: the person.';
COMMENT ON COLUMN v_player_round_objective_time.objective_seconds IS 'Seconds in the zone.';

COMMENT ON VIEW mapgen_map_runs IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): map runs.';
COMMENT ON VIEW mapgen_rounds IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): rounds.';
COMMENT ON VIEW mapgen_sessions IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): connections, without names or addresses.';
COMMENT ON VIEW mapgen_map_votes IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): map votes.';
COMMENT ON VIEW mapgen_map_vote_options IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): vote options with tallies.';
COMMENT ON VIEW mapgen_map_vote_ballots IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): ballots.';
COMMENT ON VIEW mapgen_map_change_retention IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): who stayed across map changes, 3 minutes in.';
COMMENT ON VIEW mapgen_objective_zone_visits IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): objective zone visits.';
COMMENT ON VIEW mapgen_capture_progress IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): capture starts and interruptions.';
COMMENT ON VIEW mapgen_objective_events IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): objectives captured, neutralized and destroyed.';
COMMENT ON VIEW mapgen_counterattacks IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): counterattacks.';
COMMENT ON VIEW mapgen_bot_stuck_spells IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): stuck bots with nav areas.';
COMMENT ON VIEW mapgen_bot_spawn_exits IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): defender bot lives.';
COMMENT ON VIEW mapgen_round_perf IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): server frame time per round.';
COMMENT ON VIEW mapgen_trace_rounds IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): trace files per round.';
COMMENT ON VIEW mapgen_hits IS 'insurgency-mapgen contract (plugins/sourcemod/scripting/mapgen-views.md): hits with positions and the inflictor.';

-- Each mapgen_* column has the same name as a column of its source, so it takes that column's comment.
DO $$
DECLARE
    pairs text[][] := ARRAY[
        ['mapgen_map_runs', 'map_runs'], ['mapgen_rounds', 'rounds'], ['mapgen_sessions', 'sessions'],
        ['mapgen_map_votes', 'v_map_votes'], ['mapgen_map_vote_options', 'v_map_vote_tallies'],
        ['mapgen_map_vote_ballots', 'map_vote_ballots'], ['mapgen_objective_zone_visits', 'objective_zone_visits'],
        ['mapgen_capture_progress', 'capture_progress'], ['mapgen_objective_events', 'objective_events'],
        ['mapgen_counterattacks', 'counterattacks'], ['mapgen_bot_stuck_spells', 'v_bot_stuck_spells'],
        ['mapgen_bot_spawn_exits', 'bot_spawn_exits'], ['mapgen_round_perf', 'round_perf'],
        ['mapgen_trace_rounds', 'trace_rounds'], ['mapgen_hits', 'hits']];
    p text[];
    r record;
BEGIN
    FOREACH p SLICE 1 IN ARRAY pairs LOOP
        FOR r IN SELECT a.attname, col_description(s.attrelid, s.attnum) AS d
                 FROM pg_attribute a
                 JOIN pg_attribute s ON s.attrelid = format('%I.%I', current_schema(), p[2])::regclass
                                    AND s.attname = a.attname AND NOT s.attisdropped
                 WHERE a.attrelid = format('%I.%I', current_schema(), p[1])::regclass AND a.attnum > 0 AND NOT a.attisdropped LOOP
            EXECUTE format('COMMENT ON COLUMN %I.%I.%I IS %L', current_schema(), p[1], r.attname, r.d);
        END LOOP;
    END LOOP;
END $$;
COMMENT ON COLUMN mapgen_map_change_retention.map_run_id IS 'map_runs: the run that ended.';
COMMENT ON COLUMN mapgen_map_change_retention.next_map_run_id IS 'map_runs: the run after it.';
COMMENT ON COLUMN mapgen_map_change_retention.steam_id IS 'players: the person.';
COMMENT ON COLUMN mapgen_map_change_retention.status IS 'stayed: connected at the end and 3 minutes into the next run. left: connected at the end only. joined: connected 3 minutes in only.';
