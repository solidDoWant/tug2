-- Map floor plans and objective layouts (stats_13_maps.sql), written as gg2_stats2 writes them at map
-- load: a nav upload is staging rows then stats_map_nav_finish() in one transaction; a layout is one
-- stats_record_layout() call. Map runs are linked to both at a round's end.
\set ON_ERROR_STOP 1

CREATE TEMP TABLE t_fail (msg text);
CREATE FUNCTION pg_temp.check(ok boolean, msg text) RETURNS void LANGUAGE sql AS
    $$ INSERT INTO t_fail SELECT msg WHERE NOT COALESCE(ok, false) $$;

-- One upload: the areas (id, x0, y0, x1, y1, z) as staging rows, then the finish call.
CREATE FUNCTION pg_temp.upload(map text, nav_size bigint, areas int[][], bsp bigint DEFAULT 1000) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE a int[];
BEGIN
    FOREACH a SLICE 1 IN ARRAY areas LOOP
        INSERT INTO map_nav_upload VALUES (map, nav_size, 1000, array_length(areas, 1), a[1], 0,
                                           a[2], a[3], a[6], a[4], a[5], a[6], a[6] + 1, a[6] - 1)
        ON CONFLICT DO NOTHING;
    END LOOP;
    RETURN stats_map_nav_finish(map, nav_size, 1000, array_length(areas, 1), 16::smallint, 4::smallint, bsp);
END $$;

CREATE TEMP TABLE t_v AS SELECT
    pg_temp.upload('maptest', 5000, ARRAY[[1, 0, 0, 100, 50, 10], [2, 100, 0, 200, 50, 20], [3, -50, -50, 0, 0, 0]]) AS v1;
SELECT pg_temp.check((SELECT v1 FROM t_v) IS NOT NULL, 'nav upload makes a version');
SELECT pg_temp.check((SELECT count(*) FROM map_nav_areas WHERE map_version_id = (SELECT v1 FROM t_v)) = 3, 'one row per area');
SELECT pg_temp.check((SELECT count(*) FROM map_nav_upload) = 0, 'staging emptied');
SELECT pg_temp.check((SELECT (min_x, min_y, max_x, max_y, min_z, max_z) = (-50::real, -50::real, 200::real, 50::real, -1::real, 21::real)
                      FROM map_versions WHERE map_version_id = (SELECT v1 FROM t_v)), 'version bounds cover every corner');
SELECT pg_temp.check((SELECT stats_map_nav_finish('maptest', 5000, 1000, 3, 16::smallint, 4::smallint, 1000)) = (SELECT v1 FROM t_v),
                     'a known nav needs no upload: finishing it again returns its version');

-- The same areas from a rebuilt nav (another size): same version, another file row.
ALTER TABLE t_v ADD COLUMN v2 integer, ADD COLUMN v3 integer;
UPDATE t_v SET v2 = pg_temp.upload('maptest', 5004, ARRAY[[3, -50, -50, 0, 0, 0], [1, 0, 0, 100, 50, 10], [2, 100, 0, 200, 50, 20]]);
SELECT pg_temp.check((SELECT v2 = v1 FROM t_v), 'identical areas share a version whatever the file');
SELECT pg_temp.check((SELECT count(*) FROM map_nav_files WHERE map_name = 'maptest') = 2, 'each nav file is recorded');
SELECT pg_temp.check((SELECT count(*) FROM map_versions WHERE map_name = 'maptest') = 1, 'no duplicate version');

-- Changed areas: a new version.
UPDATE t_v SET v3 = pg_temp.upload('maptest', 6000, ARRAY[[1, 0, 0, 100, 60, 10], [2, 100, 0, 200, 50, 20], [3, -50, -50, 0, 0, 0]]);
SELECT pg_temp.check((SELECT v3 <> v1 FROM t_v), 'changed areas make a new version');

-- An incomplete upload rolls back.
DO $$
BEGIN
    BEGIN
        INSERT INTO map_nav_upload VALUES ('maptest', 7000, 1000, 2, 1, 0, 0, 0, 0, 10, 10, 0, 0, 0);
        PERFORM stats_map_nav_finish('maptest', 7000, 1000, 2, 16::smallint, 4::smallint, NULL);
        INSERT INTO t_fail VALUES ('an upload missing areas must raise');
    EXCEPTION WHEN raise_exception THEN NULL;
    END;
END $$;
SELECT pg_temp.check((SELECT count(*) FROM map_nav_files WHERE nav_size = 7000) = 0, 'an incomplete upload records nothing');

-- A bad corner order is refused.
DO $$
BEGIN
    BEGIN
        PERFORM pg_temp.upload('maptest', 8000, ARRAY[[1, 10, 0, 0, 10, 0]]);
        INSERT INTO t_fail VALUES ('an area with nw_x > se_x must be refused');
    EXCEPTION WHEN check_violation THEN NULL;
    END;
END $$;

-- Map runs, named as gg2_stats2 names them.
CREATE FUNCTION pg_temp.round(minute int, mode text, n int) RETURNS bigint LANGUAGE sql AS $$
    SELECT stats_round_id(timestamptz '2027-02-01 00:00Z', 'maptest', '0.0.0-test',
                          timestamptz '2027-02-01 00:00Z' + make_interval(mins => minute), 'maptest', mode,
                          NULL, 30.0::real, n::smallint,
                          timestamptz '2027-02-01 00:00Z' + make_interval(mins => minute, secs => 10 * n))
$$;

