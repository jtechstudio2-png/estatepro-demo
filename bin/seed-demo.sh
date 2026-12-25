#!/usr/bin/env bash
# Seeds the fictional demonstration dataset (seed/dataset.mjs) into both demo companies.
#   seed-demo.sh API_ENV_FILE
# API_ENV_FILE is the settings file the EstatePro API and worker run with; the outbound guard
# checks it before anything is written (fail closed). Environment as for bootstrap.sh and
# manage-users.sh, plus API_URL, KC_URL, SEEDER_SECRET, SECRETS_DIR, CAPTURE_DIR, APP_DB_URL
# (the estatepro_app runtime role) and APP_DIR.
#
# Order:
#   1. outbound guard (settings and build), 2. bootstrap apply (roles, roster, the fictional
#   bank account; this closes any open window), then INSIDE the reset window:
#   3. outbound guard again with the database, 4. staff-side data and portal invitations
#   through the API, 5. invitations delivered to the local capture (never sent),
#   6. portal users accept them and use the portals, 7. evaluator copy read-only,
#   8. outbound guard (nothing delivered), 9. consistency check.
# The window closes whatever happens (reset-window.sh), so a failed run leaves no seed access
# open. Every step is idempotent: running again completes a run that stopped part-way.
set -euo pipefail
: "${DEMO_PSQL:?DEMO_PSQL must be set (psql as the database superuser, connected to the demo database)}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_DIR="${APP_DIR:-$ROOT/../estatepro-master-development}"
export APP_DIR

if [ "${1:-}" = --inside ]; then
  env_file="$2"
  [ "${RESET_WINDOW:-}" = true ] || { echo "seed-demo.sh --inside runs only inside reset-window.sh" >&2; exit 1; }
  bash "$ROOT/bin/outbound-guard.sh" "$env_file"
  read -r -a companies <<< "$($DEMO_PSQL -X -At -v ON_ERROR_STOP=1 -c \
    "SELECT string_agg(id::text, ' ' ORDER BY slug) FROM companies WHERE slug IN ('harbourline-demo', 'harbourline-demo-evaluator')")"
  [ "${#companies[@]}" = 2 ] || { echo "seed: the two demo companies were not found" >&2; exit 1; }
  node "$ROOT/seed/seed.mjs" data "${companies[@]}"
  DATABASE_URL="$APP_DB_URL" API_DIST="$APP_DIR/apps/api/dist" node "$ROOT/bin/deliver-invitations.mjs" "${companies[@]}"
  node "$ROOT/seed/seed.mjs" portal "${companies[@]}"
  bash "$ROOT/sql/bootstrap.sh" finish
  bash "$ROOT/bin/outbound-guard.sh" "$env_file"
  bash "$ROOT/sql/bootstrap.sh" check
  echo "seed: complete"
  exit 0
fi

[ -f "${1:-}" ] || { echo "usage: seed-demo.sh API_ENV_FILE" >&2; exit 2; }
env_file="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
# Fail closed before any identity is enabled or any record written.
DEMO_PSQL='' bash "$ROOT/bin/outbound-guard.sh" "$env_file"
bash "$ROOT/sql/bootstrap.sh" apply
exec bash "$ROOT/bin/reset-window.sh" run -- bash "$ROOT/bin/seed-demo.sh" --inside "$env_file"
