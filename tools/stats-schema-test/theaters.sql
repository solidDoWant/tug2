-- Theater versions (stats_11_theaters.sql, issue #87). run.sh sets :checkpoint and :survival to the
-- JSON theater_doc.py makes from test's flat theaters, which is what gg2_stats2 sends.
\set ON_ERROR_STOP 1

CREATE TEMP TABLE t_fail (msg text);
CREATE FUNCTION pg_temp.check(ok boolean, msg text) RETURNS void LANGUAGE sql AS
    $$ INSERT INTO t_fail SELECT msg WHERE NOT COALESCE(ok, false) $$;

-- Map runs as gg2_stats2 names them: through stats_round_id, theater recorded in the same transaction,
-- with the JSON appended to stats.theater in pieces first.
CREATE FUNCTION pg_temp.run(minute int, mode text, doc text, file text) RETURNS integer LANGUAGE plpgsql AS $$
DECLARE r bigint; v integer; half int := length(doc) / 2;
BEGIN
    r := stats_round_id(timestamptz '2027-01-01 00:00Z', 'theatertest', '0.0.0-test',
                        timestamptz '2027-01-01 00:00Z' + make_interval(mins => minute), 'ministry', mode,
                        'theater_tug_nvg_default', 30.0::real, 1::smallint,
                        timestamptz '2027-01-01 00:00Z' + make_interval(mins => minute, secs => 40));
    IF doc IS NOT NULL THEN
        PERFORM set_config('stats.theater', COALESCE(current_setting('stats.theater', true), '') || left(doc, half), true);
        PERFORM set_config('stats.theater', COALESCE(current_setting('stats.theater', true), '') || substr(doc, half + 1), true);
    END IF;
    v := stats_record_theater((SELECT map_run_id FROM rounds WHERE round_id = r), file,
                              jsonb_build_object('mp_supply_token_base', '12', 'sm_supply_player_tokens', '100', 'ins_bot_difficulty', '1'));
    RETURN v;
END $$;

CREATE TEMP TABLE t_v AS SELECT pg_temp.run(0, 'checkpoint', :'checkpoint', 'scripts/theaters/cp.theater') AS v1;
ALTER TABLE t_v ADD COLUMN rows1 bigint;
UPDATE t_v SET rows1 = (SELECT count(*) FROM stats_theater_stored(v1));

SELECT pg_temp.check((SELECT v1 FROM t_v) IS NOT NULL, 'checkpoint theater recorded');
SELECT pg_temp.check((SELECT count(*) FROM theater_weapons) = jsonb_array_length(:'checkpoint'::jsonb->'weapons'), 'one row per weapon');
SELECT pg_temp.check((SELECT count(*) FROM theater_upgrades) = jsonb_array_length(:'checkpoint'::jsonb->'weapon_upgrades'), 'one row per upgrade');
SELECT pg_temp.check((SELECT count(*) FROM theater_gear) = jsonb_array_length(:'checkpoint'::jsonb->'player_gear'), 'one row per gear');
SELECT pg_temp.check((SELECT count(*) FROM theater_explosives) = jsonb_array_length(:'checkpoint'::jsonb->'explosives'), 'one row per explosive');
SELECT pg_temp.check((SELECT count(*) FROM theater_classes) = jsonb_array_length(:'checkpoint'::jsonb->'player_templates'), 'one row per class');
SELECT pg_temp.check((SELECT count(*) FROM theater_upgrade_weapons) > 1000, 'upgrade weapon lists recorded');
SELECT pg_temp.check((SELECT count(*) FROM theater_squad_slots) > 10, 'squad slots recorded');
SELECT pg_temp.check((SELECT count(*) FROM theater_class_gear) > 10, 'class gear lists recorded');
-- import resolved: the M4A1 imports its base, which sets the slot.
SELECT pg_temp.check((SELECT weapon_slot = 'primary' AND cost > 0 AND weapon_type = 'ballistic' AND clip_max_rounds > 0
                      FROM theater_weapons WHERE weapon_name = 'weapon_m4a1'), 'weapon_m4a1 resolved through its import');
SELECT pg_temp.check((SELECT explosive_name = 'rocket_rpg7' FROM theater_weapons WHERE weapon_name = 'weapon_rpg7'), 'the RPG fires its rocket');
SELECT pg_temp.check((SELECT security_access FROM theater_weapons WHERE weapon_name = 'weapon_m4a1'), 'team access parsed');
SELECT pg_temp.check((SELECT count(*) FROM theater_gear WHERE security_access AND NOT insurgents_access) > 0, 'security-only gear');
SELECT pg_temp.check((SELECT count(*) FROM theater_upgrades WHERE security_access IS NULL AND insurgents_access IS NULL) > 0, 'upgrades without team_access keep NULL');
SELECT pg_temp.check(EXISTS (SELECT 1 FROM theater_weapon_abilities WHERE weapon_name = 'weapon_m4a1' AND ability = 'ironsight'), 'weapon abilities recorded');
SELECT pg_temp.check(EXISTS (SELECT 1 FROM theater_upgrade_abilities WHERE ability = 'silencer'), 'upgrade abilities recorded');
SELECT pg_temp.check((SELECT count(*) FROM theater_classes WHERE security_access) > 10, 'class teams recorded');
-- List entries spelled differently are stored as defined (the theater has weapon_M107).
SELECT pg_temp.check(EXISTS (SELECT 1 FROM theater_upgrade_weapons WHERE weapon_name = 'weapon_M107'), 'list names canonicalised to the definition');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM theater_upgrade_weapons uw WHERE NOT EXISTS
                     (SELECT 1 FROM theater_weapons w WHERE w.theater_version_id = uw.theater_version_id AND w.weapon_name = uw.weapon_name)),
                     'every listed weapon exists in its version');
