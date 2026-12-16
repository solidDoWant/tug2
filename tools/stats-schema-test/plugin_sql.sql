-- One flush as gg2_stats2 builds it (statement shapes copied from gg2_stats2.sp), twice: once for a
-- round's first flush and once again with more data, to exercise the additive upserts and the
-- round key finding an existing round. Run by run.sh after test.sql, inside one transaction per flush
-- (the plugin's Transaction). All names are fictional.
\set ON_ERROR_STOP on
\set key 'stats_round_id(to_timestamp(1764086400), ''deadbeef-dirty'', ''test-0.0.2'', to_timestamp(1764086400+3600.250), ''sinjar'', ''checkpoint'', NULL, 4.125, 1::smallint, to_timestamp(1764086400+3610.500))'

BEGIN;
INSERT INTO players (steam_id) VALUES (76561198000000011),(76561198000000012) ON CONFLICT DO NOTHING;
INSERT INTO weapons (weapon_name) VALUES ('m4a1'),('rocket_rpg7') ON CONFLICT DO NOTHING;
INSERT INTO bot_classes (class_template) SELECT n FROM (VALUES ('template_rifleman_insurgent_coop')) v(n) WHERE NOT EXISTS (SELECT 1 FROM bot_classes b WHERE b.class_template = v.n) ON CONFLICT DO NOTHING;
INSERT INTO items (item_name) SELECT n FROM (VALUES ('kevlar_heavy'),('weapon_m4a1'),('optic_aimpoint'),('grip_vertical'),('weapon_m9')) v(n) WHERE NOT EXISTS (SELECT 1 FROM items i WHERE i.item_name = v.n) ON CONFLICT DO NOTHING;
INSERT INTO sessions (steam_id, connected_at) VALUES (76561198000000011, to_timestamp(1764086400+3500.000)) ON CONFLICT DO NOTHING;
INSERT INTO name_changes (steam_id, connected_at, changed_at, name) VALUES (76561198000000011, to_timestamp(1764086400+3500.000), to_timestamp(1764086400+3500.000), 'Charlie O''Test') ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, assister_steam_id, assister_bot_name, weapon_name, hitgroup, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill, attacker_stance, attacker_aim, damage, victim_yaw) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3620.125),NULL,'Rifleman O''Neil','insurgents',(SELECT bot_class_id FROM bot_classes WHERE class_template = 'template_rifleman_insurgent_coop'),100.5,-20.0,8.0,76561198000000011,NULL,'security',NULL,120.000000,-30.000000,8.000000,76561198000000012,NULL,'m4a1','head',true,false,false,false,true,false,2,0,'crouched','sights',80,-90.5),((SELECT id FROM r),to_timestamp(1764086400+3630.000),76561198000000012,NULL,'security',NULL,1.0,2.0,3.0,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,false,false,false,false,false,false,32,0,NULL,NULL,25,-90.5);
WITH r AS (SELECT :key AS id) INSERT INTO hits (round_id, hit_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, weapon_name, hitgroup, damage, health_after, damagebits, attacker_stance, attacker_aim, victim_yaw) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3619.500),NULL,'Rifleman O''Neil','insurgents',(SELECT bot_class_id FROM bot_classes WHERE class_template = 'template_rifleman_insurgent_coop'),100.500000,-20.000000,8.000000,76561198000000011,NULL,'security',NULL,120.000000,-30.000000,8.000000,'m4a1','chest',20,80,2,'crouched','sights',12.0),((SELECT id FROM r),to_timestamp(1764086400+3621.000),76561198000000011,NULL,'security',NULL,120.000000,-30.000000,8.000000,NULL,'Rifleman O''Neil','insurgents',(SELECT bot_class_id FROM bot_classes WHERE class_template = 'template_rifleman_insurgent_coop'),100.500000,-20.000000,8.000000,'m4a1','stomach',25,75,2,NULL,NULL,12.0);
WITH r AS (SELECT :key AS id) INSERT INTO player_spans (round_id, steam_id, started_at, ended_at, team, squad, squad_slot, class_template) VALUES ((SELECT id FROM r),76561198000000011,to_timestamp(1764086400+3610.500),to_timestamp(1764086400+3640.000),'security',0,1,'template_medic_security_coop') ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO fire_support_calls (round_id, called_at, steam_id, support_type, target_x, target_y, target_z, failure_reason, refunded_at) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3625.000),76561198000000011,'m18_arty',10.000000,20.000000,30.000000,NULL,NULL),((SELECT id FROM r),to_timestamp(1764086400+3626.000),76561198000000011,'m18_arty',NULL,NULL,NULL,'player_cooldown',NULL);
WITH r AS (SELECT :key AS id) INSERT INTO survival_levels (round_id, level, reached_at) VALUES ((SELECT id FROM r),2,to_timestamp(1764086400+3627.000)) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) UPDATE rounds SET live_at = to_timestamp(1764086400+3615.000) WHERE round_id = (SELECT id FROM r);
WITH r AS (SELECT :key AS id) , s AS (INSERT INTO spawns (round_id, steam_id, spawned_at, x, y, z) SELECT id, 76561198000000011, to_timestamp(1764086400+3611.000), 10.0, 20.0, -5.5 FROM r ON CONFLICT DO NOTHING RETURNING spawn_id) INSERT INTO spawn_items (spawn_id, item_id) SELECT s.spawn_id, i.item_id FROM s, (VALUES ('kevlar_heavy'),('weapon_m4a1')) v(item) JOIN items i ON i.item_name = v.item ON CONFLICT DO NOTHING;
-- The spawn's upgrades (AddSpawnUpgrades). weapon_m9 isn't one of the spawn's weapons, so its pair is skipped.
WITH r AS (SELECT :key AS id) INSERT INTO spawn_upgrades (spawn_id, weapon_item_id, upgrade_item_id) SELECT sp.spawn_id, w.item_id, u.item_id FROM spawns sp, (VALUES ('weapon_m4a1','optic_aimpoint'),('weapon_m4a1','grip_vertical'),('weapon_m9','optic_aimpoint')) v(weapon, upgrade) JOIN items w ON w.item_name = v.weapon JOIN items u ON u.item_name = v.upgrade WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000) AND EXISTS (SELECT 1 FROM spawn_items si WHERE si.spawn_id = sp.spawn_id AND si.item_id = w.item_id) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , e AS (INSERT INTO objective_events (round_id, at, kind, control_point, cp_name, team, weapon_name) SELECT id, to_timestamp(1764086400+3629.000), 'captured', 0, 'Alpha', 'security', NULL FROM r RETURNING objective_event_id) INSERT INTO objective_participants (objective_event_id, steam_id, role) SELECT e.objective_event_id, v.sid, v.role::objective_role FROM e, (VALUES (76561198000000011,'capper'),(76561198000000012,'capper')) v(sid, role) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , e AS (INSERT INTO objective_events (round_id, at, kind, control_point, cp_name, team, weapon_name) SELECT id, to_timestamp(1764086400+3629.500), 'cache_destroyed', 1, NULL, 'security', 'rocket_rpg7' FROM r RETURNING objective_event_id) SELECT 1 FROM e;
WITH r AS (SELECT :key AS id) , v AS (INSERT INTO revives (round_id, started_at, revived_at, reviver_steam_id, revived_steam_id, method, x, y, z) SELECT id, to_timestamp(1764086400+3631.000), to_timestamp(1764086400+3636.000), 76561198000000011, 76561198000000012, 'defib', 1.0, 2.0, 3.0 FROM r RETURNING revive_id) SELECT 1 FROM v;
WITH r AS (SELECT :key AS id) , h AS (INSERT INTO heals (round_id, started_at, ended_at, healer_steam_id, patient_steam_id, hp_healed, to_full, patient_x, patient_y, patient_z) SELECT id, to_timestamp(1764086400+3637.000), to_timestamp(1764086400+3639.000), 76561198000000011, 76561198000000012, 60, true, 4.0, 5.0, 6.0 FROM r RETURNING heal_id) INSERT INTO heal_holds (heal_id, started_at, ended_at, released_by) SELECT h.heal_id, v.s, v.e, v.why::heal_hold_release FROM h, (VALUES (to_timestamp(1764086400+3637.000),to_timestamp(1764086400+3639.000),'full_health')) v(s, e, why) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO player_rounds AS p (round_id, steam_id, score, capture_ticks, objective_resets, suppressions, times_suppressed, enemies_flashed, teammates_flashed) SELECT id, 76561198000000011, 30, 2, 0, 4, 1, 0, 1 FROM r ON CONFLICT (round_id, steam_id) DO UPDATE SET score = p.score + EXCLUDED.score, capture_ticks = p.capture_ticks + EXCLUDED.capture_ticks, objective_resets = p.objective_resets + EXCLUDED.objective_resets, suppressions = p.suppressions + EXCLUDED.suppressions, times_suppressed = p.times_suppressed + EXCLUDED.times_suppressed, enemies_flashed = p.enemies_flashed + EXCLUDED.enemies_flashed, teammates_flashed = p.teammates_flashed + EXCLUDED.teammates_flashed;
WITH r AS (SELECT :key AS id) INSERT INTO player_round_weapons AS w (round_id, steam_id, weapon_name, shots, shots_hit_enemy, shots_hit_friendly, reloads, deploys, seconds_drawn) SELECT r.id, 76561198000000011, v.* FROM r, (VALUES ('m4a1',30,8,0,2,3,41),('rocket_rpg7',1,0,0,0,1,5)) v ON CONFLICT (round_id, steam_id, weapon_name) DO UPDATE SET shots = w.shots + EXCLUDED.shots, shots_hit_enemy = w.shots_hit_enemy + EXCLUDED.shots_hit_enemy, shots_hit_friendly = w.shots_hit_friendly + EXCLUDED.shots_hit_friendly, reloads = w.reloads + EXCLUDED.reloads, deploys = w.deploys + EXCLUDED.deploys, seconds_drawn = w.seconds_drawn + EXCLUDED.seconds_drawn;
WITH r AS (SELECT :key AS id) UPDATE fire_support_calls SET refunded_at = to_timestamp(1764086400+3626.100) WHERE call_id = (SELECT max(call_id) FROM fire_support_calls WHERE steam_id = 76561198000000011 AND refunded_at IS NULL);
COMMIT;