\set layout '{"objectives": [{"cp": 0, "name": "cp1", "kind": "capture", "pos": [100.2, 50.1, 8], "zone": [0, 0, -10, 200, 100, 90]}, {"cp": 1, "name": "cachepoint2", "kind": "cache", "pos": [-40, -40, 0], "zone": null}], "spawn_zones": [{"cp": 0, "team": "security", "box": [300, 300, 0, 400, 400, 100]}, {"cp": 1, "team": "security", "box": [90, 40, 0, 120, 60, 50]}, {"cp": 1, "team": "insurgents", "box": [-60, -60, 0, -20, -20, 50]}, {"cp": 5, "team": "security", "box": [0, 0, 0, 1, 1, 1]}]}'
-- The same, read again with float noise and in another order.
\set layout_noise '{"spawn_zones": [{"cp": 1, "team": "insurgents", "box": [-20, -20, 50, -60.1, -60, 0]}, {"cp": 1, "team": "security", "box": [90, 40, 0, 120, 60, 50]}, {"cp": 0, "team": "security", "box": [300.2, 300, 0, 400, 400, 100]}], "objectives": [{"cp": 1, "name": "cachepoint2", "kind": "cache", "pos": [-40.3, -40, 0]}, {"cp": 0, "name": "cp1", "kind": "capture", "pos": [100, 50, 8], "zone": [200, 100, 90, 0, 0, -10]}]}'
\set layout_other '{"objectives": [{"cp": 0, "name": "cp1", "kind": "capture", "pos": [100, 50, 8], "zone": [0, 0, -10, 200, 100, 90]}], "spawn_zones": [{"cp": 0, "team": "security", "box": [500, 500, 0, 600, 600, 100]}]}'

CREATE TEMP TABLE t_l AS SELECT
    stats_record_layout('maptest', 'checkpoint', :'layout') AS l1,
    stats_record_layout('maptest', 'checkpoint', :'layout_noise') AS l2,
    stats_record_layout('maptest', 'checkpoint', :'layout_other') AS l3,
    stats_record_layout('maptest', 'hunt', :'layout') AS l4,
    stats_record_layout('maptest', 'hunt', '{"objectives": []}') AS l5,
    stats_record_layout('newmap_coop', 'survival', :'layout') AS l6;
SELECT pg_temp.check((SELECT l1 IS NOT NULL FROM t_l), 'a layout is recorded');
SELECT pg_temp.check((SELECT l2 = l1 FROM t_l), 'the same layout read again (noise, order, reversed boxes) is reused');
SELECT pg_temp.check((SELECT l3 <> l1 FROM t_l), 'other spawn zones make another layout');
SELECT pg_temp.check((SELECT l4 <> l1 FROM t_l), 'layouts are per game mode');
SELECT pg_temp.check((SELECT l5 IS NULL FROM t_l), 'no objectives: no layout');
SELECT pg_temp.check((SELECT count(*) FROM layout_objectives WHERE objective_layout_id = (SELECT l1 FROM t_l)) = 2, 'one row per objective');
SELECT pg_temp.check((SELECT count(*) FROM layout_spawn_zones WHERE objective_layout_id = (SELECT l1 FROM t_l)) = 3,
                     'spawn zones of unknown objectives are dropped');
SELECT pg_temp.check((SELECT (zone_min_z, zone_max_z) = (-10::real, 90::real) FROM layout_objectives
                      WHERE objective_layout_id = (SELECT l1 FROM t_l) AND control_point = 0), 'capture zone stored');
SELECT pg_temp.check((SELECT zone_min_x IS NULL FROM layout_objectives
                      WHERE objective_layout_id = (SELECT l1 FROM t_l) AND control_point = 1), 'a cache has no zone');
SELECT pg_temp.check((SELECT l6 IS NOT NULL FROM t_l) AND EXISTS (SELECT 1 FROM v2_maps WHERE map_name = 'newmap_coop')
                     AND EXISTS (SELECT 1 FROM game_modes WHERE game_mode = 'survival'), 'a map and mode never played yet are recorded');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'rounds'::regclass AND attname = 'objective_layout_id' AND NOT attisdropped),
                     'rounds no longer carry a layout');

-- A map run links to its floor plan and layout the way gg2_stats2 does at a round's end.
SELECT pg_temp.round(0, 'checkpoint', 1);
UPDATE map_runs SET objective_layout_id = (SELECT l1 FROM t_l)
WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = pg_temp.round(0, 'checkpoint', 1)) AND objective_layout_id IS NULL;
SELECT pg_temp.check((SELECT objective_layout_id FROM map_runs WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = pg_temp.round(0, 'checkpoint', 1)))
                     = (SELECT l1 FROM t_l), 'map run linked to its layout');
UPDATE map_runs SET map_version_id = f.map_version_id FROM map_nav_files f
WHERE map_runs.map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = pg_temp.round(0, 'checkpoint', 1))
  AND map_runs.map_version_id IS NULL AND f.map_name = 'maptest' AND f.nav_size = 5000 AND f.nav_bsp_size = 1000 AND f.area_count = 3;
SELECT pg_temp.check((SELECT map_version_id FROM map_runs WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = pg_temp.round(0, 'checkpoint', 1)))
                     = (SELECT v1 FROM t_v), 'map run linked to its version');

DO $$
DECLARE f text;
BEGIN
    SELECT string_agg(msg, E'\n') INTO f FROM t_fail;
    IF f IS NOT NULL THEN RAISE EXCEPTION E'maps.sql failed:\n%', f; END IF;
END $$;
