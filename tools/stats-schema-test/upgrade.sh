#!/usr/bin/env bash
# Upgrades a database holding both servers' stats schemas, laid out as production: main's role
# (insurgency) owns public, test's role owns its own schema, and test's search_path also reaches
# public. Both get the stats migrations of an earlier commit first, then test the working tree's twice
# (as every boot re-runs them) and main once. run.sh only installs fresh, so upgrade-only paths (ADD
# COLUMN blocks, dropping and re-creating views or functions) run only here; an object named without
# its schema in them can resolve to the other server's copy and fail on ownership.
#
#   tools/stats-schema-test/upgrade.sh [ref]   # ref defaults to master; needs docker, psql and git
set -euo pipefail

cd "$(dirname "$0")"
REF=${1:-master}
NEW=../../plugins/sourcemod/configs/sql-init-scripts/pgsql
OLD=$(mktemp -d)
PORT=${STATS_UPGRADE_PORT:-55445}
NAME=stats-upgrade-$$
trap 'rm -rf "$OLD"; docker rm -f "$NAME" > /dev/null 2>&1 || true' EXIT
for f in $(git ls-tree --name-only "$REF" "$NEW/"); do git show "$REF:$f" > "$OLD/$(basename "$f")"; done

docker run -d --rm --name "$NAME" -e POSTGRES_PASSWORD=pw -p "127.0.0.1:$PORT:5432" \
    postgres:18 -c timezone=America/New_York > /dev/null
ADMIN="host=127.0.0.1 port=$PORT user=postgres password=pw"
for _ in $(seq 60); do psql "$ADMIN dbname=postgres" -Atc 'select 1' > /dev/null 2>&1 && break; sleep 1; done
psql "$ADMIN dbname=postgres" -q -v ON_ERROR_STOP=1 \
    -c "CREATE ROLE insurgency LOGIN PASSWORD 'pw'; CREATE ROLE \"insurgency-test\" LOGIN PASSWORD 't'; CREATE ROLE \"discord-bot\" NOLOGIN;" \
    -c 'CREATE DATABASE "sourcemod-insurgency-stats" OWNER insurgency'
psql "$ADMIN dbname=sourcemod-insurgency-stats" -q -v ON_ERROR_STOP=1 \
    -c 'CREATE SCHEMA "insurgency-test" AUTHORIZATION "insurgency-test"' -c 'GRANT CREATE ON SCHEMA public TO insurgency'

DB="host=127.0.0.1 port=$PORT dbname=sourcemod-insurgency-stats options=-cclient_min_messages=warning"
MAIN="$DB user=insurgency password=pw"
TEST="$DB user=insurgency-test password=t"
apply() {
    psql "$1" -q -v ON_ERROR_STOP=1 -c BEGIN -c "$(cat "$2")" -c COMMIT > /dev/null || { echo "FAIL: $3 $(basename "$2")"; exit 1; }
}
PLUGINS=(firesupport d_dy_pull_rag gg2_bot_smoke_suppress gg2_connection_tracker gg2_forceretry gg2_fuckyeah
         gg2_medic_tracker gg2_messages gg2_mstats2 gg2_mstats2_shots gg2_mstats2_history gg2_teamkill map_logger)
# One boot, in database-migrations.cfg's order: stats_00 (phase 4's renames, if the tree has it), the
# old plugins' schema files the tree still ships, the stats_* files (stats_15_retire_old last), grants.
boot() {   # <conn> <dir> <label>
    local f
    [ -f "$2/stats_00_legacy_rename.sql" ] && apply "$1" "$2/stats_00_legacy_rename.sql" "$3"
    for f in "${PLUGINS[@]}"; do [ -f "$2/$f.sql" ] && apply "$1" "$2/$f.sql" "$3"; done
    for f in "$2"/stats_*.sql; do [ "$(basename "$f")" = stats_00_legacy_rename.sql ] || apply "$1" "$f" "$3"; done
    apply "$1" "$2/discord_bot_grants.sql" "$3"
}
for server in main test; do
    conn=$MAIN; [ "$server" = test ] && conn=$TEST
    boot "$conn" "$OLD" "$server ($REF)"
done
echo "both schemas at $REF"
# Test first (twice, as every boot re-runs the files) while main is still on $REF: test's search_path
# reaches main's public schema, so this is where an unqualified name finds the other server's copy.
for pass in 1 2; do boot "$TEST" "$NEW" "test pass $pass"; done
if [ -f "$NEW/stats_00_legacy_rename.sql" ]; then
    # Phase 4 renamed test's own tables only: its maps is the v2 one (no play_time), main's untouched.
    renamed=$(psql "$MAIN" -Atc "SELECT (SELECT count(*) FROM information_schema.columns WHERE table_schema = 'insurgency-test'
                                        AND table_name = 'maps' AND column_name = 'play_time')
                                     || ',' || (to_regclass('public.v2_maps') IS NOT NULL)")
    [ "$renamed" = "0,true" ] || { echo "FAIL: test's phase 4 renames reached the wrong tables ($renamed)"; exit 1; }
fi
boot "$MAIN" "$NEW" "main"
boot "$TEST" "$NEW" "test after main"
for schema in public insurgency-test; do
    if [ "$(psql "$MAIN" -Atc "SELECT count(*) FROM pg_views WHERE schemaname = '$schema' AND viewname LIKE 'v\_%'")" = 0 ]; then
        echo "FAIL: $schema has no stats views after the upgrade"; exit 1
    fi
done
echo "OK: upgraded test (twice) and main from $REF"