-- Second flush of the same round: same key, more counters, the round's end, a team kill and its forgive.
BEGIN;
INSERT INTO players (steam_id) VALUES (76561198000000011),(76561198000000012) ON CONFLICT DO NOTHING;
INSERT INTO weapons (weapon_name) VALUES ('m4a1') ON CONFLICT DO NOTHING;
INSERT INTO items (item_name) SELECT n FROM (VALUES ('kevlar_heavy')) v(n) WHERE NOT EXISTS (SELECT 1 FROM items i WHERE i.item_name = v.n) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, assister_steam_id, assister_bot_name, weapon_name, hitgroup, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill, attacker_stance, attacker_aim, damage, victim_yaw) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3650.000),76561198000000012,NULL,'security',NULL,1.0,2.0,3.0,76561198000000011,NULL,'security',NULL,4.0,5.0,6.0,NULL,NULL,'m4a1','chest',false,false,false,false,false,false,2,0,'standing','hip',40,-90.5);
WITH r AS (SELECT :key AS id) INSERT INTO hits (round_id, hit_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, weapon_name, hitgroup, damage, health_after, damagebits, attacker_stance, attacker_aim, victim_yaw) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3660.000),76561198000000011,NULL,'security',NULL,4.000000,5.000000,6.000000,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,'generic',7,68,32,NULL,NULL,12.0);
WITH r AS (SELECT :key AS id) INSERT INTO player_spans (round_id, steam_id, started_at, ended_at, team, squad, squad_slot, class_template) VALUES ((SELECT id FROM r),76561198000000012,to_timestamp(1764086400+3610.500),to_timestamp(1764086400+3700.000),'security',NULL,NULL,NULL) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO counterattacks (round_id, control_point, started_at, ended_at, finale) VALUES ((SELECT id FROM r),1,to_timestamp(1764086400+3628.000),to_timestamp(1764086400+3660.000),false) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) UPDATE rounds SET ended_at = to_timestamp(1764086400+3700.000), live_at = COALESCE(live_at, to_timestamp(1764086400+3615.000)), winner = 'security', end_reason = 'objective', mvp_steam_id = 76561198000000011 WHERE round_id = (SELECT id FROM r);
WITH r AS (SELECT :key AS id) INSERT INTO player_rounds AS p (round_id, steam_id, score, capture_ticks, objective_resets, suppressions, times_suppressed, enemies_flashed, teammates_flashed) SELECT id, 76561198000000011, 10, 0, 0, 1, 0, 0, 0 FROM r ON CONFLICT (round_id, steam_id) DO UPDATE SET score = p.score + EXCLUDED.score, capture_ticks = p.capture_ticks + EXCLUDED.capture_ticks, objective_resets = p.objective_resets + EXCLUDED.objective_resets, suppressions = p.suppressions + EXCLUDED.suppressions, times_suppressed = p.times_suppressed + EXCLUDED.times_suppressed, enemies_flashed = p.enemies_flashed + EXCLUDED.enemies_flashed, teammates_flashed = p.teammates_flashed + EXCLUDED.teammates_flashed;
WITH r AS (SELECT :key AS id) INSERT INTO player_round_weapons AS w (round_id, steam_id, weapon_name, shots, shots_hit_enemy, shots_hit_friendly, reloads, deploys, seconds_drawn) SELECT r.id, 76561198000000011, v.* FROM r, (VALUES ('m4a1',10,2,1,1,0,20)) v ON CONFLICT (round_id, steam_id, weapon_name) DO UPDATE SET shots = w.shots + EXCLUDED.shots, shots_hit_enemy = w.shots_hit_enemy + EXCLUDED.shots_hit_enemy, shots_hit_friendly = w.shots_hit_friendly + EXCLUDED.shots_hit_friendly, reloads = w.reloads + EXCLUDED.reloads, deploys = w.deploys + EXCLUDED.deploys, seconds_drawn = w.seconds_drawn + EXCLUDED.seconds_drawn;
WITH r AS (SELECT :key AS id) INSERT INTO team_kill_forgives (kill_id, forgiven_at) SELECT kill_id, to_timestamp(1764086400+3655.000) FROM kills WHERE attacker_steam_id = 76561198000000011 AND victim_steam_id = 76561198000000012 ORDER BY killed_at DESC LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) UPDATE map_runs SET game_over_at = to_timestamp(1764086400+3705.000) WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r));
UPDATE sessions SET disconnected_at = to_timestamp(1764086400+3710.000), disconnect_reason = 'Disconnect by user.' WHERE steam_id = 76561198000000011 AND connected_at = to_timestamp(1764086400+3500.000);
WITH r AS (SELECT :key AS id) INSERT INTO explosions (round_id, exploded_at, explosive, thrower_steam_id, thrower_bot_name, thrower_team, x, y, z, enemies_affected) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3640.000),'rocket_rpg7',NULL,'Rifleman O''Neil','insurgents',100.0,-20.5,8.0,NULL),((SELECT id FROM r),to_timestamp(1764086400+3641.000),NULL,76561198000000011,NULL,'security',50.0,50.0,0.0,2);
SELECT stats_record_layout('sinjar', 'checkpoint', '{"objectives":[{"cp":0,"name":"cp1","kind":"capture","pos":[100.0,-20.0,8.0],"zone":[0.0,-100.0,-10.0,200.0,50.0,90.0]},{"cp":1,"name":"O''Brien''s cache","kind":"cache","pos":[50.0,50.0,0.0],"zone":null}],"spawn_zones":[{"cp":1,"team":"security","box":[0.0,0.0,0.0,10.0,10.0,10.0]}]}'::jsonb);
WITH r AS (SELECT :key AS id) UPDATE map_runs SET objective_layout_id = (SELECT objective_layout_id FROM objective_layouts WHERE map_name = 'sinjar' ORDER BY objective_layout_id DESC LIMIT 1) WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND objective_layout_id IS NULL;
WITH r AS (SELECT :key AS id) UPDATE map_runs SET map_version_id = f.map_version_id FROM map_nav_files f WHERE map_runs.map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND map_runs.map_version_id IS NULL AND f.map_name = 'sinjar' AND f.nav_size = 1 AND f.nav_bsp_size = 1 AND f.area_count = 1;
WITH r AS (SELECT :key AS id) SELECT stats_refresh_round((SELECT id FROM r));
COMMIT;

