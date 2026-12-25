#!/usr/bin/env bash
# Step 4 verification on a fresh throwaway stack (tests/stack.sh): the UNMODIFIED EstatePro API
# and worker, the demo realm, PostgreSQL with every migration, SeaweedFS and ClamAV.
#   A. fail closed: unsafe outbound settings stop the seed before anything opens or is written
#   B. interrupted run: killed part-way, the window still closes; the next run completes it
#   C. idempotence: a further run changes nothing (exact counts before and after)
#   D. dataset, API rules, portals, invitations, outbound and financial checks (seed-checks.mjs)
#   E. seed and evaluator identities inside a window; nothing open after it
#   tests/test-seed.sh            (KEEP_STACK=1 keeps the stack for inspection)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STACK="${STACK:-$(mktemp -d)/stack}"
pass=0; fail=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
bad() { fail=$((fail + 1)); echo "FAIL $*"; }
cleanup() { [ "${KEEP_STACK:-}" = 1 ] || bash "$ROOT/tests/stack.sh" down "$STACK"; }
trap cleanup EXIT

bash "$ROOT/tests/stack.sh" up "$STACK"
# shellcheck disable=SC1091
. "$STACK/env"
q() { $DEMO_PSQL -X -At -v ON_ERROR_STOP=1 -c "$1"; }
seed_token() { # prints the HTTP status of a seeder-client password grant
  curl -s -o /dev/null -w '%{http_code}' "$KC_URL/realms/estatepro-demo/protocol/openid-connect/token" \
    --data-urlencode grant_type=password --data-urlencode client_id=estatepro-seeder \
    --data-urlencode "client_secret=$SEEDER_SECRET" --data-urlencode "username=$1" \
    --data-urlencode "password=$(cat "$SECRETS_DIR/$2")"
}
closed() { # the window is shut: seed memberships suspended, evaluator copy read-only, no seed sign-in
  [ "$(q "SELECT count(*) FROM company_memberships m JOIN users u ON u.id = m.user_id
          WHERE u.email IN ('seed.pm@example.com','seed.sales@example.com','seed.cashier@example.com','seed.settings@example.com','verify.evaluator@example.com')
          AND m.status = 'active'")" = 0 ] \
  && [ "$(q "SELECT status FROM companies WHERE slug = 'harbourline-demo-evaluator'")" = read_only ] \
  && [ "$(seed_token seed.pm@example.com seed_pm_password)" != 200 ] \
  && [ "$(seed_token seed.cashier@example.com seed_cashier_password)" != 200 ] \
  && [ "$(seed_token landlord.one@example.org seed_landlord1_password)" != 200 ] \
  && [ "$(seed_token tenant.one@example.org seed_tenant1_password)" != 200 ]
}
inventory() {
  q "SELECT (SELECT count(*) FROM contacts) || ' contacts, ' || (SELECT count(*) FROM properties) || ' properties, '
     || (SELECT count(*) FROM leases) || ' leases, ' || (SELECT count(*) FROM rent_charges) || ' charges, '
     || (SELECT count(*) FROM payments) || ' receipts, ' || (SELECT count(*) FROM payment_allocations) || ' allocations, '
     || (SELECT count(*) FROM maintenance_requests WHERE source <> 'planned') || ' work orders, '
     || (SELECT count(*) FROM documents) || ' documents, ' || (SELECT count(*) FROM invitations) || ' invitations, '
     || (SELECT count(*) FROM listings) || ' listings, ' || (SELECT count(*) FROM bank_accounts) || ' bank accounts, '
     || (SELECT count(*) FROM company_memberships) || ' memberships'"
}

echo "== A. fail closed on unsafe outbound settings"
unsafe="$STACK/unsafe.env"; cp "$STACK/env" "$unsafe"; echo "export GEOCODER_PROVIDER=mapbox" >> "$unsafe"
if bash "$ROOT/bin/seed-demo.sh" "$unsafe" > "$STACK/a.log" 2>&1; then bad "A1 seed refused with GEOCODER_PROVIDER=mapbox"; else ok "A1 seed refused with GEOCODER_PROVIDER=mapbox"; fi
grep -q "GEOCODER_PROVIDER" "$STACK/a.log" && ok "A2 the reason is reported" || bad "A2 the reason is reported"
[ "$(q 'SELECT count(*) FROM contacts')" = 0 ] && ok "A3 nothing was written" || bad "A3 nothing was written"
closed && ok "A4 the window never opened" || bad "A4 the window never opened"
echo "export SMTP_HOST=mail.example.com" > "$unsafe.2"; cat "$STACK/env" >> "$unsafe.2"
if bash "$ROOT/bin/seed-demo.sh" "$unsafe.2" > /dev/null 2>&1; then bad "A5 a mail setting is refused"; else ok "A5 a mail setting is refused"; fi

