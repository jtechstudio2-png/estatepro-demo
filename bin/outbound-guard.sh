#!/usr/bin/env bash
# Outbound communication guard: run before every seed or reset, and before starting the
# demo API or worker. It FAILS CLOSED: any check it cannot complete, or any finding, exits
# non-zero and the caller must not continue.
#
# What it proves for the configuration in the environment (the API/worker settings):
#   1. no setting enables an external provider: geocoder off, no key service, nothing that
#      names a mail, SMS, webhook or payment service;
#   2. every service the application connects to is internal (DEMO_INTERNAL_HOSTS): its
#      database, Keycloak's key set (JWKS), object storage and the malware scanner;
#   3. the application build can open network connections only from the reviewed modules
#      listed below. A new release that adds any other network client (for example the
#      Phase 12 message delivery) makes this guard fail until the demo is reviewed again;
#   4. (with DEMO_PSQL) the demo database has no webhook endpoints, message, notification
#      or webhook deliveries, payouts or statements, and no outbox event was ever published.
# Network isolation of the containers is enforced by deploy/compose.yaml (internal networks).
#   outbound-guard.sh ENV_FILE   the exact settings file the API and worker are started with
#                                (shell syntax); nothing else from the caller's environment is read
#   outbound-guard.sh --delivered-only   check 4 alone (DEMO_PSQL required)
#   API_DIST   application build (default $APP_DIR/apps/api/dist); DEMO_PSQL as for bootstrap.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
delivered_check() { # needs DEMO_PSQL; reports through problem()
  counts="$($DEMO_PSQL -X -At -v ON_ERROR_STOP=1 -c "
    SELECT 'webhook_endpoints', count(*) FROM webhook_endpoints UNION ALL
    SELECT 'webhook_deliveries', count(*) FROM webhook_deliveries UNION ALL
    SELECT 'message_deliveries', count(*) FROM message_deliveries UNION ALL
    SELECT 'notifications', count(*) FROM notifications UNION ALL
    SELECT 'payouts', count(*) FROM payouts UNION ALL
    SELECT 'statements', count(*) FROM statements UNION ALL
    SELECT 'published outbox events', count(*) FROM outbox_events WHERE published_at IS NOT NULL")" \
    || { echo "outbound guard: the database checks could not run" >&2; exit 1; }
  while IFS='|' read -r what n; do
    [ "$n" = 0 ] || problem "$what: $n row(s); nothing may be delivered, paid out or published from the demo"
  done <<< "$counts"
}
# --delivered-only: only check 4, for a deployment where checks 1-3 run inside the API and
# worker containers at start-up (deploy/entrypoint.sh).
if [ "${1:-}" = --delivered-only ]; then
  : "${DEMO_PSQL:?DEMO_PSQL must be set}"
  fail=0; problem() { echo "outbound guard: $*" >&2; fail=1; }
  delivered_check
  [ "$fail" = 0 ] || { echo "outbound guard: FAILED (fail closed)" >&2; exit 1; }
  echo "outbound guard: nothing delivered, paid out or published"; exit 0
fi
if [ -z "${OUTBOUND_GUARD_CLEAN:-}" ]; then
  [ -f "${1:-}" ] || { echo "usage: $0 ENV_FILE (the API and worker settings)" >&2; exit 2; }
  APP_DIR="${APP_DIR:-$ROOT/../estatepro-master-development}"
  # Re-run with only the settings file, so the caller's own variables cannot hide or add anything.
  exec env -i PATH="$PATH" HOME="${HOME:-/}" OUTBOUND_GUARD_CLEAN=1 GUARD_ENV_FILE="$1" \
    API_DIST="${API_DIST:-$APP_DIR/apps/api/dist}" DEMO_PSQL="${DEMO_PSQL:-}" \
    PGHOST="${PGHOST:-}" PGPORT="${PGPORT:-}" PGUSER="${PGUSER:-}" PGPASSWORD="${PGPASSWORD:-}" \
    bash "$0"
fi
guard_psql="$DEMO_PSQL"; guard_dist="$API_DIST"
guard_pg=("${PGHOST:-}" "${PGPORT:-}" "${PGUSER:-}" "${PGPASSWORD:-}")
# shellcheck disable=SC1090
. "$GUARD_ENV_FILE"
API_DIST="$guard_dist"; DEMO_PSQL="$guard_psql"
unset PGHOST PGPORT PGUSER PGPASSWORD DEMO_ROOT APP_DIR STACK_DIR TEST_DB SECRETS_DIR CAPTURE_DIR KC_URL KC_CONTAINER \
  SEEDER_SECRET KC_EXEC KC_ADMIN_PASSWORD PROVISION_CMD API_URL APP_DB_URL S3_CONTAINER AV_CONTAINER 2>/dev/null || true
