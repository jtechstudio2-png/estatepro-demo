#!/usr/bin/env bash
# Tests the demo realm in a throwaway Keycloak container (no secrets, no network beyond
# loopback): import, post-import configuration (run twice: idempotent), then the tokens the
# EstatePro API needs.
#   1. seeder client, password grant (demo-seed identity): aud estatepro-api-demo, email, email_verified true
#   2. browser sign-in enrolling TOTP, then a second sign-in with it: amr ["pwd","otp"]
#      and auth_time present (owner, office admin and accountant need a second factor)
# Requires Docker; step 2 also requires Node with Playwright (skipped if absent).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME=estatepro-demo-realm-test
PORT="${PORT:-18080}"
ADMIN_PW="test-admin-$(openssl rand -hex 6)"
SEEDER_SECRET="test-seeder-$(openssl rand -hex 6)"
PW="Test-password-$(openssl rand -hex 6)"
DOMAIN=demo.example.test
fail() { echo "FAIL: $*" >&2; exit 1; }

docker rm -f "$NAME" >/dev/null 2>&1 || true
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true' EXIT
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:8080" \
  -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PW" \
  -e DEMO_DOMAIN="$DOMAIN" -e SEEDER_CLIENT_SECRET="$SEEDER_SECRET" \
  -v "$ROOT/identity/keycloak/realm-estatepro-demo.json:/opt/keycloak/data/import/realm.json:ro" \
  keycloak/keycloak:26.0.7 start-dev --import-realm >/dev/null
for _ in $(seq 90); do
  curl -sf "http://127.0.0.1:$PORT/realms/estatepro-demo/.well-known/openid-configuration" >/dev/null && break; sleep 2
done
grep -q "Referenced client scope" <<< "$(docker logs "$NAME" 2>&1)" && fail "import skipped built-in client scopes"

export KC_EXEC="docker exec $NAME /opt/keycloak/bin/kcadm.sh" KC_ADMIN_PASSWORD="$ADMIN_PW"
bash "$ROOT/identity/configure-realm.sh"
bash "$ROOT/identity/configure-realm.sh" >/dev/null   # idempotent
. "$ROOT/identity/lib.sh"; kc_login
configs="$(kc get authentication/flows/browser-amr/executions -r estatepro-demo | python3 -c "import json,sys;print(sum(1 for e in json.load(sys.stdin) if e.get('providerId') in ('auth-username-password-form','auth-otp-form') and e.get('authenticationConfig')))")"
[ "$configs" = 2 ] || fail "expected amr configs on the password and one-time-code steps, found $configs"

new_user() { kc create users -r estatepro-demo -s "username=$1" -s "email=$1" -s firstName=Test -s lastName=User \
  -s emailVerified=true -s enabled=true -s "requiredActions=$2" >/dev/null 2>&1
  kc set-password -r estatepro-demo --username "$1" --new-password "$PW" >/dev/null 2>&1; }

new_user seed.test@example.com '[]'
kc add-roles -r estatepro-demo --uusername seed.test@example.com --rolename demo-seed   # the seeder client accepts only demo-seed
token="$(curl -s -d grant_type=password -d client_id=estatepro-seeder -d "client_secret=$SEEDER_SECRET" \
  -d username=seed.test@example.com --data-urlencode "password=$PW" -d scope=openid \
  "http://127.0.0.1:$PORT/realms/estatepro-demo/protocol/openid-connect/token" | python3 -c "import json,sys;print(json.load(sys.stdin).get('access_token',''))")"
[ -n "$token" ] || fail "seeder password grant refused"
echo "$token" | cut -d. -f2 | python3 -c "
import sys,base64,json
s=sys.stdin.read().strip(); s+='='*(-len(s)%4); c=json.loads(base64.urlsafe_b64decode(s))
assert c.get('aud')=='estatepro-api-demo', c.get('aud')
assert c.get('email')=='seed.test@example.com' and c.get('email_verified') is True
print('PASS 1: seeder token: aud estatepro-api-demo, email, email_verified true')"

if node -e "require('playwright')" 2>/dev/null; then
  new_user mfa.test@example.com '["CONFIGURE_TOTP"]'
  result="$(node "$ROOT/tests/realm-mfa.cjs" "http://127.0.0.1:$PORT" mfa.test@example.com "$PW" "https://$DOMAIN/auth/callback")"
  echo "$result" | python3 -c "
import json,sys
r=json.load(sys.stdin); e,w=r['enrolment'],r['withAuthenticator']
assert w['aud']=='estatepro-api-demo' and w['email_verified'] is True
assert 'otp' in w['amr'] and 'pwd' in w['amr'], w['amr']
assert isinstance(w['auth_time'], int)
print('PASS 2: sign-in with authenticator: amr', w['amr'], '(enrolment sign-in:', e['amr'], ')')"
else
  echo "SKIP 2: Playwright not available"
fi
echo "Realm test passed."