SELECT pg_temp.check((SELECT count(*) FROM theater_unresolved_references WHERE list = 'upgrade_weapons') > 0, 'dangling upgrade entries kept');
SELECT pg_temp.check((SELECT condition FROM theater_gear WHERE gear_name = 'ins_nightvision') = '?nightmap', 'conditional gear recorded with its condition');
SELECT pg_temp.check((SELECT condition FROM theater_gear WHERE gear_name = '?nightmap') = '?nightmap', 'the conditional block is an item itself');
SELECT pg_temp.check((SELECT count(*) FROM theater_gear WHERE condition IS NULL) = (SELECT count(*) FROM theater_gear) - 2, 'only conditional items have a condition');
SELECT pg_temp.check((SELECT count(*) FROM items i WHERE i.item_name = 'weapon_m4a1') = 1, 'names added to items');
SELECT pg_temp.check((SELECT count(*) FROM map_run_cvars) = 3, 'cvars recorded');
SELECT pg_temp.check((SELECT theater_file FROM map_runs WHERE theater_version_id IS NOT NULL LIMIT 1) = 'scripts/theaters/cp.theater', 'file recorded');

-- The same contents again: the existing version, nothing added.
SELECT pg_temp.check(pg_temp.run(60, 'checkpoint', :'checkpoint', 'scripts/theaters/cp.theater') = (SELECT v1 FROM t_v), 'unchanged theater reuses its version');
SELECT pg_temp.check((SELECT count(*) FROM theater_versions) = 1, 'no second version');
-- The same run again (a retried flush): its version stands.
SELECT pg_temp.check(pg_temp.run(60, 'checkpoint', :'checkpoint', 'scripts/theaters/cp.theater') = (SELECT v1 FROM t_v), 'retry is a no-op');
-- Different contents: a new version.
SELECT pg_temp.check(pg_temp.run(120, 'survival', :'survival', 'scripts/theaters/sv.theater') <> (SELECT v1 FROM t_v), 'survival is a new version');
SELECT pg_temp.check((SELECT count(*) FROM theater_versions) = 2, 'two versions');
SELECT pg_temp.check((SELECT count(*) FROM stats_theater_stored((SELECT v1 FROM t_v))) = (SELECT rows1 FROM t_v), 'version 1 untouched');
-- Back to the checkpoint contents: reused, not copied.
SELECT pg_temp.check(pg_temp.run(180, 'checkpoint', :'checkpoint', 'scripts/theaters/cp.theater') = (SELECT v1 FROM t_v), 'going back reuses the old version');

-- A theater the schema cannot take (a gear slot the enum does not know) is skipped, not an error.
SELECT pg_temp.check(pg_temp.run(240, 'checkpoint',
    jsonb_set(:'checkpoint'::jsonb, '{player_gear,0,2}', '[["gear_slot", "backpack"]]'::jsonb || (:'checkpoint'::jsonb->'player_gear'->0->2))::text,
    'scripts/theaters/bad.theater') IS NULL, 'bad theater returns no version');
SELECT pg_temp.check((SELECT theater_version_id FROM map_runs ORDER BY started_at DESC LIMIT 1) IS NULL, 'bad theater left unrecorded');
SELECT pg_temp.check((SELECT count(*) FROM map_run_cvars mc JOIN map_runs m USING (map_run_id) WHERE m.theater_version_id IS NULL) = 3,
                     'cvars recorded even when the theater is not');
-- No theater at all (the recorder could not read it): cvars only.
SELECT pg_temp.check(pg_temp.run(300, 'checkpoint', NULL, NULL) IS NULL, 'no theater');