DO $$
DECLARE pr record; w record; r record; c record;
BEGIN
    SELECT * INTO r FROM rounds JOIN map_runs USING (map_run_id) WHERE map_name = 'sinjar';
    ASSERT r.round_number = 1 AND r.winner = 'security' AND r.mvp_steam_id = 76561198000000011 AND r.load_seconds = 4.125
           AND r.game_over_at IS NOT NULL AND r.live_at IS NOT NULL, 'round row';
    ASSERT (SELECT count(*) FROM rounds JOIN map_runs USING (map_run_id) WHERE map_name = 'sinjar') = 1, 'one round across both flushes';
    ASSERT (SELECT count(*) FROM player_round_results WHERE round_id = r.round_id) > 0, 'the round-end flush cached the round';
    SELECT * INTO pr FROM player_rounds WHERE steam_id = 76561198000000011 AND round_id = r.round_id;
    ASSERT pr.score = 40 AND pr.suppressions = 5, format('player_rounds %s', pr);
    SELECT * INTO w FROM player_round_weapons WHERE steam_id = 76561198000000011 AND weapon_name = 'm4a1';
    ASSERT w.shots = 40 AND w.seconds_drawn = 61, format('weapons %s', w);
    -- Hits and damage come from hits plus each kill's killing blow: 20 (hit) + 80 (kill) to the bot,
    -- 40 (team kill) to a teammate; one head hit (the kill), one chest hit (the hit, not the team kill).
    SELECT * INTO w FROM v_player_round_weapon_stats WHERE steam_id = 76561198000000011 AND weapon_name = 'm4a1' AND round_id = r.round_id;
    ASSERT w.damage_enemy = 100 AND w.damage_friendly = 40 AND w.hits_head = 1 AND w.hits_chest = 1 AND w.hits_stomach = 0
           AND w.hits_other = 0 AND w.kills = 1 AND w.shots = 40, format('weapon stats %s', w);
    ASSERT (SELECT count(*) FROM v_hits WHERE round_id = r.round_id) = 3 AND (SELECT count(*) FROM v_hits WHERE round_id = r.round_id AND kind = 'world' AND damagebits & 32 <> 0 AND damage = 7) = 1,
           'hits rows, a fall among them';
    ASSERT (SELECT attacker_bot_class FROM v_hits WHERE attacker_bot_name = 'Rifleman O''Neil') = 'template_rifleman_insurgent_coop', 'hit bot class by key';
    ASSERT (SELECT count(*) FROM team_kill_forgives) = 1, 'forgive linked to the team kill';
    ASSERT (SELECT refunded_at IS NOT NULL FROM fire_support_calls WHERE failure_reason = 'player_cooldown'), 'refund marked the latest call';
    ASSERT (SELECT max(item_id) FROM items) = 5, 'known item names do not use up item keys';
    ASSERT (SELECT string_agg(weapon_name || ':' || upgrade_name, ',' ORDER BY upgrade_name) FROM v_spawn_upgrades) = 'weapon_m4a1:grip_vertical,weapon_m4a1:optic_aimpoint',
           'spawn upgrades on the spawn''s own weapons only';
    ASSERT (SELECT victim_bot_class FROM v_kills WHERE victim_bot_name = 'Rifleman O''Neil') = 'template_rifleman_insurgent_coop', 'bot class by key';
    ASSERT (SELECT count(*) FROM spawn_items) = 2 AND (SELECT count(*) FROM heal_holds) = 1, 'child rows';
    ASSERT (SELECT ended_at IS NOT NULL FROM counterattacks), 'counterattack written at its end';
    ASSERT (SELECT count(*) FROM kills WHERE victim_yaw = -90.5) = (SELECT count(*) FROM kills WHERE round_id = r.round_id), 'kills carry the victim''s facing';
    ASSERT (SELECT count(*) FROM hits WHERE victim_yaw = 12.0) = 3, 'hits carry the victim''s facing';
    ASSERT (SELECT bool_and(x IS NOT NULL) FROM spawns) AND (SELECT bool_and(x = 1.0) FROM revives) AND (SELECT bool_and(patient_z = 6.0) FROM heals), 'event positions';
    ASSERT (SELECT count(*) FROM explosions WHERE round_id = r.round_id) = 2, 'explosions';
    ASSERT (SELECT objective_layout_id IS NOT NULL FROM map_runs WHERE map_run_id = r.map_run_id), 'map run linked to its layout';
    ASSERT (SELECT name FROM layout_objectives WHERE control_point = 1 AND objective_layout_id = (SELECT objective_layout_id FROM map_runs WHERE map_run_id = r.map_run_id)) = 'O''Brien''s cache', 'quoted objective name';
    ASSERT (SELECT name FROM v_players WHERE steam_id = 76561198000000011) = 'Charlie O''Test', 'quoted name';
    SELECT * INTO c FROM v_player_round_stats WHERE steam_id = 76561198000000011 AND round_id = r.round_id;
    ASSERT c.kills = 1 AND c.team_kills = 1 AND c.caps = 1 AND c.revives = 1 AND c.heals = 1 AND c.wins = 0
           AND c.damage_enemy = 100 AND c.damage_taken = 32 AND c.headshot_hits = 1,
           format('round stats %s', c);    -- span ended before the round end: not present at the end
END $$;

