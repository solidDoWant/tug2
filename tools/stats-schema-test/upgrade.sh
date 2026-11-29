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
for server in main test; do
    conn=$MAIN; [ "$server" = test ] && conn=$TEST
    for f in "${PLUGINS[@]}"; do apply "$conn" "$OLD/$f.sql" "$server (old)"; done
    for f in "$OLD"/stats_*.sql; do apply "$conn" "$f" "$server ($REF)"; done
    apply "$conn" "$OLD/discord_bot_grants.sql" "$server ($REF)"
done
echo "both schemas at $REF"
for pass in 1 2; do
    for f in "$NEW"/stats_*.sql; do apply "$TEST" "$f" "test pass $pass"; done
    apply "$TEST" "$NEW/discord_bot_grants.sql" "test pass $pass"
done
for f in "$NEW"/stats_*.sql; do apply "$MAIN" "$f" "main"; done
apply "$MAIN" "$NEW/discord_bot_grants.sql" "main"
for schema in public insurgency-test; do
    if [ "$(psql "$MAIN" -Atc "SELECT count(*) FROM pg_views WHERE schemaname = '$schema' AND viewname LIKE 'v\_%'")" = 0 ]; then
        echo "FAIL: $schema has no stats views after the upgrade"; exit 1
    fi
done
echo "OK: upgraded test (twice) and main from $REF"