-- Views.
SELECT pg_temp.check((SELECT DISTINCT starting_supply FROM v_map_run_supply WHERE supply_token_base IS NOT NULL) = 100, 'starting supply is the larger cvar');
SELECT pg_temp.check((SELECT theater_version_id FROM v_current_loadout_rules) = (SELECT v1 FROM t_v), 'current rules use the latest recorded run');
SELECT pg_temp.check((SELECT player_team FROM v_current_loadout_rules) = 'security', 'checkpoint players are security');
SELECT pg_temp.check((SELECT count(*) FROM v_class_loadout_items WHERE theater_version_id = (SELECT v1 FROM t_v)
                      AND class_template = 'template_rifleman_security_coop' AND kind = 'weapon') > 5, 'a rifleman can buy weapons');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM v_class_loadout_items l JOIN theater_classes c USING (theater_version_id, class_template)
                     WHERE l.class_restricted AND NOT EXISTS (
                         SELECT 1 FROM theater_class_weapons x WHERE x.theater_version_id = l.theater_version_id AND x.class_template = l.class_template AND x.weapon_name = l.item_name
                         UNION ALL SELECT 1 FROM theater_class_upgrades x WHERE x.theater_version_id = l.theater_version_id AND x.class_template = l.class_template AND x.upgrade_name = l.item_name
                         UNION ALL SELECT 1 FROM theater_class_gear x WHERE x.theater_version_id = l.theater_version_id AND x.class_template = l.class_template AND x.gear_name = l.item_name)),
                     'restricted items only for classes listing them');
SELECT pg_temp.check((SELECT count(*) FROM v_theater_versions) = 2, 'versions view');
SELECT pg_temp.check((SELECT map_runs FROM v_theater_versions WHERE theater_version_id = (SELECT v1 FROM t_v)) = 3, 'version 1 used by three runs');
SELECT pg_temp.check((SELECT count(DISTINCT changed_at) FROM v_theater_item_changes) = 2, 'two switches: to survival and back');
SELECT pg_temp.check((SELECT count(*) FROM v_theater_item_changes) > 0, 'switches list item changes');

-- History through the run: a kill with the RPG's rocket in version 1.
INSERT INTO players VALUES (76561190000000001) ON CONFLICT DO NOTHING;
INSERT INTO weapons VALUES ('rocket_rpg7'), ('m4a1') ON CONFLICT DO NOTHING;
INSERT INTO kills (round_id, killed_at, attacker_steam_id, victim_bot_name, weapon_name, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill)
SELECT r.round_id, r.started_at, 76561190000000001, 'Bot', w, false, false, false, false, false, false, 0, 0
FROM rounds r JOIN map_runs m USING (map_run_id), unnest(ARRAY['rocket_rpg7', 'm4a1']) w
WHERE m.started_at = timestamptz '2027-01-01 00:00Z';
SELECT pg_temp.check((SELECT theater_weapon FROM v_kill_weapons WHERE weapon_name = 'rocket_rpg7' AND theater_version_id IS NOT NULL) IS NOT NULL, 'explosive kill finds its weapon');
SELECT pg_temp.check((SELECT weapon_class FROM v_kill_weapons WHERE weapon_name = 'm4a1' AND theater_version_id IS NOT NULL) IS NOT NULL, 'kill finds its weapon class');

-- Each weapon's class as of the version used last (stats_16_weapon_classes.sql): the runs end on
-- version 1, so it agrees with the kills in version 1, the rocket's being its launcher's.
SELECT pg_temp.check((SELECT weapon_class FROM v_weapon_classes WHERE weapon_name = 'm4a1')
                     = (SELECT weapon_class FROM v_kill_weapons WHERE weapon_name = 'm4a1' AND theater_version_id IS NOT NULL), 'weapon class from the latest version');
SELECT pg_temp.check((SELECT weapon_class FROM v_weapon_classes WHERE weapon_name = 'rocket_rpg7')
                     = (SELECT weapon_class FROM v_kill_weapons WHERE weapon_name = 'rocket_rpg7' AND theater_version_id IS NOT NULL), 'projectile classed by its launcher');
SELECT pg_temp.check((SELECT theater_version_id FROM v_weapon_classes WHERE weapon_name = 'm4a1') = (SELECT v1 FROM t_v), 'class from the version used last');
SELECT pg_temp.check(NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = current_schema()
                                 AND table_name = 'weapons' AND column_name = 'weapon_type'), 'weapons.weapon_type dropped');

DO $$ DECLARE f text; BEGIN
    FOR f IN SELECT msg FROM t_fail LOOP RAISE WARNING 'FAIL: %', f; END LOOP;
    IF EXISTS (SELECT 1 FROM t_fail) THEN RAISE EXCEPTION '% theater check(s) failed', (SELECT count(*) FROM t_fail); END IF;
END $$;

