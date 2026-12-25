# shellcheck shell=bash
# Operator environment for the Compose stack. Source it on the demo machine:
#   . bin/demo-env.sh
# Every operator task then runs inside the stack: the identity scripts through Keycloak's
# admin CLI in its container (the admin console is never exposed), SQL through psql in the
# database container, and Node tools in the one-off "tools" container on the internal
# networks. Nothing here holds a secret value; it only names files in build/.
DEMO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export DEMO_ROOT
DEMO_BUILD_DIR="${DEMO_BUILD_DIR:-$DEMO_ROOT/build}"
export DEMO_BUILD_DIR
export COMPOSE="docker compose -f $DEMO_ROOT/deploy/compose.yaml --env-file $DEMO_BUILD_DIR/compose.env"
export KC_EXEC="$COMPOSE exec -T keycloak /opt/keycloak/bin/kcadm.sh"
export KC_ADMIN_PASSWORD_FILE="$DEMO_BUILD_DIR/secrets/keycloak_admin_password"
export SECRETS_DIR="$DEMO_BUILD_DIR/secrets/accounts"
export DEMO_PSQL="$COMPOSE exec -T postgres psql -U postgres -d estatepro_demo"
export PROVISION_CMD="$COMPOSE run --rm -T tools node dist/cli/provision-company.js"
export DEMO_NODE="$COMPOSE run --rm -T tools node"
# The API container's own start-up check, with its real settings and secrets.
export GUARD_CMD="$COMPOSE run --rm --no-deps -T api true"
