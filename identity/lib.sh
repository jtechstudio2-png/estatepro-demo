#!/usr/bin/env bash
# Shared helpers for the identity scripts. Runs Keycloak's admin CLI inside the Keycloak
# container, against the container's local port (the admin API is never exposed through
# nginx).
#   KC_EXEC    command prefix that runs kcadm.sh
#              default: docker compose ... exec -T keycloak /opt/keycloak/bin/kcadm.sh
#   KC_ADMIN_PASSWORD (or KC_ADMIN_PASSWORD_FILE, default
#              /etc/estatepro-demo/secrets/keycloak_admin_password)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KC_EXEC="${KC_EXEC:-docker compose -f $ROOT/deploy/compose.yaml --env-file $ROOT/build/compose.env exec -T keycloak /opt/keycloak/bin/kcadm.sh}"
KC_ADMIN_USER="${KC_ADMIN_USER:-admin}"
KC_ADMIN_PASSWORD_FILE="${KC_ADMIN_PASSWORD_FILE:-/etc/estatepro-demo/secrets/keycloak_admin_password}"

# stdin from /dev/null: the admin CLI would otherwise consume the input of the loops
# that call it (no caller feeds it input).
kc() { $KC_EXEC "$@" </dev/null; }

kc_login() {
  local pw
  pw="${KC_ADMIN_PASSWORD:-$(cat "$KC_ADMIN_PASSWORD_FILE")}"
  kc config credentials --server http://localhost:8080 --realm master --user "$KC_ADMIN_USER" --password "$pw" >/dev/null 2>&1
}

kc_user_id() { # email -> id (empty if absent)
  kc get users -r estatepro-demo -q "email=$1" -q exact=true --fields id --format csv --noquotes 2>/dev/null | head -n1
}
