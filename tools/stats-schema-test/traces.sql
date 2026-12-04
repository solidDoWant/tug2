-- Issue #113 (stats_14_traces.sql): map votes and their tallies, retention across map changes, the
-- per-player-count map preference, stuck bots on the nav mesh, objective times, the trace index, and
-- the mapgen_* views. Run by run.sh after maps.sql. All names are fictional; times are on 2026-03-01, a
-- boot of their own, so no other test's sessions count.
\set ON_ERROR_STOP 1

CREATE TEMP TABLE t_fail (msg text);
CREATE FUNCTION pg_temp.check(ok boolean, msg text) RETURNS void LANGUAGE sql AS
    $$ INSERT INTO t_fail SELECT msg WHERE NOT COALESCE(ok, false) $$;
CREATE FUNCTION pg_temp.ts(s integer) RETURNS timestamptz LANGUAGE sql AS $$ SELECT timestamptz '2026-03-01 00:00Z' + make_interval(secs => s) $$;
-- Round 1 of a map run starting at second s (one boot for all of them).
CREATE FUNCTION pg_temp.run(s integer, map text) RETURNS bigint LANGUAGE sql AS $$
    SELECT stats_round_id(timestamptz '2026-03-01 00:00Z', 'feedface', '0.0.0-test', pg_temp.ts(s), map, 'checkpoint',
                          NULL, 2.0, 1::smallint, pg_temp.ts(s + 5)) $$;

