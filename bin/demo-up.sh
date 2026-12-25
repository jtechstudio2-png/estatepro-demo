#!/usr/bin/env bash
# Brings up the demo stack on this machine, in order, failing at the first problem:
#   1. database, migrations (one-shot), Keycloak (realm import), storage, scanner, egress proxy
#   2. Keycloak post-import configuration and the demo accounts (identity/)
#   3. the storage bucket
#   4. companies, roles and roster (sql/bootstrap.sh apply; the reset window stays closed)
#   5. API and worker (each runs the outbound guard before it starts: fail closed), web, nginx
# Needs build/ from bin/demo-init.sh and images from bin/demo-build.sh. Seeding is separate:
#   . bin/demo-env.sh && bin/seed-demo.sh --compose
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/bin/demo-env.sh"
[ -f "$DEMO_BUILD_DIR/compose.env" ] || { echo "run bin/demo-init.sh first" >&2; exit 1; }
step() { echo "== $*"; }

step "1. database, migrations, identity, storage, scanner, egress proxy"
$COMPOSE up -d --wait postgres keycloak seaweedfs clamav egress
$COMPOSE logs migrate | grep -E "migrate:" | tail -1

step "2. Keycloak configuration and demo accounts"
bash "$ROOT/identity/configure-realm.sh" >/dev/null
bash "$ROOT/identity/manage-users.sh" ensure | tail -1

step "3. storage bucket"
created=no
for _ in $(seq 40); do   # weed shell exits 0 even when the master is not ready yet: check the listing
  echo "s3.bucket.create -name estatepro-demo-media" | $COMPOSE exec -T seaweedfs weed shell >/dev/null 2>&1 || true
  grep -q estatepro-demo-media <<< "$(echo "s3.bucket.list" | $COMPOSE exec -T seaweedfs weed shell 2>/dev/null)" && { created=yes; break; }
  sleep 3
done
[ "$created" = yes ] || { echo "bucket not created" >&2; exit 1; }

step "4. companies, roles, roster"
bash "$ROOT/sql/bootstrap.sh" apply | tail -2

step "5. API and worker (outbound guard at start-up), web, nginx"
if ! $COMPOSE up -d --wait api worker web nginx; then
  echo "start-up failed; recent API and worker output:" >&2
  $COMPOSE logs --tail 20 api worker >&2 || true
  exit 1
fi
$COMPOSE ps --format '{{.Service}}: {{.State}} {{.Health}}'
env_value() { grep "^$1=" "$DEMO_BUILD_DIR/compose.env" | cut -d= -f2; }
echo "up: https://$(env_value DEMO_HOST)$(env_value PORT_SUFFIX)"
