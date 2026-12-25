#!/usr/bin/env bash
# A complete, throwaway local stack for tests: Keycloak (demo realm), PostgreSQL with all
# EstatePro migrations, SeaweedFS (S3) and ClamAV (the images the application's own CI
# uses), the UNMODIFIED EstatePro API and worker, on loopback only. Random credentials,
# kept in STACK_DIR (mode 700) and deleted by `down`. Nothing here is for deployment.
#   tests/stack.sh up DIR     start everything; DIR/env holds the settings for tests
#   tests/stack.sh down DIR   stop everything and delete DIR
#   APP_DIR   application checkout with apps/api built (default ../estatepro-master-development)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${APP_DIR:-$ROOT/../estatepro-master-development}"
API_DIST="$APP_DIR/apps/api/dist"
PREFIX="${STACK_PREFIX:-estatepro-demo-stack}"
KC_PORT="${KC_PORT:-18086}"; PG_PORT="${PG_PORT:-15436}"; S3_PORT="${S3_PORT:-18333}"; AV_PORT="${AV_PORT:-13310}"; API_PORT="${API_PORT:-3316}"
cmd="${1:-}"; DIR="${2:-}"
[ -n "$DIR" ] || { echo "usage: $0 up|down DIR" >&2; exit 2; }

down() {
  if [ -f "$DIR/pids" ]; then while read -r pid; do kill "$pid" 2>/dev/null || true; done < "$DIR/pids"; fi
  docker unpause "$PREFIX-kc" >/dev/null 2>&1 || true
  docker rm -f "$PREFIX-kc" "$PREFIX-pg" "$PREFIX-s3" "$PREFIX-av" >/dev/null 2>&1 || true
  rm -rf "$DIR"
}
if [ "$cmd" = down ]; then down; exit 0; fi
[ "$cmd" = up ] || { echo "usage: $0 up|down DIR" >&2; exit 2; }
[ -f "$API_DIST/main.js" ] || { echo "build the API first: (cd $APP_DIR/apps/api && npx tsc -p tsconfig.build.json)" >&2; exit 2; }
for port in "$KC_PORT" "$PG_PORT" "$S3_PORT" "$AV_PORT" "$API_PORT"; do
  if (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then echo "port $port is in use: stop that service first" >&2; exit 1; fi
done

mkdir -p "$DIR"; chmod 700 "$DIR"; DIR="$(cd "$DIR" && pwd)"
mkdir -p "$DIR/secrets" "$DIR/s3" "$DIR/capture"; chmod 700 "$DIR/secrets" "$DIR/capture"; : > "$DIR/pids"
rnd() { openssl rand -hex 12; }
for f in $(grep -v '^#' "$ROOT/identity/accounts.tsv" | cut -f4 | sort -u); do echo "Pw-$(rnd)" > "$DIR/secrets/$f"; done
KC_ADMIN="adm-$(rnd)"; SEEDER="seed-$(rnd)"; PG_SUPER="pg-$(rnd)"
APP_PW="app-$(rnd)"; AUTH_PW="auth-$(rnd)"; PLATFORM_PW="plat-$(rnd)"; S3_KEY="key-$(rnd)"; S3_SECRET="sec-$(rnd)"
printf '{"identities":[{"name":"estatepro","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' "$S3_KEY" "$S3_SECRET" > "$DIR/s3/s3.json"
chmod 644 "$DIR/s3/s3.json"; chmod 755 "$DIR/s3"

echo "starting Keycloak, PostgreSQL, SeaweedFS and ClamAV"
docker rm -f "$PREFIX-kc" "$PREFIX-pg" "$PREFIX-s3" "$PREFIX-av" >/dev/null 2>&1 || true
docker run -d --name "$PREFIX-kc" -p "127.0.0.1:$KC_PORT:8080" -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$KC_ADMIN" \
  -e DEMO_DOMAIN=demo.example.test -e SEEDER_CLIENT_SECRET="$SEEDER" \
  -v "$ROOT/identity/keycloak/realm-estatepro-demo.json:/opt/keycloak/data/import/realm.json:ro" \
  keycloak/keycloak:26.0.7 start-dev --import-realm >/dev/null
docker run -d --name "$PREFIX-pg" -p "127.0.0.1:$PG_PORT:5432" -e POSTGRES_PASSWORD="$PG_SUPER" postgis/postgis:16-3.4 >/dev/null
docker run -d --name "$PREFIX-s3" -p "127.0.0.1:$S3_PORT:8333" -v "$DIR/s3:/config:ro" chrislusf/seaweedfs:3.80 \
  server -s3 -s3.port=8333 -s3.config=/config/s3.json -dir=/data -master.volumeSizeLimitMB=64 >/dev/null
# The image carries its signature database; with no route to the update servers it keeps using it.
docker run -d --name "$PREFIX-av" -p "127.0.0.1:$AV_PORT:3310" clamav/clamav:1.4 >/dev/null

export PGHOST=127.0.0.1 PGPORT="$PG_PORT" PGUSER=postgres PGPASSWORD="$PG_SUPER"
for _ in $(seq 60); do pg_isready -q && psql -Atc 'select 1' >/dev/null 2>&1 && break; sleep 2; done
TEST_DB=estatepro_demo_test
createdb "$TEST_DB"
for f in "$APP_DIR"/database/migrations/*.sql; do psql -X -q -v ON_ERROR_STOP=1 -d "$TEST_DB" -f "$f" >/dev/null; done
# Runtime roles log in directly, as the API's own test setup does; their attributes are unchanged.
psql -X -q -d "$TEST_DB" -c "ALTER ROLE estatepro_app LOGIN PASSWORD '$APP_PW'" \
  -c "ALTER ROLE estatepro_auth LOGIN PASSWORD '$AUTH_PW'" -c "ALTER ROLE estatepro_platform LOGIN PASSWORD '$PLATFORM_PW'"
echo "migrations: $(ls "$APP_DIR"/database/migrations/*.sql | wc -l) applied"

DB="postgres://%s:%s@127.0.0.1:$PG_PORT/$TEST_DB"
cat > "$DIR/env" <<EOF
export DEMO_ROOT='$ROOT' APP_DIR='$APP_DIR' STACK_DIR='$DIR'
export PGHOST=127.0.0.1 PGPORT='$PG_PORT' PGUSER=postgres PGPASSWORD='$PG_SUPER' TEST_DB='$TEST_DB'
export SECRETS_DIR='$DIR/secrets' CAPTURE_DIR='$DIR/capture'
export KC_URL='http://127.0.0.1:$KC_PORT' KC_CONTAINER='$PREFIX-kc' SEEDER_SECRET='$SEEDER'
export KC_EXEC='docker exec -i $PREFIX-kc /opt/keycloak/bin/kcadm.sh' KC_ADMIN_PASSWORD='$KC_ADMIN'
export DEMO_PSQL='psql -d $TEST_DB'
export PROVISION_CMD='env PLATFORM_DATABASE_URL=$(printf "$DB" estatepro_platform "$PLATFORM_PW") node $API_DIST/cli/provision-company.js'
export API_URL='http://127.0.0.1:$API_PORT' APP_DB_URL='$(printf "$DB" estatepro_app "$APP_PW")'
export S3_CONTAINER='$PREFIX-s3' AV_CONTAINER='$PREFIX-av'
# The API and worker configuration (same for both; the worker also uses the platform role and clamd).
export NODE_ENV=production LOG_LEVEL=warn PORT='$API_PORT'
export DATABASE_URL='$(printf "$DB" estatepro_app "$APP_PW")' AUTH_DATABASE_URL='$(printf "$DB" estatepro_auth "$AUTH_PW")'
export PLATFORM_DATABASE_URL='$(printf "$DB" estatepro_platform "$PLATFORM_PW")'
export OIDC_ISSUER='http://127.0.0.1:$KC_PORT/realms/estatepro-demo' OIDC_AUDIENCE=estatepro-api-demo OIDC_PROVIDER=estatepro-demo-keycloak
export OIDC_JWKS_URL='http://127.0.0.1:$KC_PORT/realms/estatepro-demo/protocol/openid-connect/certs'
export KEY_PROVIDER=none GEOCODER_PROVIDER=none
export STORAGE_ENDPOINT='http://127.0.0.1:$S3_PORT' STORAGE_REGION=us-east-1 STORAGE_BUCKET=estatepro-demo-media STORAGE_FORCE_PATH_STYLE=true
export STORAGE_ACCESS_KEY_ID='$S3_KEY' STORAGE_SECRET_ACCESS_KEY='$S3_SECRET'
export CLAMAV_HOST=127.0.0.1 CLAMAV_PORT='$AV_PORT'
export DEMO_INTERNAL_HOSTS='127.0.0.1 localhost'
EOF
chmod 600 "$DIR/env"
# shellcheck disable=SC1091
. "$DIR/env"

for _ in $(seq 90); do curl -sf "$KC_URL/realms/estatepro-demo" >/dev/null && break; sleep 2; done
bash "$ROOT/identity/configure-realm.sh" >/dev/null
bash "$ROOT/identity/manage-users.sh" ensure | tail -1

for _ in $(seq 60); do code=$(curl -s -o /dev/null -w '%{http_code}' "$STORAGE_ENDPOINT/" || true); [[ "$code" =~ ^[234] ]] && break; sleep 2; done
for _ in $(seq 30); do echo "s3.bucket.create -name $STORAGE_BUCKET" | docker exec -i "$S3_CONTAINER" weed shell >/dev/null 2>&1 && break; sleep 2; done
echo "storage: bucket $STORAGE_BUCKET"

echo "bootstrap (first run)"; bash "$ROOT/sql/bootstrap.sh" apply | grep -cE "created$|provisioned$" | sed 's/^/  changes: /'

( cd "$APP_DIR/apps/api" && exec node dist/main.js > "$DIR/api.log" 2>&1 ) &
echo $! >> "$DIR/pids"
for _ in $(seq 60); do curl -sf "$API_URL/health" >/dev/null && break; sleep 1; done
curl -sf "$API_URL/health" >/dev/null || { echo "API did not start:"; tail -20 "$DIR/api.log"; exit 1; }
echo "API: $API_URL"

# clamd answers only once its signature database is loaded (about a minute).
for _ in $(seq 120); do grep -q PONG <<< "$(printf 'zPING\0' | nc -q1 127.0.0.1 "$AV_PORT" 2>/dev/null)" && break; sleep 3; done
grep -q PONG <<< "$(printf 'zPING\0' | nc -q1 127.0.0.1 "$AV_PORT")" || { echo "ClamAV did not answer"; docker logs --tail 20 "$AV_CONTAINER"; exit 1; }
( cd "$APP_DIR/apps/api" && exec node dist/worker/main.js > "$DIR/worker.log" 2>&1 ) &
echo $! >> "$DIR/pids"
sleep 2; kill -0 "$(tail -1 "$DIR/pids")" || { echo "worker did not start:"; tail -20 "$DIR/worker.log"; exit 1; }
echo "worker: running; ClamAV: $(printf 'zVERSION\0' | nc -q1 127.0.0.1 "$AV_PORT" | tr -d '\0')"
echo "stack ready: . $DIR/env"
