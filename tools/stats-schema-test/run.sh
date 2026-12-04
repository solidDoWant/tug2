#!/usr/bin/env bash
# Tests the stats v2 schema (issue #44) against a throwaway Postgres 18 laid out like production:
# the test server's user owns its own schema, which holds the old tables and the v2 ones, and cannot
# create schemas. Every SQL file is applied the way DatabaseMigrator applies it
# (the whole file as one query inside BEGIN/COMMIT), twice, because the migrator re-runs every file on
# every boot. Then test.sql seeds old and v2 data as the dual-writing plugins would and checks the
# views' arithmetic, and plugin_sql.sql replays two of gg2_stats2's flushes statement for statement, and
# theaters.sql records test's theaters as gg2_stats2 sends them (theater_doc.py builds the same JSON),
# and names.sql upserts localised names as gg2_stats2 does and checks the discord-bot role can read them,
# and maps.sql records nav floor plans and objective layouts as gg2_stats2 does, and traces.sql checks
# issue #113's votes, retention, map preference, stuck bots, trace index and mapgen_* views.
#
#   tools/stats-schema-test/run.sh            # needs docker and psql
#
# Upgrades from an earlier release are tested by upgrade.sh.
#
# The database runs in a non-UTC zone on purpose: the old tables hold local wall-clock time.
set -euo pipefail

cd "$(dirname "$0")"
SQL_DIR=../../plugins/sourcemod/configs/sql-init-scripts/pgsql
PORT=${STATS_TEST_PORT:-55439}
NAME=stats-schema-test-$$

docker run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=pw -p "127.0.0.1:$PORT:5432" \
    postgres:18 -c timezone=America/New_York > /dev/null
trap 'docker rm -f "$NAME" > /dev/null' EXIT

ADMIN="host=127.0.0.1 port=$PORT user=postgres password=pw"
for _ in $(seq 60); do psql "$ADMIN dbname=postgres" -Atc 'select 1' > /dev/null 2>&1 && break; sleep 1; done

psql "$ADMIN dbname=postgres" -q -v ON_ERROR_STOP=1 <<'EOF'
CREATE ROLE "insurgency-test" LOGIN PASSWORD 't';
CREATE ROLE "discord-bot" NOLOGIN;
CREATE DATABASE "sourcemod-insurgency-stats";
EOF
psql "$ADMIN dbname=sourcemod-insurgency-stats" -q -v ON_ERROR_STOP=1 <<'EOF'
CREATE SCHEMA "insurgency-test" AUTHORIZATION "insurgency-test";
EOF

USER_DB="host=127.0.0.1 port=$PORT user=insurgency-test password=t dbname=sourcemod-insurgency-stats options=-cclient_min_messages=warning"
apply() {
    psql "$USER_DB" -q -v ON_ERROR_STOP=1 -c BEGIN -c "$(cat "$SQL_DIR/$1")" -c COMMIT > /dev/null
}

OLD=(firesupport d_dy_pull_rag gg2_bot_smoke_suppress gg2_connection_tracker gg2_forceretry gg2_fuckyeah
     gg2_medic_tracker gg2_messages gg2_mstats2 gg2_mstats2_shots gg2_mstats2_history gg2_teamkill map_logger)
for pass in 1 2; do
    for f in "${OLD[@]}"; do apply "$f.sql"; done
    if (( pass == 1 )); then
        # What the old files made, so test.sql can tell v2 objects from old ones in the shared schema.
        OLD_TABLES=$(psql "$USER_DB" -Atc "SELECT string_agg(relname, ',') FROM pg_class
            WHERE relnamespace = current_schema()::regnamespace AND relkind IN ('r', 'v')")
    fi
    for f in "$SQL_DIR"/stats_*.sql; do
        size=$(wc -c < "$f")
        # DatabaseMigrator refuses a file over MAX_SQL_FILE_SIZE.
        if (( size > 1048576 )); then echo "FAIL: $(basename "$f") is $size bytes (migrator max 1048576)"; exit 1; fi
        apply "$(basename "$f")"
    done
    echo "pass $pass: all files applied"
done

psql "$USER_DB" -q -v ON_ERROR_STOP=1 -v old_tables="$OLD_TABLES" -f test.sql
psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f plugin_sql.sql > /dev/null
psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f results.sql > /dev/null
# Theater versions (issue #87), from test's flat theaters as gg2_stats2 sends them.
THEATERS="../../server config/test/opt/insurgency-server/insurgency/scripts/theaters"
TMP=$(mktemp -d)
python3 theater_doc.py "$THEATERS" theater_tug_nvg_default_checkpoint.theater > "$TMP/checkpoint.json"
python3 theater_doc.py "$THEATERS" theater_tug_nvg_default_survival.theater > "$TMP/survival.json"
{ printf '\\set checkpoint `cat %q`\n\\set survival `cat %q`\n' "$TMP/checkpoint.json" "$TMP/survival.json"; cat theaters.sql; } \
    | psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f - > /dev/null
echo "theaters: ok"
rm -rf "$TMP"
# Map floor plans and objective layouts (stats_13_maps.sql), as gg2_stats2 writes them.
psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f maps.sql > /dev/null
echo "maps: ok"
# Issue #113 (stats_14_traces.sql): votes, retention, map preference, stuck bots, the trace index, mapgen views.
psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f traces.sql > /dev/null
echo "traces: ok"
# Localised names (stats_12_names.sql), then the bot's grants as DatabaseMigrator applies them last.
psql "$USER_DB" -q -v ON_ERROR_STOP=1 -f names.sql > /dev/null
apply discord_bot_grants.sql
if [ "$(psql "$ADMIN dbname=sourcemod-insurgency-stats" -Atc "SELECT has_table_privilege('discord-bot', '\"insurgency-test\".localised_names', 'SELECT')")" != t ]; then
    echo "FAIL: discord-bot cannot read localised_names"; exit 1
fi
echo "names: ok"
# The bot reads the issue #113 tables, but not player feedback or the mapgen_* views.
for t in map_votes bot_stuck_spells v_map_preference; do
    [ "$(psql "$ADMIN dbname=sourcemod-insurgency-stats" -Atc "SELECT has_table_privilege('discord-bot', '\"insurgency-test\".$t', 'SELECT')")" = t ] \
        || { echo "FAIL: discord-bot cannot read $t"; exit 1; }
done
for t in player_feedback mapgen_hits mapgen_sessions; do
    [ "$(psql "$ADMIN dbname=sourcemod-insurgency-stats" -Atc "SELECT has_table_privilege('discord-bot', '\"insurgency-test\".$t', 'SELECT')")" = f ] \
        || { echo "FAIL: discord-bot can read $t"; exit 1; }
done
echo "bot grants: ok"
# A boot recomputes rounds cached by an older definition (results.sql marked two).
apply stats_03_results.sql
if [ "$(psql "$USER_DB" -Atc "SELECT count(*) FROM round_results_done WHERE def_hash <> stats_results_hash()")" != 0 ]; then
    echo "FAIL: a boot left rounds cached by an older definition"; exit 1
fi
echo "OK"