-- Three runs an hour apart: alpha_ws, then bravo_ws (chosen in alpha's vote), then charlie_ws.
CREATE TEMP TABLE t_r AS SELECT pg_temp.run(0, 'alpha_ws') AS r1, pg_temp.run(3600, 'bravo_ws') AS r2, pg_temp.run(7200, 'charlie_ws') AS r3;
CREATE TEMP TABLE t_m AS SELECT (SELECT map_run_id FROM rounds WHERE round_id = r1) AS m1,
                                (SELECT map_run_id FROM rounds WHERE round_id = r2) AS m2,
                                (SELECT map_run_id FROM rounds WHERE round_id = r3) AS m3 FROM t_r;
UPDATE map_runs SET game_over_at = pg_temp.ts(3500) WHERE map_run_id = (SELECT m1 FROM t_m);
UPDATE map_runs SET game_over_at = pg_temp.ts(7100) WHERE map_run_id = (SELECT m2 FROM t_m);

-- Players 1..10. 1-4 stay across alpha -> bravo; 5-6 leave at alpha's end; 7 joins in bravo's first minute.
INSERT INTO players SELECT 76561198100000000 + i FROM generate_series(1, 10) i;
INSERT INTO sessions (steam_id, connected_at, disconnected_at)
SELECT 76561198100000000 + i, pg_temp.ts(10), CASE WHEN i IN (5, 6) THEN pg_temp.ts(3550) END FROM generate_series(1, 6) i;
INSERT INTO sessions (steam_id, connected_at) VALUES (76561198100000007, pg_temp.ts(3650));
-- Player 4 reconnects through the map change (common: the client drops and rejoins).
UPDATE sessions SET disconnected_at = pg_temp.ts(3610) WHERE steam_id = 76561198100000004;
INSERT INTO sessions (steam_id, connected_at) VALUES (76561198100000004, pg_temp.ts(3640));

-- alpha's game-over vote: nobody voted (revote), then a vote bravo wins 3-1, with player 3 changing vote.
INSERT INTO game_modes VALUES ('checkpoint') ON CONFLICT DO NOTHING;
INSERT INTO v2_maps VALUES ('alpha_ws'), ('bravo_ws'), ('charlie_ws'), ('delta_ws') ON CONFLICT DO NOTHING;
INSERT INTO map_votes (map_run_id, started_at, ended_at, result)
SELECT m1, pg_temp.ts(3500), pg_temp.ts(3530), 'no_votes' FROM t_m;
INSERT INTO map_votes (map_run_id, started_at, ended_at, result, winner_option)
SELECT m1, pg_temp.ts(3535), pg_temp.ts(3565), 'map', 1 FROM t_m;
CREATE TEMP TABLE t_v AS SELECT min(vote_id) AS v1, max(vote_id) AS v2 FROM map_votes WHERE map_run_id = (SELECT m1 FROM t_m);
INSERT INTO map_vote_options SELECT v, o, m, 'checkpoint' FROM t_v, (VALUES (0, 'charlie_ws'), (1, 'bravo_ws'), (2, 'delta_ws')) x(o, m), LATERAL (VALUES (v1), (v2)) y(v);
INSERT INTO map_vote_ballots (vote_id, option_index, steam_id, voted_at)
SELECT v2, o, 76561198100000000 + p, pg_temp.ts(t) FROM t_v,
    (VALUES (1, 1, 3540), (2, 1, 3541), (3, 0, 3542), (3, 1, 3550), (5, 2, 3545)) x(p, o, t);

SELECT pg_temp.check((SELECT votes FROM v_map_vote_tallies WHERE vote_id = (SELECT v2 FROM t_v) AND option_index = 1) = 3,
                     'a changed vote counts once, for the last choice');
SELECT pg_temp.check((SELECT votes FROM v_map_vote_tallies WHERE vote_id = (SELECT v2 FROM t_v) AND option_index = 0) = 0,
                     'the abandoned choice loses the vote');
SELECT pg_temp.check((SELECT (humans_present, voters, winner_map) = (6::bigint, 4::bigint, 'bravo_ws')
                      FROM v_map_votes WHERE vote_id = (SELECT v2 FROM t_v)), 'v_map_votes: present, voters, winner');

-- Constraint checks: a map result needs a winner; a special option has no map; ballots need an offered option.
DO $$ BEGIN
    BEGIN
        INSERT INTO map_votes (map_run_id, started_at, ended_at, result) SELECT m2, pg_temp.ts(7100), pg_temp.ts(7130), 'map' FROM t_m;
        RAISE EXCEPTION 'map result without a winner accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        INSERT INTO map_vote_options SELECT v2, -1, 'alpha_ws', 'checkpoint' FROM t_v;
        RAISE EXCEPTION 'special option with a map accepted';
    EXCEPTION WHEN check_violation THEN NULL; END;
    BEGIN
        INSERT INTO map_vote_ballots SELECT v2, 7, 76561198100000001, pg_temp.ts(3560) FROM t_v;
        RAISE EXCEPTION 'ballot for an option not offered accepted';
    EXCEPTION WHEN foreign_key_violation THEN NULL; END;
END $$;
-- A cut-short vote has no end and no result is still allowed while open.
INSERT INTO map_votes (map_run_id, started_at, result) SELECT m2, pg_temp.ts(7100), 'cut_short' FROM t_m;
INSERT INTO map_votes (map_run_id, started_at) SELECT m2, pg_temp.ts(7101) FROM t_m;

-- Retention 3 minutes into bravo: 1, 2, 3 stayed, 4 stayed (rejoined), 5, 6 left, 7 joined.
CREATE TEMP TABLE t_ret AS SELECT * FROM stats_map_change_retention(3) WHERE map_run_id = (SELECT m1 FROM t_m);
SELECT pg_temp.check((SELECT string_agg(status || ':' || (steam_id - 76561198100000000), ',' ORDER BY steam_id) FROM t_ret)
                     = 'stayed:1,stayed:2,stayed:3,stayed:4,left:5,left:6,joined:7', 'retention across the map change');
SELECT pg_temp.check((SELECT next_map_run_id = (SELECT m2 FROM t_m) FROM t_ret LIMIT 1), 'retention names the next run');

-- Preference: bravo offered once with 6 present (bucket 1-8), chosen, 3 of 4 votes.
SELECT pg_temp.check((SELECT (times_offered, times_chosen, votes, votes_cast) = (1::bigint, 1::bigint, 3::numeric, 4::numeric)
                      FROM v_map_preference WHERE map_name = 'bravo_ws' AND players = '1-8'), 'bravo preference 1-8');
SELECT pg_temp.check((SELECT count(*) FROM v_map_preference WHERE map_name = 'bravo_ws' AND players = '9-16') = 0, 'no 9-16 row');
SELECT pg_temp.check((SELECT (stayed, at_end) = (4::numeric, 6::numeric) FROM v_map_preference WHERE map_name = 'alpha_ws' AND players = 'all'),
                     'alpha retention: 4 of 6 stayed');
SELECT pg_temp.check((SELECT times_offered FROM v_map_preference WHERE map_name = 'charlie_ws' AND players = 'all') = 1,
                     'the no-votes revote is not counted as an offer');

-- Objectives: a capture start, an interruption, another start, then the capture.
UPDATE objective_events SET attackers_alive = attackers_alive;  -- the column exists
INSERT INTO capture_progress SELECT r2, 0, pg_temp.ts(3700 + t), k::capture_progress_kind, 4 FROM t_r,
    (VALUES (0, 'start'), (10, 'interrupted'), (20, 'start')) x(t, k);
INSERT INTO objective_events (round_id, at, kind, control_point, team, attackers_alive)
SELECT r2, pg_temp.ts(3750), 'captured', 0, 'security', 3 FROM t_r;
SELECT pg_temp.check((SELECT (first_capture_start, interruptions, attackers_alive) = (pg_temp.ts(3700), 1::bigint, 3::smallint)
                      FROM v_objective_times WHERE round_id = (SELECT r2 FROM t_r)), 'objective time, interruptions, attackers alive');

-- Zone time: player 1 twice in the zone (10 s and 5 s); a bot visit is not a person's time.
INSERT INTO objective_zone_visits (round_id, control_point, steam_id, bot_name, team, entered_at, left_at)
SELECT r2, 0, s, b, 'security', pg_temp.ts(a), pg_temp.ts(z) FROM t_r,
    (VALUES (76561198100000001, NULL, 3700, 3710), (76561198100000001, NULL, 3720, 3725), (NULL, 'Rifleman Testo', 3700, 3800)) x(s, b, a, z);
SELECT pg_temp.check((SELECT objective_seconds FROM v_player_round_objective_time
                      WHERE round_id = (SELECT r2 FROM t_r) AND steam_id = 76561198100000001) = 15, 'objective seconds');
DO $$ BEGIN
    INSERT INTO objective_zone_visits SELECT r2, 0, 76561198100000001, 'Rifleman Testo', 'security', pg_temp.ts(1), pg_temp.ts(2) FROM t_r;
    RAISE EXCEPTION 'a visit by both a person and a bot accepted';
EXCEPTION WHEN check_violation THEN NULL; END $$;

-- A stuck bot on bravo's nav mesh: area 2 holds it, area 9 is directly above (another floor).
INSERT INTO map_versions (map_name, content_md5, nav_version, nav_subversion, area_count, min_x, min_y, min_z, max_x, max_y, max_z)
VALUES ('bravo_ws', 'aaaaaaaa-0000-0000-0000-000000000001', 16, 4, 2, 0, 0, 0, 100, 100, 300);
INSERT INTO map_nav_areas SELECT map_version_id, a, 0, 0, 0, z, 100, 100, z, z, z FROM map_versions, (VALUES (2, 0), (9, 256)) x(a, z)
WHERE content_md5 = 'aaaaaaaa-0000-0000-0000-000000000001';
UPDATE map_runs SET map_version_id = (SELECT map_version_id FROM map_versions WHERE content_md5 = 'aaaaaaaa-0000-0000-0000-000000000001')
WHERE map_run_id = (SELECT m2 FROM t_m);
INSERT INTO bot_stuck_spells SELECT r2, 'Rifleman Testo', pg_temp.ts(3800), pg_temp.ts(3830), 50, 50, 10, 0 FROM t_r;
INSERT INTO bot_stuck_spells SELECT r2, 'Rifleman Offmesh', pg_temp.ts(3800), pg_temp.ts(3830), 500, 50, 10, 0 FROM t_r;
SELECT pg_temp.check((SELECT nav_area_id FROM v_bot_stuck_spells WHERE bot_name = 'Rifleman Testo') = 2, 'stuck bot on the nearest floor');
SELECT pg_temp.check((SELECT nav_area_id IS NULL FROM v_bot_stuck_spells WHERE bot_name = 'Rifleman Offmesh'), 'off the mesh: no area');

-- The trace index: inserted at round end, then the upload fills all three upload columns at once.
INSERT INTO trace_rounds (round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots)
SELECT r2, repeat('ab', 16), repeat('cd', 16), 2, 32, 4, 7, 20 FROM t_r;
DO $$ BEGIN
    UPDATE trace_rounds SET json_key = 'v2/2026/03/01/x.trace.json.gz' WHERE round_id = (SELECT r2 FROM t_r);
    RAISE EXCEPTION 'a half-recorded upload accepted';
EXCEPTION WHEN check_violation THEN NULL; END $$;
UPDATE trace_rounds SET json_key = 'v2/2026/03/01/' || trace_round || '.trace.json.gz', json_bytes = 6000000, uploaded_at = pg_temp.ts(4000)
WHERE round_id = (SELECT r2 FROM t_r);
DO $$ BEGIN
    INSERT INTO trace_rounds (round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots)
    SELECT r3, 'NOT-HEX', repeat('cd', 16), 2, 32, 4, 1, 1 FROM t_r;
    RAISE EXCEPTION 'a malformed trace id accepted';
EXCEPTION WHEN check_violation THEN NULL; END $$;

-- Frame time and feedback.
INSERT INTO round_perf SELECT r2, 1000, 15.6, 80, 12, 40 FROM t_r;
INSERT INTO player_feedback (steam_id, at, round_id, x, y, z, yaw, pitch, body)
SELECT 76561198100000001, pg_temp.ts(3900), r2, 1, 2, 3, 90, 0, 'stuck behind the crates at B' FROM t_r;

-- The mapgen_* views: every one reads, and mapgen sees the rows above.
DO $$
DECLARE v text; n bigint;
BEGIN
    FOR v IN SELECT viewname FROM pg_views WHERE schemaname = current_schema() AND viewname LIKE 'mapgen\_%' LOOP
        EXECUTE format('SELECT count(*) FROM %I', v) INTO n;
    END LOOP;
END $$;
SELECT pg_temp.check((SELECT count(*) FROM pg_views WHERE schemaname = current_schema() AND viewname LIKE 'mapgen\_%') = 16, 'sixteen mapgen views');
SELECT pg_temp.check((SELECT count(*) FROM mapgen_map_change_retention WHERE map_run_id = (SELECT m1 FROM t_m)) = 7, 'mapgen retention');
SELECT pg_temp.check((SELECT json_bytes FROM mapgen_trace_rounds WHERE json_key IS NOT NULL) = 6000000, 'mapgen trace index');
SELECT pg_temp.check((SELECT count(*) FROM information_schema.columns
                      WHERE table_schema = current_schema() AND table_name LIKE 'mapgen\_%'
                        AND column_name ~ '(name$|^ip|address|chat|message|body)' AND column_name NOT IN ('map_name', 'bot_name', 'weapon_name', 'victim_bot_name', 'attacker_bot_name')) = 0,
                     'no names, addresses or chat in the mapgen views');

DO $$
DECLARE failed text := (SELECT string_agg(msg, '; ') FROM t_fail);
BEGIN
    ASSERT failed IS NULL, 'traces: ' || failed;
END $$;
