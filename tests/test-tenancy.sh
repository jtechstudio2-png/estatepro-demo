#!/usr/bin/env bash
# Step 3 tests: bootstrap, memberships, role isolation, evaluator access and the reset
# window, against the REAL EstatePro API built from an unmodified application checkout.
# Starts throwaway Keycloak and PostgreSQL containers and the API on loopback; random
# passwords in a temporary directory, deleted on exit. Nothing is committed or published.
#   APP_DIR   application checkout with apps/api built (default ../estatepro-master-development)
# Requires Docker, psql 16, Node 22 with Playwright, python3, openssl.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${APP_DIR:-$ROOT/../estatepro-master-development}"
API_DIST="$APP_DIR/apps/api/dist"
[ -f "$API_DIST/main.js" ] || { echo "build the API first: (cd $APP_DIR/apps/api && npx tsc -p tsconfig.build.json)" >&2; exit 2; }
KC_NAME=estatepro-demo-tenancy-kc; PG_NAME=estatepro-demo-tenancy-pg
KC_PORT="${KC_PORT:-18084}"; PG_PORT="${PG_PORT:-15434}"; API_PORT="${API_PORT:-3314}"
WORK="$(mktemp -d)"; chmod 700 "$WORK"
export SECRETS_DIR="$WORK/secrets"; mkdir -m 700 "$SECRETS_DIR"
rnd() { openssl rand -hex 12; }
KC_ADMIN="adm-$(rnd)"; SEEDER="seed-$(rnd)"; PG_SUPER="pg-$(rnd)"
APP_PW="app-$(rnd)"; AUTH_PW="auth-$(rnd)"; PLATFORM_PW="plat-$(rnd)"
API_PID=""
cleanup() {
  [ -n "$API_PID" ] && kill "$API_PID" 2>/dev/null || true
  docker unpause "$KC_NAME" >/dev/null 2>&1 || true
  docker rm -f "$KC_NAME" "$PG_NAME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

for f in $(grep -v '^#' "$ROOT/identity/accounts.tsv" | cut -f4 | sort -u); do echo "Pw-$(rnd)" > "$SECRETS_DIR/$f"; done

echo "starting Keycloak and PostgreSQL"
docker rm -f "$KC_NAME" "$PG_NAME" >/dev/null 2>&1 || true
docker run -d --name "$KC_NAME" -p "127.0.0.1:$KC_PORT:8080" -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$KC_ADMIN" \
  -e DEMO_DOMAIN=demo.example.test -e SEEDER_CLIENT_SECRET="$SEEDER" \
  -v "$ROOT/identity/keycloak/realm-estatepro-demo.json:/opt/keycloak/data/import/realm.json:ro" \
  keycloak/keycloak:26.0.7 start-dev --import-realm >/dev/null
docker run -d --name "$PG_NAME" -p "127.0.0.1:$PG_PORT:5432" -e POSTGRES_PASSWORD="$PG_SUPER" postgis/postgis:16-3.4 >/dev/null
export PGHOST=127.0.0.1 PGPORT="$PG_PORT" PGUSER=postgres PGPASSWORD="$PG_SUPER"
for _ in $(seq 60); do pg_isready -q && psql -Atc 'select 1' >/dev/null 2>&1 && break; sleep 2; done
export TEST_DB=estatepro_demo_test
createdb "$TEST_DB"
for f in "$APP_DIR"/database/migrations/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$f" >/dev/null; done
# Runtime roles log in directly, as the API's own test setup does; their attributes
# (NOBYPASSRLS for estatepro_app) are unchanged.
psql -X -q -d "$TEST_DB" -c "ALTER ROLE estatepro_app LOGIN PASSWORD '$APP_PW'" \
  -c "ALTER ROLE estatepro_auth LOGIN PASSWORD '$AUTH_PW'" -c "ALTER ROLE estatepro_platform LOGIN PASSWORD '$PLATFORM_PW'"
echo "migrations: $(ls "$APP_DIR"/database/migrations/*.sql | wc -l) applied"

for _ in $(seq 90); do curl -sf "http://127.0.0.1:$KC_PORT/realms/estatepro-demo" >/dev/null && break; sleep 2; done
export KC_EXEC="docker exec -i $KC_NAME /opt/keycloak/bin/kcadm.sh" KC_ADMIN_PASSWORD="$KC_ADMIN"
bash "$ROOT/identity/configure-realm.sh" >/dev/null
bash "$ROOT/identity/manage-users.sh" ensure | tail -1

DB="postgres://%s:%s@127.0.0.1:$PG_PORT/$TEST_DB"
export DEMO_PSQL="psql -d $TEST_DB"
PLATFORM_URL="$(printf "$DB" estatepro_platform "$PLATFORM_PW")"
export PROVISION_CMD="env PLATFORM_DATABASE_URL=$PLATFORM_URL node $API_DIST/cli/provision-company.js"
echo "bootstrap (first run)"; bash "$ROOT/sql/bootstrap.sh" apply | grep -E "^company|created$" | sort | uniq -c | sed 's/^ */  /' | head -20

if curl -sf "http://127.0.0.1:$API_PORT/health" >/dev/null 2>&1; then echo "port $API_PORT is already serving: stop that process first" >&2; exit 1; fi
echo "starting the EstatePro API (unmodified build)"
( cd "$APP_DIR/apps/api" && exec env NODE_ENV=production PORT="$API_PORT" LOG_LEVEL=warn \
    DATABASE_URL="$(printf "$DB" estatepro_app "$APP_PW")" AUTH_DATABASE_URL="$(printf "$DB" estatepro_auth "$AUTH_PW")" \
    OIDC_ISSUER="http://127.0.0.1:$KC_PORT/realms/estatepro-demo" OIDC_AUDIENCE=estatepro-api-demo \
    OIDC_JWKS_URL="http://127.0.0.1:$KC_PORT/realms/estatepro-demo/protocol/openid-connect/certs" \
    OIDC_PROVIDER=estatepro-demo-keycloak KEY_PROVIDER=none GEOCODER_PROVIDER=none \
    STORAGE_ENDPOINT=http://127.0.0.1:9 STORAGE_BUCKET=estatepro-demo-test STORAGE_FORCE_PATH_STYLE=true \
    STORAGE_ACCESS_KEY_ID=unused STORAGE_SECRET_ACCESS_KEY=unused \
    node dist/main.js > "$WORK/api.log" 2>&1 ) &   # exec: $! is the API process itself
API_PID=$!
for _ in $(seq 60); do kill -0 "$API_PID" 2>/dev/null || break; curl -sf "http://127.0.0.1:$API_PORT/health" >/dev/null && break; sleep 1; done
curl -sf "http://127.0.0.1:$API_PORT/health" >/dev/null || { echo "API did not start:"; tail -20 "$WORK/api.log"; exit 1; }

status=0
DEMO_ROOT="$ROOT" API_URL="http://127.0.0.1:$API_PORT" KC_URL="http://127.0.0.1:$KC_PORT" SEEDER_SECRET="$SEEDER" \
  APP_DB_URL="$(printf "$DB" estatepro_app "$APP_PW")" KC_CONTAINER="$KC_NAME" WORK="$WORK" \
  node "$ROOT/tests/api-security.mjs" || status=$?
if [ "$status" != 0 ]; then
  echo "--- API process: $(kill -0 "$API_PID" 2>/dev/null && echo running || echo NOT running); last log lines:"
  tail -15 "$WORK/api.log"
fi
exit "$status"