-- gg2_teamkill's amnesty and offender lookups as it formats them (QueryAmnestyPlayers,
-- QueryOffenderPlayers): both read v_team_kill_status (issue #127), with the thresholds its
-- WriteSettings statement puts in team_kill_settings, run here as the plugin formats it, with the
-- thresholds as parameters. Team kills the victim forgave don't count in either.
CREATE FUNCTION pg_temp.settings(a_kills int, a_kptk int, o_kills int, o_kptk int) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
    EXECUTE format($q$WITH s (setting, value, description) AS (VALUES ('amnesty_min_kills', %s, 'Lifetime kills of enemies needed for TK amnesty (tk_amnesty_min_kills).'), ('amnesty_min_kills_per_tk', %s, 'With unforgiven team kills, amnesty also needs more kills than this per unforgiven team kill (tk_amnesty_min_kptk).'), ('offender_min_kills', %s, 'Lifetime kills of enemies from which a player can be a known TK offender (tk_offender_min_kills).'), ('offender_max_kills_per_tk', %s, 'A known TK offender has fewer kills than this per unforgiven team kill (tk_offender_max_kptk).'), ('autoban_team_kills', 3, 'Team kills within autoban_window_minutes that auto-ban a player without amnesty. Fixed.'), ('autoban_window_minutes', 10, 'The auto-ban window in minutes. Fixed.'), ('ban_minutes', 60, 'How long the auto-ban lasts, in minutes (tk_ban_basetime).')), d AS (DELETE FROM team_kill_settings WHERE setting NOT IN (SELECT setting FROM s)) INSERT INTO team_kill_settings (setting, value, description, updated_at) SELECT setting, value, description, now() FROM s ON CONFLICT (setting) DO UPDATE SET value = EXCLUDED.value, description = EXCLUDED.description, updated_at = EXCLUDED.updated_at$q$,
                   a_kills, a_kptk, o_kills, o_kptk);
END $f$;
CREATE FUNCTION pg_temp.amnesty(min_kills int, min_kptk int) RETURNS text[] LANGUAGE plpgsql AS $f$
DECLARE r text[];
BEGIN
    PERFORM pg_temp.settings(min_kills, min_kptk, 500, 100);
    SELECT array_agg(steam_id ORDER BY steam_id) INTO r FROM (
        SELECT steam_id::text FROM v_team_kill_status WHERE steam_id = ANY(ARRAY[76561198000000011,76561198000000012]::bigint[]) AND has_amnesty) x;
    RETURN r;
END $f$;
CREATE FUNCTION pg_temp.offender(min_kills int, max_kptk int) RETURNS text[] LANGUAGE plpgsql AS $f$
DECLARE r text[];
BEGIN
    PERFORM pg_temp.settings(1000, 250, min_kills, max_kptk);
    SELECT array_agg(steam_id ORDER BY steam_id) INTO r FROM (
        SELECT steam_id::text FROM v_team_kill_status WHERE steam_id = ANY(ARRAY[76561198000000011,76561198000000012]::bigint[]) AND is_offender) x;
    RETURN r;
END $f$;

-- Before the plugin has written its settings, nobody is decided either way.
DO $$ BEGIN
    ASSERT (SELECT bool_and(has_amnesty IS NULL AND is_offender IS NULL) FROM v_team_kill_status), 'no settings yet';
END $$;

DO $$ BEGIN
    ASSERT pg_temp.amnesty(1, 0) = ARRAY['76561198000000011'], 'amnesty lookup';
    ASSERT pg_temp.offender(500, 100) IS NULL, 'offender lookup';
END $$;

-- Rewriting the settings replaces them all: one an older plugin wrote is dropped, and each is kept once.
INSERT INTO team_kill_settings VALUES ('retired_setting', 1, 'From an older plugin.', now());
SELECT pg_temp.settings(1000, 250, 500, 100);
DO $$ BEGIN
    ASSERT (SELECT string_agg(setting || '=' || value, ',' ORDER BY setting) FROM team_kill_settings)
           = 'amnesty_min_kills=1000,amnesty_min_kills_per_tk=250,autoban_team_kills=3,autoban_window_minutes=10,ban_minutes=60,offender_max_kills_per_tk=100,offender_min_kills=500',
           (SELECT string_agg(setting || '=' || value, ',' ORDER BY setting) FROM team_kill_settings);
END $$;

-- Starts player 11 at 10 kills and 3 team kills (copies of their one of each; the flush above forgave
-- the TK, so its forgive is removed first) and player 12 at 10 kills and no team kills, then forgives
-- player 11's team kills one at a time: kills per unforgiven TK go 3.3, 5, 10, then none left. The
-- round's cached results are dropped so the views count the copies live. Rolled back, so the rest of
-- the file is unaffected.
BEGIN;
DO $$
DECLARE cols text; rid bigint;
BEGIN
    SELECT round_id INTO rid FROM kills WHERE attacker_steam_id = 76561198000000011 LIMIT 1;
    DELETE FROM player_round_weapon_results WHERE round_id = rid;
    DELETE FROM player_round_results WHERE round_id = rid;
    DELETE FROM round_results_done WHERE round_id = rid;
    DELETE FROM team_kill_forgives WHERE kill_id IN (SELECT kill_id FROM v_team_kills WHERE attacker_steam_id = 76561198000000011);
    SELECT string_agg(quote_ident(column_name), ', ') INTO cols FROM information_schema.columns
    WHERE table_schema = current_schema() AND table_name = 'kills' AND column_name NOT IN ('kill_id', 'killed_at', 'attacker_steam_id');
    -- Copies of player 11's kills, a second apart: 9 more enemy kills, 2 more team kills, and 10 enemy
    -- kills for player 12.
    EXECUTE format('INSERT INTO kills (killed_at, attacker_steam_id, %1$s) SELECT killed_at + make_interval(secs => g), 76561198000000011, %1$s FROM kills, generate_series(1, 9) g
                    WHERE attacker_steam_id = 76561198000000011 AND attacker_team IS DISTINCT FROM victim_team', cols);
    EXECUTE format('INSERT INTO kills (killed_at, attacker_steam_id, %1$s) SELECT killed_at + make_interval(secs => g), 76561198000000011, %1$s FROM kills, generate_series(1, 2) g
                    WHERE kill_id = (SELECT kill_id FROM v_team_kills WHERE attacker_steam_id = 76561198000000011 AND source = ''v2'')', cols);
    EXECUTE format('INSERT INTO kills (killed_at, attacker_steam_id, %1$s) SELECT killed_at + make_interval(secs => 100 + g), 76561198000000012, %1$s FROM kills, generate_series(1, 10) g
                    WHERE kill_id = (SELECT min(kill_id) FROM kills WHERE attacker_steam_id = 76561198000000011 AND attacker_team IS DISTINCT FROM victim_team)', cols);
    ASSERT (SELECT array_agg((kills, team_kills)::text ORDER BY steam_id) FROM v_player_lifetime
            WHERE steam_id IN (76561198000000011, 76561198000000012)) = ARRAY['(10,3)', '(10,0)'],
           format('setup: %s', (SELECT array_agg((steam_id, kills, team_kills)::text) FROM v_player_lifetime WHERE steam_id IN (76561198000000011, 76561198000000012)));

    -- Player 12 never team killed: amnesty at any kills-per-TK bar once over the kill minimum, never an offender.
    ASSERT pg_temp.amnesty(10, 100000) = ARRAY['76561198000000012'], 'no team kills: amnesty';
    ASSERT pg_temp.amnesty(11, 0) IS NULL, 'the kill minimum still applies';

    ASSERT pg_temp.amnesty(10, 3) = ARRAY['76561198000000011', '76561198000000012'] AND pg_temp.amnesty(10, 4) = ARRAY['76561198000000012'],
           'none forgiven: 3.3 kills per TK';
    ASSERT pg_temp.offender(10, 4) = ARRAY['76561198000000011'] AND pg_temp.offender(10, 3) IS NULL, 'none forgiven: offender under 4';
    INSERT INTO team_kill_forgives (kill_id, forgiven_at)
    SELECT kill_id, killed_at FROM v_team_kills WHERE attacker_steam_id = 76561198000000011 ORDER BY killed_at LIMIT 1;
    ASSERT pg_temp.amnesty(10, 4) @> ARRAY['76561198000000011'] AND NOT pg_temp.amnesty(10, 5) @> ARRAY['76561198000000011'], 'one forgiven: 5 kills per TK';
    ASSERT pg_temp.offender(10, 6) = ARRAY['76561198000000011'] AND pg_temp.offender(10, 5) IS NULL, 'one forgiven: offender under 6 only';
    INSERT INTO team_kill_forgives (kill_id, forgiven_at)
    SELECT kill_id, killed_at FROM v_team_kills WHERE attacker_steam_id = 76561198000000011 ORDER BY killed_at LIMIT 2 ON CONFLICT DO NOTHING;
    ASSERT pg_temp.amnesty(10, 9) @> ARRAY['76561198000000011'] AND NOT pg_temp.amnesty(10, 10) @> ARRAY['76561198000000011'], 'two forgiven: 10 kills per TK';
    INSERT INTO team_kill_forgives (kill_id, forgiven_at)
    SELECT kill_id, killed_at FROM v_team_kills WHERE attacker_steam_id = 76561198000000011 ON CONFLICT DO NOTHING;
    ASSERT pg_temp.amnesty(10, 100000) = ARRAY['76561198000000011', '76561198000000012'], 'all forgiven: passes any kills-per-TK bar';
    ASSERT pg_temp.offender(10, 100000) IS NULL, 'all forgiven: not an offender';
END $$;
ROLLBACK;

-- Issue #113 (stats_14): the statements gg2_stats2's tracking section and its Trace_OnRoundEnd handler
-- build, in one more flush. The vote key is the one the plugin builds from the vote's start time.
\set vkey '(SELECT vote_id FROM map_votes WHERE map_run_id = (SELECT map_run_id FROM rounds WHERE round_id = (SELECT id FROM r)) AND started_at = to_timestamp(1764086400+3900.000))'
BEGIN;
INSERT INTO players (steam_id) VALUES (76561198000000011),(76561198000000012) ON CONFLICT DO NOTHING;
INSERT INTO maps (map_name) VALUES ('ministry') ON CONFLICT DO NOTHING;
INSERT INTO game_modes (game_mode) VALUES ('checkpoint') ON CONFLICT DO NOTHING;
INSERT INTO maps (map_name) VALUES ('O''Malley''s yard') ON CONFLICT DO NOTHING;
INSERT INTO game_modes (game_mode) VALUES ('push') ON CONFLICT DO NOTHING;
INSERT INTO player_feedback (steam_id, at, round_id, x, y, z, yaw, pitch, body) VALUES (76561198000000012, to_timestamp(1764086400+3500.500), NULL, NULL, NULL, NULL, NULL, NULL, 'between rounds') ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO hits (round_id, hit_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, weapon_name, hitgroup, damage, health_after, damagebits, attacker_stance, attacker_aim, victim_yaw, inflictor) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3700.000),76561198000000012,NULL,'security',NULL,1.0,2.0,3.0,76561198000000011,NULL,'security',NULL,4.0,5.0,6.0,NULL,NULL,40,60,64,'standing',NULL,10.0,'obj_weapon_cache');
WITH r AS (SELECT :key AS id) , e AS (INSERT INTO objective_events (round_id, at, kind, control_point, cp_name, team, weapon_name, attackers_alive) SELECT id, to_timestamp(1764086400+3710.000), 'captured', 2, 'Charlie', 'security', NULL, 3 FROM r RETURNING objective_event_id) SELECT 1 FROM e;
WITH r AS (SELECT :key AS id)  INSERT INTO capture_progress (round_id, control_point, at, kind, attackers_alive) SELECT id, 2, to_timestamp(1764086400+3701.000), 'start', 4 FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO capture_progress (round_id, control_point, at, kind, attackers_alive) SELECT id, 2, to_timestamp(1764086400+3703.250), 'interrupted', 2 FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO objective_zone_visits (round_id, control_point, steam_id, bot_name, team, entered_at, left_at) SELECT id, 2, 76561198000000011,NULL, 'security', to_timestamp(1764086400+3700.500), to_timestamp(1764086400+3709.000) FROM r;
WITH r AS (SELECT :key AS id)  INSERT INTO objective_zone_visits (round_id, control_point, steam_id, bot_name, team, entered_at, left_at) SELECT id, 2, NULL,'Rifleman O''Neil', 'insurgents', to_timestamp(1764086400+3700.000), to_timestamp(1764086400+3702.000) FROM r;
WITH r AS (SELECT :key AS id)  INSERT INTO bot_stuck_spells (round_id, bot_name, started_at, ended_at, x, y, z, control_point) SELECT id, 'Rifleman O''Neil', to_timestamp(1764086400+3640.000), to_timestamp(1764086400+3680.000), 100.5, -20.0, 8.0, 2 FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO bot_spawn_exits (round_id, bot_name, bot_class_id, spawned_at, left_spawn_at, first_engaged_at, first_enemy_seen_at, ended_at) SELECT id, 'Rifleman O''Neil', (SELECT bot_class_id FROM bot_classes WHERE class_template = 'template_rifleman_insurgent_coop'), to_timestamp(1764086400+3611.000), NULL, to_timestamp(1764086400+3650.000), to_timestamp(1764086400+3640.000), to_timestamp(1764086400+3690.000) FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO round_perf (round_id, frames, frame_ms_mean, frame_ms_max, frames_over_tick, max_living_bots) SELECT id, 9600, 15.625, 48.200, 12, 18 FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO trace_rounds (round_id, trace_round, trace_session, format_version, rate_hz, bot_rate_hz, humans, bots) SELECT id, '0123456789abcdef0123456789abcdef', 'fedcba9876543210fedcba9876543210', 2, 32, 4, 2, 18 FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO player_feedback (steam_id, at, round_id, x, y, z, yaw, pitch, body) SELECT 76561198000000011, to_timestamp(1764086400+3705.000), id, 1.0, 2.0, 3.0, 90.0, -10.0, 'Bots get stuck on the O''Malley stairs' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO map_votes (map_run_id, started_at) SELECT map_run_id, to_timestamp(1764086400+3900.000) FROM rounds WHERE round_id = (SELECT id FROM r) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , k AS (SELECT :vkey AS id) INSERT INTO map_vote_options (vote_id, option_index, map_name, game_mode) SELECT k.id, v.i, v.m, v.g FROM k, (VALUES (0,'ministry','checkpoint'),(1,'O''Malley''s yard','push')) v(i, m, g) WHERE k.id IS NOT NULL ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , k AS (SELECT :vkey AS id) INSERT INTO map_vote_options (vote_id, option_index) SELECT id, -1 FROM k WHERE id IS NOT NULL ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , k AS (SELECT :vkey AS id) INSERT INTO map_vote_ballots (vote_id, option_index, steam_id, voted_at) SELECT k.id, -1, 76561198000000012, to_timestamp(1764086400+3901.000) FROM k WHERE EXISTS (SELECT 1 FROM map_vote_options o WHERE o.vote_id = k.id AND o.option_index = -1) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) , k AS (SELECT :vkey AS id) INSERT INTO map_vote_ballots (vote_id, option_index, steam_id, voted_at) SELECT k.id, 1, 76561198000000011, to_timestamp(1764086400+3902.000) FROM k WHERE EXISTS (SELECT 1 FROM map_vote_options o WHERE o.vote_id = k.id AND o.option_index = 1) ON CONFLICT DO NOTHING;
-- A ballot for an option that was never recorded is skipped, not an error.
WITH r AS (SELECT :key AS id) , k AS (SELECT :vkey AS id) INSERT INTO map_vote_ballots (vote_id, option_index, steam_id, voted_at) SELECT k.id, 5, 76561198000000011, to_timestamp(1764086400+3903.000) FROM k WHERE EXISTS (SELECT 1 FROM map_vote_options o WHERE o.vote_id = k.id AND o.option_index = 5) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  UPDATE map_votes SET ended_at = to_timestamp(1764086400+3925.000), result = 'map', winner_option = 1 WHERE vote_id = :vkey AND result IS NULL;
-- At map end: a vote already closed stays as it is.
WITH r AS (SELECT :key AS id)  UPDATE map_votes SET result = 'cut_short' WHERE vote_id = :vkey AND result IS NULL;
-- The round is over, so the flush ends by recomputing its cached results, as the plugin's does.
WITH r AS (SELECT :key AS id) SELECT stats_refresh_round((SELECT id FROM r));
COMMIT;

DO $$
DECLARE
    rid BIGINT := (SELECT round_id FROM trace_rounds WHERE trace_round = '0123456789abcdef0123456789abcdef');
BEGIN
    ASSERT rid IS NOT NULL, 'trace_rounds row on the round';
    ASSERT (SELECT inflictor FROM hits WHERE round_id = rid AND hit_at = to_timestamp(1764086400+3700.000)) = 'obj_weapon_cache', 'hit inflictor';
    ASSERT (SELECT attackers_alive FROM objective_events WHERE round_id = rid AND control_point = 2) = 3, 'attackers_alive';
    ASSERT (SELECT count(*) FROM capture_progress WHERE round_id = rid) = 2, 'capture progress';
    ASSERT (SELECT count(*) FROM objective_zone_visits WHERE round_id = rid) = 2, 'zone visits';
    ASSERT (SELECT bot_class_id IS NOT NULL FROM bot_spawn_exits WHERE round_id = rid), 'spawn exit bot class';
    ASSERT (SELECT count(*) FROM bot_stuck_spells WHERE round_id = rid) = 1, 'stuck spell';
    ASSERT (SELECT frames FROM round_perf WHERE round_id = rid) = 9600, 'round_perf';
    ASSERT (SELECT count(*) FROM player_feedback) = 2, 'feedback in and between rounds';
    ASSERT (SELECT result::text || ':' || winner_option FROM map_votes) = 'map:1', 'vote result kept';
    ASSERT (SELECT string_agg(option_index || '=' || votes, ',' ORDER BY option_index) FROM v_map_vote_tallies) = '-1=1,0=0,1=1',
           (SELECT string_agg(option_index || '=' || votes, ',' ORDER BY option_index) FROM v_map_vote_tallies);
END $$;

-- Issue #121 (stats_17): admin actions as gg2_stats2's OnLogAction writes them, and the death links its
-- player_death handler adds, in one more flush of the round (player 12 died with no killer at 3630 and to
-- a team kill at 3650), plus one action between rounds. The ignite and its link are sent twice, as a
-- re-sent flush would: each is kept once. A link whose kill isn't there (a slap that didn't kill) adds
-- nothing.
BEGIN;
INSERT INTO players (steam_id) VALUES (76561198000000011),(76561198000000012) ON CONFLICT DO NOTHING;
INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) VALUES (to_timestamp(1764086400+3500.000), NULL, 76561198000000011, 76561198000000012, 'basecommands.smx', 'kicked', 'reason "Team killing"', '"AdminAlpha<2><STEAM_1:1:5><Security>" kicked "PlayerBeta<3><STEAM_1:0:6><>" (reason "Team killing")') ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) SELECT to_timestamp(1764086400+3625.000), id, 76561198000000011, 76561198000000012, 'funcommands.smx', 'ignited', 'seconds "20.000000"', '"AdminAlpha<2><STEAM_1:1:5><Security>" ignited "PlayerBeta<3><STEAM_1:0:6><Security>" (seconds "20.000000")' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) SELECT to_timestamp(1764086400+3625.000), id, 76561198000000011, 76561198000000012, 'funcommands.smx', 'ignited', 'seconds "20.000000"', '"AdminAlpha<2><STEAM_1:1:5><Security>" ignited "PlayerBeta<3><STEAM_1:0:6><Security>" (seconds "20.000000")' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'admin_flame' FROM kills k JOIN admin_actions a ON a.target_steam_id = k.victim_steam_id WHERE k.round_id = (SELECT id FROM r) AND k.victim_steam_id = 76561198000000012 AND k.killed_at = to_timestamp(1764086400+3630.000) AND a.acted_at = to_timestamp(1764086400+3625.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'admin_flame' FROM kills k JOIN admin_actions a ON a.target_steam_id = k.victim_steam_id WHERE k.round_id = (SELECT id FROM r) AND k.victim_steam_id = 76561198000000012 AND k.killed_at = to_timestamp(1764086400+3630.000) AND a.acted_at = to_timestamp(1764086400+3625.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) SELECT to_timestamp(1764086400+3649.000), id, 76561198000000011, 76561198000000012, 'playercommands.smx', 'slapped', 'damage "5"', '"AdminAlpha<2><STEAM_1:1:5><Security>" slapped "PlayerBeta<3><STEAM_1:0:6><Security>" (damage "5")' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_steam_id = k.victim_steam_id WHERE k.round_id = (SELECT id FROM r) AND k.victim_steam_id = 76561198000000012 AND k.killed_at = to_timestamp(1764086400+3649.000) AND a.acted_at = to_timestamp(1764086400+3649.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) SELECT to_timestamp(1764086400+3690.000), id, NULL, 76561198000000011, 'playercommands.smx', 'slayed', NULL, '"Console<0><Console><Console>" slayed "AdminAlpha<2><STEAM_1:1:5><Security>"' FROM r ON CONFLICT DO NOTHING;
COMMIT;

DO $$
BEGIN
    ASSERT (SELECT count(*) FROM admin_actions) = 4, 'admin actions, the re-sent one once';
    ASSERT (SELECT map_name IS NULL AND round_id IS NULL FROM v_admin_actions WHERE action = 'kicked'), 'between rounds';
    ASSERT (SELECT map_name IS NOT NULL AND game_mode IS NOT NULL FROM v_admin_actions WHERE action = 'ignited'), 'map and mode from the round';
    ASSERT (SELECT count(*) FROM v_admin_actions WHERE admin_steam_id = 76561198000000011 AND target_steam_id = 76561198000000012) = 3, 'by admin and target';
    ASSERT (SELECT admin_steam_id IS NULL FROM v_admin_actions WHERE action = 'slayed'), 'console';
    ASSERT (SELECT string_agg(action || '@' || (extract(epoch FROM killed_at)::bigint - 1764086400) || ':' || cause || ':' || kind, ',') FROM v_admin_action_deaths) = 'ignited@3630:admin_flame:world',
           (SELECT string_agg(action || '@' || (extract(epoch FROM killed_at)::bigint - 1764086400) || ':' || cause || ':' || kind, ',') FROM v_admin_action_deaths);
END $$;

-- A slay: the death the plugin records in the action's tick has the action's time, and is linked as
-- during_action. Stands in with the death at 3630 in place of the ignite's link. Rolled back.
BEGIN;
DELETE FROM admin_action_deaths;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, plugin, action, details, message) SELECT to_timestamp(1764086400+3630.000), id, NULL, 76561198000000012, 'playercommands.smx', 'slayed', NULL, '"Console<0><Console><Console>" slayed "PlayerBeta<3><STEAM_1:0:6><Security>"' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_steam_id = k.victim_steam_id WHERE k.round_id = (SELECT id FROM r) AND k.victim_steam_id = 76561198000000012 AND k.killed_at = to_timestamp(1764086400+3630.000) AND a.acted_at = to_timestamp(1764086400+3630.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
DO $$
BEGIN
    ASSERT (SELECT action || ':' || cause || ':' || (admin_steam_id IS NULL) FROM v_admin_action_deaths) = 'slayed:during_action:true',
           (SELECT string_agg(action || ':' || cause, ',') FROM v_admin_action_deaths);
END $$;
ROLLBACK;

-- Issue #123: bots' deaths with no human on either side, as gg2_stats2 now records them: a bot slayed
-- (its own killer), one that fell (no killer) and one killed by another bot with a human assisting.
-- v_kills tells the three apart, and no player's results change. The slay is an admin's, logged against
-- the bot by name and linked to its death as the plugin does, for two bots in one tick as /slay @bots
-- does (one log line and death per bot); all sent twice. Rolled back.
BEGIN;
CREATE TEMP TABLE results_before_123 AS
WITH r AS (SELECT :key AS id) SELECT s.* FROM r, stats_round_results(ARRAY[r.id]) s;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message) SELECT to_timestamp(1764086400+3660.000), id, 76561198000000011, NULL, 'Rifleman Slayed', 'playercommands.smx', 'slayed', NULL, '"Admin<2><[U:1:22]><Security>" slayed "Rifleman Slayed<7><BOT><Insurgents>"' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message) SELECT to_timestamp(1764086400+3660.000), id, 76561198000000011, NULL, 'Rifleman Also', 'playercommands.smx', 'slayed', NULL, '"Admin<2><[U:1:22]><Security>" slayed "Rifleman Also<8><BOT><Insurgents>"' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message) SELECT to_timestamp(1764086400+3660.000), id, 76561198000000011, NULL, 'Rifleman Slayed', 'playercommands.smx', 'slayed', NULL, '"Admin<2><[U:1:22]><Security>" slayed "Rifleman Slayed<7><BOT><Insurgents>"' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_actions (acted_at, round_id, admin_steam_id, target_steam_id, target_bot_name, plugin, action, details, message) SELECT to_timestamp(1764086400+3660.000), id, 76561198000000011, NULL, 'Rifleman Also', 'playercommands.smx', 'slayed', NULL, '"Admin<2><[U:1:22]><Security>" slayed "Rifleman Also<8><BOT><Insurgents>"' FROM r ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO kills (round_id, killed_at, victim_steam_id, victim_bot_name, victim_team, victim_bot_class_id, victim_x, victim_y, victim_z, attacker_steam_id, attacker_bot_name, attacker_team, attacker_bot_class_id, attacker_x, attacker_y, attacker_z, assister_steam_id, assister_bot_name, weapon_name, hitgroup, headshot, domination, revenge, savior, offensive, defensive, damagebits, customkill, attacker_stance, attacker_aim, damage, victim_yaw) VALUES ((SELECT id FROM r),to_timestamp(1764086400+3660.000),NULL,'Rifleman Slayed','insurgents',NULL,10.0,20.0,30.0,NULL,'Rifleman Slayed','insurgents',NULL,10.0,20.0,30.0,NULL,NULL,NULL,NULL,false,false,false,false,false,false,0,0,NULL,NULL,NULL,45.0),((SELECT id FROM r),to_timestamp(1764086400+3660.000),NULL,'Rifleman Also','insurgents',NULL,15.0,25.0,35.0,NULL,'Rifleman Also','insurgents',NULL,15.0,25.0,35.0,NULL,NULL,NULL,NULL,false,false,false,false,false,false,0,0,NULL,NULL,NULL,45.0),((SELECT id FROM r),to_timestamp(1764086400+3661.000),NULL,'Rifleman Fallen','insurgents',NULL,11.0,21.0,31.0,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,false,false,false,false,false,false,32,0,NULL,NULL,200,45.0),((SELECT id FROM r),to_timestamp(1764086400+3662.000),NULL,'Rifleman Fragged','insurgents',NULL,12.0,22.0,32.0,NULL,'Rifleman Thrower','insurgents',NULL,13.0,23.0,33.0,76561198000000011,NULL,NULL,NULL,false,false,false,false,false,false,64,0,NULL,NULL,150,45.0);
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_bot_name = k.victim_bot_name WHERE k.round_id = (SELECT id FROM r) AND k.victim_bot_name = 'Rifleman Slayed' AND k.killed_at = to_timestamp(1764086400+3660.000) AND a.acted_at = to_timestamp(1764086400+3660.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_bot_name = k.victim_bot_name WHERE k.round_id = (SELECT id FROM r) AND k.victim_bot_name = 'Rifleman Also' AND k.killed_at = to_timestamp(1764086400+3660.000) AND a.acted_at = to_timestamp(1764086400+3660.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_bot_name = k.victim_bot_name WHERE k.round_id = (SELECT id FROM r) AND k.victim_bot_name = 'Rifleman Slayed' AND k.killed_at = to_timestamp(1764086400+3660.000) AND a.acted_at = to_timestamp(1764086400+3660.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id)  INSERT INTO admin_action_deaths (kill_id, admin_action_id, cause) SELECT k.kill_id, a.admin_action_id, 'during_action' FROM kills k JOIN admin_actions a ON a.target_bot_name = k.victim_bot_name WHERE k.round_id = (SELECT id FROM r) AND k.victim_bot_name = 'Rifleman Also' AND k.killed_at = to_timestamp(1764086400+3660.000) AND a.acted_at = to_timestamp(1764086400+3660.000) ORDER BY k.kill_id, a.admin_action_id LIMIT 1 ON CONFLICT DO NOTHING;
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM admin_actions WHERE target_bot_name IS NOT NULL) = 2, 'one action per bot of an @bots slay, the re-sent ones once';
    ASSERT (SELECT target_steam_id IS NULL AND map_name IS NOT NULL FROM v_admin_actions WHERE target_bot_name = 'Rifleman Slayed'), 'bot action in the round';
    ASSERT NOT EXISTS (SELECT 1 FROM admin_action_deaths d JOIN admin_actions a USING (admin_action_id) JOIN kills k USING (kill_id)
                       WHERE a.target_bot_name IS DISTINCT FROM k.victim_bot_name), 'each bot''s slay linked to that bot''s own death';
    ASSERT (SELECT string_agg(action || ':' || cause || ':' || kind || ':' || victim_bot_name || ':' || (victim_steam_id IS NULL), ',' ORDER BY victim_bot_name) FROM v_admin_action_deaths WHERE victim_bot_name IS NOT NULL)
           = 'slayed:during_action:suicide:Rifleman Also:true,slayed:during_action:suicide:Rifleman Slayed:true',
           (SELECT string_agg(action || ':' || cause || ':' || kind, ',') FROM v_admin_action_deaths WHERE victim_bot_name IS NOT NULL);
END $$;
DO $$
BEGIN
    ASSERT (SELECT string_agg(victim_bot_name || ':' || kind, ',' ORDER BY killed_at, victim_bot_name) FROM v_kills WHERE victim_bot_name LIKE 'Rifleman %' AND attacker_steam_id IS NULL)
           = 'Rifleman Also:suicide,Rifleman Slayed:suicide,Rifleman Fallen:world,Rifleman Fragged:team_kill',
           (SELECT string_agg(victim_bot_name || ':' || kind, ',' ORDER BY killed_at, victim_bot_name) FROM v_kills WHERE victim_bot_name LIKE 'Rifleman %' AND attacker_steam_id IS NULL);
END $$;
CREATE TEMP TABLE results_after_123 AS
WITH r AS (SELECT :key AS id) SELECT s.* FROM r, stats_round_results(ARRAY[r.id]) s;
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM results_before_123) > 0, 'the round has results';
    ASSERT NOT EXISTS (SELECT * FROM results_before_123 EXCEPT SELECT * FROM results_after_123)
       AND NOT EXISTS (SELECT * FROM results_after_123 EXCEPT SELECT * FROM results_before_123),
           'bots'' deaths with no human change no player''s results';