echo "== B. interrupted run, then recovery"
setsid bash "$ROOT/bin/seed-demo.sh" "$STACK/env" > "$STACK/b.log" 2>&1 &
pid=$!
for _ in $(seq 1 600); do
  [ "$(q "SELECT count(*) FROM leases WHERE status = 'active'")" -ge 1 ] && break
  kill -0 "$pid" 2>/dev/null || break; sleep 0.5
done
kill -TERM -- "-$pid" 2>/dev/null || true
wait "$pid" 2>/dev/null && rc=0 || rc=$?
[ "$rc" != 0 ] && ok "B1 the interrupted run reports failure (exit $rc)" || bad "B1 the interrupted run reports failure"
grep -q "seed: complete" "$STACK/b.log" && bad "B2 it did not claim completion" || ok "B2 it did not claim completion"
leases_mid="$(q "SELECT count(*) FROM leases WHERE status = 'active'")"
[ "$leases_mid" -ge 1 ] && [ "$leases_mid" -lt 6 ] && ok "B3 it stopped part-way ($leases_mid of 6 active leases)" || bad "B3 it stopped part-way ($leases_mid)"
closed && ok "B4 the window closed anyway: no seed access, evaluator copy read-only" || bad "B4 the window closed anyway"
if bash "$ROOT/bin/seed-demo.sh" "$STACK/env" > "$STACK/b2.log" 2>&1 && grep -q "seed: complete" "$STACK/b2.log"; then ok "B5 the next run completes the dataset"; else bad "B5 the next run completes the dataset"; tail -30 "$STACK/b2.log"; fi
closed && ok "B6 the window is closed after the completed run" || bad "B6 the window is closed after the completed run"

echo "== C. idempotence"
before="$(inventory)"
bash "$ROOT/bin/seed-demo.sh" "$STACK/env" > "$STACK/c.log" 2>&1 && ok "C1 a further run succeeds" || bad "C1 a further run succeeds"
after="$(inventory)"
[ "$before" = "$after" ] && ok "C2 nothing duplicated: $after" || bad "C2 nothing duplicated: $before -> $after"
grep -q "invitations captured: 0" "$STACK/c.log" && ok "C3 no invitation issued again" || bad "C3 no invitation issued again"

echo "== D. dataset, API, portals, invitations, outbound, finance"
node "$ROOT/tests/seed-checks.mjs" outside 2>&1 | grep -v '^\[agent-proxy\]' | tee "$STACK/d.log" | grep -v '^ok' || true
d="$(tail -1 "$STACK/d.log")"; echo "$d"
dp="$(sed -E 's/^outside: ([0-9]+) passed.*/\1/' <<< "$d")"; df="$(sed -E 's/.* ([0-9]+) failed.*/\1/' <<< "$d")"
pass=$((pass + dp)); fail=$((fail + df))

echo "== E. seed and evaluator identities inside a window"
bash "$ROOT/bin/reset-window.sh" run -- node "$ROOT/tests/seed-checks.mjs" window 2>&1 | grep -E '^(ok|FAIL|window:)' | tee "$STACK/e.log" | grep -v '^ok' || true
e="$(tail -1 "$STACK/e.log")"
ep="$(sed -E 's/^window: ([0-9]+) passed.*/\1/' <<< "$e")"; ef="$(sed -E 's/.* ([0-9]+) failed.*/\1/' <<< "$e")"
pass=$((pass + ep)); fail=$((fail + ef))
closed && ok "E1 after the window: no seed or portal sign-in through the seeder, memberships suspended" || bad "E1 after the window"
bash "$ROOT/sql/bootstrap.sh" check > /dev/null && ok "E2 roster consistency check passes" || bad "E2 roster consistency check passes"

echo "seed: $pass passed, $fail failed"
[ "$fail" = 0 ]