if [ -n "$guard_psql" ]; then export PGHOST="${guard_pg[0]}" PGPORT="${guard_pg[1]}" PGUSER="${guard_pg[2]}" PGPASSWORD="${guard_pg[3]}"; fi
fail=0
problem() { echo "outbound guard: $*" >&2; fail=1; }

[ -d "$API_DIST" ] || { echo "outbound guard: no application build at $API_DIST" >&2; exit 1; }
[ -n "${DEMO_INTERNAL_HOSTS:-}" ] || { echo "outbound guard: DEMO_INTERNAL_HOSTS is not set" >&2; exit 1; }

# 1. Providers.
[ "${GEOCODER_PROVIDER:-}" = none ] || problem "GEOCODER_PROVIDER must be none (is '${GEOCODER_PROVIDER:-unset}')"
[ -z "${MAPBOX_ACCESS_TOKEN:-}" ] || problem "MAPBOX_ACCESS_TOKEN must not be set"
case "${KEY_PROVIDER:-}" in none|local) ;; *) problem "KEY_PROVIDER must be none or local (is '${KEY_PROVIDER:-unset}')" ;; esac
while IFS='=' read -r name _; do
  case "$name" in
    *SMTP*|*MAIL*|*SMS*|*TWILIO*|*SENDGRID*|*WEBHOOK*|*PAYSTACK*|*FLUTTERWAVE*|*STRIPE*|*MOMO*|*PUSH_*|*WHATSAPP*)
      problem "setting $name names an outbound service" ;;
  esac
done < <(env | grep -vE '^(OUTBOUND_GUARD_CLEAN|GUARD_ENV_FILE|API_DIST|DEMO_PSQL|PG[A-Z]*)=')

# 2. Every connection target is internal. An unset STORAGE_ENDPOINT would mean Amazon S3.
[ -n "${STORAGE_ENDPOINT:-}" ] || problem "STORAGE_ENDPOINT must be set (unset means Amazon S3)"
[ -n "${CLAMAV_HOST:-}" ] || problem "CLAMAV_HOST must be set"
hosts="$(node -e '
for (const name of ["DATABASE_URL", "AUTH_DATABASE_URL", "PLATFORM_DATABASE_URL", "OIDC_JWKS_URL", "STORAGE_ENDPOINT"]) {
  const value = process.env[name];
  if (value) { let host = "?"; try { host = new URL(value).hostname || "?"; } catch {} console.log(name, host); }
}
if (process.env.CLAMAV_HOST) console.log("CLAMAV_HOST", process.env.CLAMAV_HOST);
')"
while read -r name host; do
  [ -n "$name" ] || continue
  case " $DEMO_INTERNAL_HOSTS " in *" $host "*) ;; *) problem "$name points to $host, which is not an internal demo host" ;; esac
done <<< "$hosts"

# 3. Network clients in the build: exactly the reviewed modules.
reviewed="auth/token-verifier.service.js database/database.module.js location/geocoder.js media/scanner.js media/storage.js privacy/erasure-ledger.js"
found="$(cd "$API_DIST" && grep -rlE "(from|import|require\\() *['\"](node:)?(net|tls|http|https|http2|dgram|dns)['\"]|\\bfetch\\(|fetch *=|(from|import|require\\() *['\"](pg|jose|undici|axios|got|node-fetch|ws|socket\\.io-client|amqplib|kafkajs|ioredis|nodemailer|twilio|mailgun\\.js|@sendgrid/[a-z-]+|@aws-sdk/[a-z0-9-]+)['\"]" --include=*.js . \
  | grep -v '^\./openapi/' | sed 's#^\./##' | sort)" || true
for file in $found; do
  case " $reviewed " in *" $file "*) ;; *) problem "build module $file can open network connections and has not been reviewed for the demo" ;; esac
done
grep -qE "(from|require\\() *['\"](nodemailer|twilio|mailgun\\.js|@sendgrid/|@aws-sdk/client-(ses|sns|sqs|kms))" -r "$API_DIST" --include=*.js 2>/dev/null \
  && problem "the build imports a mail, SMS, queue or key-service client"
[ -z "$found" ] && problem "no network modules found: the build at $API_DIST is not what was reviewed"

# 4. Nothing was ever delivered from the demo database.
if [ -n "${DEMO_PSQL:-}" ]; then
  delivered_check
fi

if [ "$fail" != 0 ]; then echo "outbound guard: FAILED (fail closed: do not seed or start the demo)" >&2; exit 1; fi
echo "outbound guard: passed (no external provider, internal hosts only, reviewed network modules only${DEMO_PSQL:+, nothing delivered})"