END $$;
ROLLBACK;

-- Issue #147: a kit handed over just after the spawn (a LoadoutSaverSlots load) replaces the spawn's
-- recorded items, as Timer_KitCheck queues it: the deletes by the spawn's key (its kit changes too,
-- issue #148), then
-- RecordSpawnKit's inserts with s found by that key. Rolled back.
BEGIN;
WITH r AS (SELECT :key AS id) DELETE FROM kit_changes WHERE spawn_id IN (SELECT spawn_id FROM spawns WHERE steam_id = 76561198000000011 AND spawned_at = to_timestamp(1764086400+3611.000));
WITH r AS (SELECT :key AS id) DELETE FROM spawn_upgrades WHERE spawn_id IN (SELECT spawn_id FROM spawns WHERE steam_id = 76561198000000011 AND spawned_at = to_timestamp(1764086400+3611.000));
WITH r AS (SELECT :key AS id) DELETE FROM spawn_items WHERE spawn_id IN (SELECT spawn_id FROM spawns WHERE steam_id = 76561198000000011 AND spawned_at = to_timestamp(1764086400+3611.000));
WITH r AS (SELECT :key AS id) , s AS (SELECT spawn_id FROM spawns WHERE steam_id = 76561198000000011 AND spawned_at = to_timestamp(1764086400+3611.000)) INSERT INTO spawn_items (spawn_id, item_id) SELECT s.spawn_id, i.item_id FROM s, (VALUES ('kevlar_heavy'),('weapon_m9')) v(item) JOIN items i ON i.item_name = v.item ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO spawn_upgrades (spawn_id, weapon_item_id, upgrade_item_id) SELECT sp.spawn_id, w.item_id, u.item_id FROM spawns sp, (VALUES ('weapon_m9','optic_aimpoint')) v(weapon, upgrade) JOIN items w ON w.item_name = v.weapon JOIN items u ON u.item_name = v.upgrade WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000) AND EXISTS (SELECT 1 FROM spawn_items si WHERE si.spawn_id = sp.spawn_id AND si.item_id = w.item_id) ON CONFLICT DO NOTHING;
DO $$
BEGIN
    ASSERT (SELECT count(*) FROM spawns WHERE steam_id = 76561198000000011 AND spawned_at = to_timestamp(1764086400+3611.000)) = 1, 'still one spawn';
    ASSERT (SELECT string_agg(i.item_name, ',' ORDER BY i.item_name) FROM spawn_items si JOIN items i USING (item_id)
            JOIN spawns sp USING (spawn_id) WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000))
           = 'kevlar_heavy,weapon_m9', 'the loaded kit replaced the spawn kit';
    ASSERT (SELECT string_agg(weapon_name || ':' || upgrade_name, ',') FROM v_spawn_upgrades) = 'weapon_m9:optic_aimpoint',
           (SELECT string_agg(weapon_name || ':' || upgrade_name, ',') FROM v_spawn_upgrades);
