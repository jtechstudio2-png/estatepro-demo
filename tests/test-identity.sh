#!/usr/bin/env bash
# Identity tests (step 2) against a throwaway Keycloak with the demo realm. Passwords are
# random, kept in a temporary directory and deleted on exit; nothing is written to git.
# Requires Docker, Node with Playwright, python3, openssl.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
NAME=estatepro-demo-identity-test
PORT="${PORT:-18082}"
BASE="http://127.0.0.1:$PORT"
REDIRECT=https://demo.example.test/auth/callback   # reserved .test placeholder: the test browser's request to it fails; the code is read from it
TOKEN_URL="$BASE/realms/estatepro-demo/protocol/openid-connect/token"
WORK="$(mktemp -d)"; chmod 700 "$WORK"
export SECRETS_DIR="$WORK/secrets"; mkdir -m 700 "$SECRETS_DIR"
ADMIN_PW="adm-$(openssl rand -hex 8)"; SEEDER="seed-$(openssl rand -hex 8)"
PASS=0; FAIL=0
cleanup() { docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$WORK"; }
trap cleanup EXIT
ok() { PASS=$((PASS + 1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
check() { local name="$1"; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }
sec() { cat "$SECRETS_DIR/$1"; }
mu() { bash "$ROOT/identity/manage-users.sh" "$@" 2>&1 | grep -v '^$' || true; }
# Seeder-client password grant; prints "token" or the error code.
seeder_grant() {
  curl -s -d grant_type=password -d client_id=estatepro-seeder -d "client_secret=$SEEDER" -d "username=$1" \
    --data-urlencode "password=$2" "$TOKEN_URL" | python3 -c "
import json,sys
t=sys.stdin.read()
try: d=json.loads(t); print('token' if 'access_token' in d else d.get('error','error'))
except Exception: print('denied' if 'Access denied' in t else 'error')"
}
browser() { node "$ROOT/tests/browser-login.cjs" "$BASE" "$@" 2>/dev/null; }
outcome() { python3 -c "import json,sys;print(json.loads(sys.stdin.read())['outcome'])"; }
refresh() { # refresh_token -> "token" or error code
  curl -s -d grant_type=refresh_token -d client_id=estatepro-web --data-urlencode "refresh_token=$1" "$TOKEN_URL" |
    python3 -c "import json,sys;d=json.load(sys.stdin);print('token' if 'access_token' in d else d.get('error'))"
}

for f in $(grep -v '^#' "$ROOT/identity/accounts.tsv" | cut -f4 | sort -u); do echo "Pw-$(openssl rand -hex 12)" > "$SECRETS_DIR/$f"; done

docker rm -f "$NAME" >/dev/null 2>&1 || true
docker run -d --name "$NAME" -p "127.0.0.1:$PORT:8080" -e KC_BOOTSTRAP_ADMIN_USERNAME=admin -e KC_BOOTSTRAP_ADMIN_PASSWORD="$ADMIN_PW" \
  -e DEMO_DOMAIN=demo.example.test -e SEEDER_CLIENT_SECRET="$SEEDER" \
  -v "$ROOT/identity/keycloak/realm-estatepro-demo.json:/opt/keycloak/data/import/realm.json:ro" \
  keycloak/keycloak:26.0.7 start-dev --import-realm >/dev/null
for _ in $(seq 90); do curl -sf "$BASE/realms/estatepro-demo" >/dev/null && break; sleep 2; done
export KC_EXEC="docker exec -i $NAME /opt/keycloak/bin/kcadm.sh" KC_ADMIN_PASSWORD="$ADMIN_PW"
bash "$ROOT/identity/configure-realm.sh" >/dev/null
. "$ROOT/identity/lib.sh"; kc_login
count_users() { kc get users -r estatepro-demo --limit 1000 | python3 -c "import json,sys;print(len(json.load(sys.stdin)))"; }
enabled() { kc get "users/$(kc_user_id "$1")" -r estatepro-demo | python3 -c "import json,sys;print(str(json.load(sys.stdin)['enabled']).lower())"; }

echo "== 1. Roster validation"
check "1a roster is valid" bash "$ROOT/identity/manage-users.sh" validate
sed 's/^demo.pm@example.com/demo.pm@realcompany.test/' "$ROOT/identity/accounts.tsv" > "$WORK/bad1.tsv"
check "1b non-fictional e-mail refused" bash -c "! ROSTER=$WORK/bad1.tsv bash $ROOT/identity/manage-users.sh validate 2>/dev/null"
sed 's/\tstaff-mfa\taccountant/\tstaff\taccountant/' "$ROOT/identity/accounts.tsv" > "$WORK/bad2.tsv"
check "1c MFA role without second factor refused" bash -c "! ROSTER=$WORK/bad2.tsv bash $ROOT/identity/manage-users.sh validate 2>/dev/null"
awk -F'\t' 'BEGIN{OFS="\t"} $1=="seed.pm@example.com"{$6="company_owner"} {print}' "$ROOT/identity/accounts.tsv" > "$WORK/bad3.tsv"
check "1d reset identity with an MFA role refused" bash -c "! ROSTER=$WORK/bad3.tsv bash $ROOT/identity/manage-users.sh validate 2>/dev/null"
awk -F'\t' 'BEGIN{OFS="\t"} $1=="landlord.one@example.org"{$5="portal"} {print}' "$ROOT/identity/accounts.tsv" > "$WORK/bad4.tsv"
check "1e landlord without a second factor refused" bash -c "! ROSTER=$WORK/bad4.tsv bash $ROOT/identity/manage-users.sh validate 2>/dev/null"

echo "== 2. Creation and idempotent synchronisation"
before="$(count_users)"
out="$(mu ensure)"; check "2a first ensure creates 15" grep -q "ensure: 15 created, 0 updated, 0 unchanged" <<<"$out"
out="$(mu ensure)"; check "2b second ensure changes nothing" grep -q "ensure: 0 created, 0 updated, 15 unchanged" <<<"$out"
check "2c no duplicates (user count +15)" test "$(count_users)" = "$((before + 15))"
check "2d seed identities created disabled" test "$(enabled seed.pm@example.com)" = false
check "2e staff created enabled" test "$(enabled demo.pm@example.com)" = true
check "2f owner must enrol an authenticator" bash -c "$KC_EXEC get users/$(kc_user_id presenter@example.com) -r estatepro-demo </dev/null | grep -q CONFIGURE_TOTP"
check "2g landlord must enrol an authenticator" bash -c "$KC_EXEC get users/$(kc_user_id landlord.one@example.org) -r estatepro-demo </dev/null | grep -q CONFIGURE_TOTP"
check "2h tenant has no authenticator step" bash -c "! $KC_EXEC get users/$(kc_user_id tenant.one@example.org) -r estatepro-demo </dev/null | grep -q CONFIGURE_TOTP"

echo "== 3. Drift is corrected, and only drift"
kc update "users/$(kc_user_id demo.pm@example.com)" -r estatepro-demo -s firstName=Tampered >/dev/null
kc update "users/$(kc_user_id seed.pm@example.com)" -r estatepro-demo -s enabled=true >/dev/null
kc add-roles -r estatepro-demo --uid "$(kc_user_id demo.agent1@example.com)" --rolename demo-seed >/dev/null
out="$(mu ensure)"
check "3a three accounts updated" grep -q "ensure: 0 created, 3 updated, 12 unchanged" <<<"$out"
check "3b seed account disabled again" test "$(enabled seed.pm@example.com)" = false
check "3c stray demo-seed role removed" bash -c "! $KC_EXEC get roles/demo-seed/users -r estatepro-demo --fields email </dev/null | grep -q demo.agent1"
out="$(mu ensure)"; check "3d then unchanged again" grep -q "0 updated, 15 unchanged" <<<"$out"

echo "== 4. Seed identities outside a reset (negative)"
check "4a disabled seed account cannot get a token" test "$(seeder_grant seed.pm@example.com "$(sec seed_pm_password)")" != token
check "4b disabled seed account cannot use the web app" test "$(browser seed.pm@example.com "$(sec seed_pm_password)" "$REDIRECT" | outcome)" = disabled

echo "== 5. seed run: enabled only while the reset runs"
inside="$(bash "$ROOT/identity/manage-users.sh" seed run -- bash -c "
  curl -s -d grant_type=password -d client_id=estatepro-seeder -d client_secret=$SEEDER -d username=seed.pm@example.com --data-urlencode password=$(sec seed_pm_password) $TOKEN_URL | grep -q access_token && echo seed-ok
  curl -s -d grant_type=password -d client_id=estatepro-seeder -d client_secret=$SEEDER -d username=landlord.one@example.org --data-urlencode password=$(sec seed_landlord1_password) $TOKEN_URL | grep -q access_token && echo portal-ok
  curl -s -d grant_type=password -d client_id=estatepro-seeder -d client_secret=$SEEDER -d username=tenant.one@example.org --data-urlencode password=$(sec seed_tenant1_password) $TOKEN_URL | grep -q access_token && echo tenant-ok
" 2>/dev/null)"
check "5a seed account gets a token during the reset" grep -q seed-ok <<<"$inside"
check "5b landlord can accept its invitation during the reset (authenticator step lifted)" grep -q portal-ok <<<"$inside"
check "5b2 tenant can accept its invitation during the reset" grep -q tenant-ok <<<"$inside"
check "5c seed account disabled after the reset" test "$(enabled seed.pm@example.com)" = false
check "5d portal identity refused by the seeder client after the reset" test "$(seeder_grant landlord.one@example.org "$(sec seed_landlord1_password)")" = denied
check "5e tenant can use the web app after the reset" test "$(browser tenant.one@example.org "$(sec seed_tenant1_password)" "$REDIRECT" | outcome)" = signed_in
check "5e2 landlord must enrol an authenticator again after the reset" bash -c "$KC_EXEC get users/$(kc_user_id landlord.one@example.org) -r estatepro-demo </dev/null | grep -q CONFIGURE_TOTP"
set +e; bash "$ROOT/identity/manage-users.sh" seed run -- bash -c 'exit 7' >/dev/null 2>&1; code=$?; set -e
check "5f a failing reset keeps its exit code" test "$code" = 7
check "5g and still disables the seed accounts" test "$(enabled seed.pm@example.com)" = false
bash "$ROOT/identity/manage-users.sh" seed run -- sleep 60 >/dev/null 2>&1 & runner=$!
for _ in $(seq 30); do [ "$(enabled seed.pm@example.com)" = true ] && break; sleep 1; done
kill -TERM "$runner"; wait "$runner" 2>/dev/null || true
check "5h an interrupted reset still disables the seed accounts" test "$(enabled seed.pm@example.com)" = false

echo "== 6. Client and role restrictions (negative)"
check "6a staff password refused by the seeder client" test "$(seeder_grant demo.pm@example.com "$(sec demo_pm_password)")" = denied
admin_cli="$(curl -s -d grant_type=password -d client_id=admin-cli -d username=demo.pm@example.com --data-urlencode "password=$(sec demo_pm_password)" "$TOKEN_URL" | python3 -c "import json,sys;d=json.load(sys.stdin);print('token' if 'access_token' in d else d.get('error'))")"
check "6b no password grant through admin-cli" test "$admin_cli" != token
bash "$ROOT/identity/manage-users.sh" seed enable >/dev/null 2>&1
check "6c enabled seed account refused by the web app" test "$(browser seed.pm@example.com "$(sec seed_pm_password)" "$REDIRECT" | outcome)" = denied
bash "$ROOT/identity/manage-users.sh" seed disable >/dev/null 2>&1
check "6d wrong password refused" test "$(browser demo.pm@example.com wrong-password-123 "$REDIRECT" | outcome)" = invalid

echo "== 7. Password rotation"
session="$(browser demo.pm@example.com "$(sec demo_pm_password)" "$REDIRECT")"
old_refresh="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['tokens']['refresh_token'])" "$session")"
old_pw="$(sec demo_pm_password)"; echo "Pw-$(openssl rand -hex 12)" > "$SECRETS_DIR/demo_pm_password"
out="$(mu rotate-passwords demo.pm@example.com)"
check "7a rotation reported" grep -q "rotated  demo.pm@example.com" <<<"$out"
check "7b rotation touched only that account" test "$(grep -c '^rotated' <<<"$out")" = 1
check "7c existing session's refresh token revoked" test "$(refresh "$old_refresh")" = invalid_grant
check "7d old password refused" test "$(browser demo.pm@example.com "$old_pw" "$REDIRECT" | outcome)" = invalid
check "7e new password accepted" test "$(browser demo.pm@example.com "$(sec demo_pm_password)" "$REDIRECT" | outcome)" = signed_in
out="$(mu rotate-passwords demo.pm@example.com)"
check "7f rotating again with the same secret is reported unchanged" grep -q "unchanged demo.pm@example.com" <<<"$out"
out="$(mu ensure)"; check "7g ensure never resets passwords" grep -q "0 updated, 15 unchanged" <<<"$out"

echo "== 8. Evaluators: 14-day expiry, revocation"
check "8a more than 14 days refused" bash -c "! bash $ROOT/identity/manage-users.sh evaluator-add eval.one@example.net 'Eval One' 15 >/dev/null 2>&1"
check "8b a fixed demo identity cannot be an evaluator" bash -c "! bash $ROOT/identity/manage-users.sh evaluator-add demo.pm@example.com X 14 >/dev/null 2>&1"
out="$(mu evaluator-add eval.one@example.net "Eval One")"
temp="$(sed -n 's/^Temporary password.*: //p' <<<"$out")"
check "8c evaluator created with a 14-day expiry" bash -c "grep -q \"access ends $(date -u -d '+14 days' +%Y-%m-%d)\" <<<'$out'"
newpw="Ev-$(openssl rand -hex 12)"
first="$(browser eval.one@example.net "$temp" "$REDIRECT" "$newpw")"
check "8d first sign-in forces a new password, then signs in" test "$(outcome <<<"$first")" = signed_in
eval_refresh="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['tokens']['refresh_token'])" "$first")"
eval_access="$(python3 -c "import json,sys;print(json.loads(sys.argv[1])['tokens']['access_token'])" "$first")"
check "8e temporary password no longer works" test "$(browser eval.one@example.net "$temp" "$REDIRECT" | outcome)" = invalid
check "8f listed as active" bash -c "bash $ROOT/identity/manage-users.sh evaluators-active 2>/dev/null | grep -q eval.one@example.net"
check "8g evaluator refused by the seeder client" test "$(seeder_grant eval.one@example.net "$newpw")" = denied
kc update "users/$(kc_user_id eval.one@example.net)" -r estatepro-demo -s "attributes.evaluator_expires_at=$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)" >/dev/null
check "8h no longer listed as active once the expiry passes" bash -c "! bash $ROOT/identity/manage-users.sh evaluators-active 2>/dev/null | grep -q eval.one@example.net"
out="$(mu evaluators-expire)"
check "8i expiry job disables the account" grep -q "disabled eval.one@example.net" <<<"$out"
check "8j refresh token revoked at expiry" test "$(refresh "$eval_refresh")" = invalid_grant
check "8k expired evaluator cannot sign in" test "$(browser eval.one@example.net "$newpw" "$REDIRECT" | outcome)" = disabled
out="$(mu evaluators-expire)"; check "8l expiry job is idempotent" bash -c "! grep -q disabled <<<'$out'"
remaining="$(python3 -c "
import json,sys,base64,time
p=sys.argv[1].split('.')[1]; p+='='*(-len(p)%4); c=json.loads(base64.urlsafe_b64decode(p))
print(c['exp']-c['iat'])" "$eval_access")"
check "8m an access token issued before expiry lives at most 300 s (documented limit)" test "$remaining" -le 300
mu evaluator-renew eval.one@example.net 3 >/dev/null
check "8n renewal re-enables" test "$(enabled eval.one@example.net)" = true
mu evaluator-remove eval.one@example.net >/dev/null
check "8o removal deletes the account" test -z "$(kc_user_id eval.one@example.net)"

echo "== 9. No secrets in the repository"
check "9a roster holds secret file names, not values" bash -c "! grep -v '^#' $ROOT/identity/accounts.tsv | cut -f4 | grep -qvE '^[a-z0-9_]+$'"
if docker image inspect zricethezav/gitleaks:v8.21.2 >/dev/null 2>&1 || docker pull -q zricethezav/gitleaks:v8.21.2 >/dev/null 2>&1; then
  check "9b gitleaks finds no secrets in the working tree or history" \
    docker run --rm -v "$ROOT:/repo:ro" zricethezav/gitleaks:v8.21.2 detect --source /repo --no-banner --redact -v
else
  bad "9b gitleaks image unavailable"
fi

echo "== $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
