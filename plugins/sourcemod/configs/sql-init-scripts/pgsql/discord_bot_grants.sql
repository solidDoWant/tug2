-- Read access for the Discord bot (tools/discord-bot), which reads a read replica as the
-- "discord-bot" role: query_stats runs SQL written by an LLM against the stats database, and
-- get_saved_loadouts reads the loadoutsaver database. The role is created by the infra repo; this
-- grants it SELECT on the tables (and stats v2 views) below, in this server's own schema, and
-- revokes it from every other table and view there.
--
-- One list for every database the bot reads, so there is one place to see what it can read. Each
-- database lists this file last in its own block of database-migrations.cfg ("insurgency-stats"
-- and "loadoutsaver"); a name that is not a table in that database matches nothing.
--
-- Only list tables with nothing private in them. Never add connection_log: it holds players' IP
-- addresses. The bot describes the tables it can read to the model from their COMMENTs, so give a
-- table added here a COMMENT on it and on every column, in the plugin script that creates it.
-- tools/discord-bot tests check both (TestGrantedTablesHaveComments, TestSchemaFromMigrations).
--
-- Runs as the table owner on every plugin load (DatabaseMigrator), so a new or re-created table
-- is granted in the rollout that creates it. Kept in its own migration so a failure here can't
-- roll back any table creation. A role or table that doesn't exist yet is skipped.
DO $$
DECLARE
    -- Not stats: granted on every server.
    allowed text[] := ARRAY[
        'player_drag_mode',
        'player_fy_opt_out',
        'players_smoke_cache',
        'smoke_warning_seen',
        'gg2_messages_rotating_player',
        'gg2_messages_rotating_admin',
        'gg2_messages_join_player',
        -- loadoutsaver database (LoadoutSaverSlots). Not `loadouts`, the legacy table, whose items
        -- are theater ids that only the theater they were saved under can name.
        'loadouts_slots',
        'loadout_items',
        'theater_items'
    ];
    -- The old stats tables: granted until stats v2 (issue #44) is recorded on this server.
    old_stats text[] := ARRAY[
        'player_stats',
        'player_kills',
        'player_shots',
        'player_rounds',
        'player_round_weapons',
        'weapon_stats',
        'bot_kills',
        'map_stats',
        'win_loss_log',
        'maps',
        'medics',
        'medic_rounds',
        'fire_support',
        'fire_support_calls',
        'player_tks',
        'player_tk_logs'
    ];
    -- Stats v2 (stats_01..03): granted, with every v_* view, once its tables exist here. The v_*
    -- views already include the old tables' history, so those are then revoked: one source of
    -- truth for the model. The old_* views are plumbing and never granted.
    v2 text[] := ARRAY[
        'v2_maps', 'game_modes', 'theaters', 'weapon_types', 'weapons', 'bot_classes', 'items', 'players', 'sessions',
        'name_changes', 'server_builds', 'server_boots', 'map_runs', 'rounds', 'survival_levels',
        'counterattacks', 'v2_player_rounds', 'v2_player_round_weapons', 'player_spans', 'spawns',
        'spawn_items', 'spawn_upgrades', 'kills', 'hits', 'team_kill_forgives', 'revives', 'revive_helpers', 'heals',
        'heal_holds', 'v2_fire_support_calls', 'objective_events', 'objective_participants',
        -- Theater versions and map run cvars (stats_11_theaters.sql, issue #87).
        'map_run_cvars', 'theater_versions', 'theater_explosives', 'theater_weapons', 'theater_upgrades',
        'theater_gear', 'theater_upgrade_weapons', 'theater_upgrade_exclusions', 'theater_gear_weapon_slots',
        'theater_classes', 'theater_class_weapons', 'theater_class_upgrades', 'theater_class_gear',
        'theater_squad_slots', 'theater_unresolved_references', 'weapon_abilities',
        'theater_weapon_abilities', 'theater_upgrade_abilities',
        -- English text of theater print_name tokens (stats_12_names.sql).
        'localised_names',
        -- Explosions (stats_02_events.sql), map floor plans and objective layouts (stats_13_maps.sql),
        -- for the heatmaps. Not map_nav_upload, which is staging.
        'explosions', 'map_versions', 'map_nav_files', 'map_nav_areas', 'objective_layouts',
        'layout_objectives', 'layout_spawn_zones',
        -- Issue #113 (stats_14_traces.sql). Not player_feedback (free text players wrote) and not the
        -- mapgen_* views, which are insurgency-mapgen's contract, not the bot's.
        'trace_rounds', 'capture_progress', 'objective_zone_visits', 'bot_stuck_spells', 'bot_spawn_exits',
        'map_votes', 'map_vote_options', 'map_vote_ballots', 'round_perf'
    ];
    have_v2 boolean := to_regproc('stats_round_id') IS NOT NULL;
    r record;
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'discord-bot') THEN
        RAISE NOTICE 'role discord-bot does not exist; skipping its grants';
        RETURN;
    END IF;
    allowed := allowed || CASE WHEN have_v2 THEN v2 ELSE old_stats END;

    EXECUTE format('GRANT USAGE ON SCHEMA %I TO "discord-bot"', current_schema());
    FOR r IN SELECT c.relname, c.relkind FROM pg_class c
             WHERE c.relnamespace = current_schema()::regnamespace AND c.relkind IN ('r', 'v', 'm', 'p') LOOP
        IF r.relname = ANY (allowed) OR (have_v2 AND r.relkind = 'v' AND r.relname LIKE 'v\_%') THEN
            EXECUTE format('GRANT SELECT ON %I.%I TO "discord-bot"', current_schema(), r.relname);
        ELSE
            EXECUTE format('REVOKE ALL ON %I.%I FROM "discord-bot"', current_schema(), r.relname);
        END IF;
    END LOOP;
END
$$;