END $$;
ROLLBACK;

-- Issue #148: kit changes after the spawn kit, as LogKitChange writes them (FormatKitChanges), and
-- stats_kit_at replaying them. The spawn (3611) carries kevlar_heavy and weapon_m4a1 with two
-- upgrades. At 3620 an M9 with an optic is picked up for the M4 (an upgrade the items table lacks is
-- skipped), at 3625 a resupply drops the armour. The first change is sent twice. Rolled back.
BEGIN;
WITH r AS (SELECT :key AS id) INSERT INTO kit_changes (spawn_id, changed_at, item_id, upgrade_item_id, added, cause) SELECT sp.spawn_id, to_timestamp(1764086400+3620.000), w.item_id, u.item_id, v.added, 'pickup' FROM spawns sp, (VALUES ('weapon_m9',NULL,true),('weapon_m9','optic_aimpoint',true),('weapon_m9','no_such_upgrade',true),('weapon_m4a1',NULL,false),('weapon_m4a1','optic_aimpoint',false),('weapon_m4a1','grip_vertical',false)) v(item, upgrade, added) JOIN items w ON w.item_name = v.item LEFT JOIN items u ON u.item_name = v.upgrade WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000) AND (v.upgrade IS NULL) = (u.item_id IS NULL) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO kit_changes (spawn_id, changed_at, item_id, upgrade_item_id, added, cause) SELECT sp.spawn_id, to_timestamp(1764086400+3620.000), w.item_id, u.item_id, v.added, 'pickup' FROM spawns sp, (VALUES ('weapon_m9',NULL,true),('weapon_m9','optic_aimpoint',true),('weapon_m9','no_such_upgrade',true),('weapon_m4a1',NULL,false),('weapon_m4a1','optic_aimpoint',false),('weapon_m4a1','grip_vertical',false)) v(item, upgrade, added) JOIN items w ON w.item_name = v.item LEFT JOIN items u ON u.item_name = v.upgrade WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000) AND (v.upgrade IS NULL) = (u.item_id IS NULL) ON CONFLICT DO NOTHING;
WITH r AS (SELECT :key AS id) INSERT INTO kit_changes (spawn_id, changed_at, item_id, upgrade_item_id, added, cause) SELECT sp.spawn_id, to_timestamp(1764086400+3625.000), w.item_id, u.item_id, v.added, 'resupply' FROM spawns sp, (VALUES ('kevlar_heavy',NULL,false)) v(item, upgrade, added) JOIN items w ON w.item_name = v.item LEFT JOIN items u ON u.item_name = v.upgrade WHERE sp.steam_id = 76561198000000011 AND sp.spawned_at = to_timestamp(1764086400+3611.000) AND (v.upgrade IS NULL) = (u.item_id IS NULL) ON CONFLICT DO NOTHING;
DO $$
DECLARE sid BIGINT := 76561198000000011;
BEGIN
    ASSERT (SELECT count(*) FROM kit_changes) = 6, (SELECT count(*) FROM kit_changes);
    ASSERT (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3615.000)))
           = 'kevlar_heavy,weapon_m4a1,weapon_m4a1:grip_vertical,weapon_m4a1:optic_aimpoint',
           (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3615.000)));
    ASSERT (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3620.000)))
           = 'kevlar_heavy,weapon_m9,weapon_m9:optic_aimpoint',
           (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3620.000)));
    ASSERT (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3700.000)))
           = 'weapon_m9,weapon_m9:optic_aimpoint',
           (SELECT string_agg(item_name || coalesce(':' || upgrade_name, ''), ',') FROM stats_kit_at(sid, to_timestamp(1764086400+3700.000)));
    ASSERT NOT EXISTS (SELECT 1 FROM stats_kit_at(sid, to_timestamp(1764086400+3600.000))), 'nothing before the first spawn';
END $$;
ROLLBACK;
