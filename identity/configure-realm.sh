#!/usr/bin/env bash
# Post-import configuration of the demo realm: things a realm file cannot express without
# replacing Keycloak's built-in flows (an import that lists flows or client scopes stops
# Keycloak creating its built-in ones). Idempotent: run it after every start.
#
#  1. browser-amr: a copy of the built-in browser flow whose password and one-time-code
#     steps carry Authentication Method References ("pwd", "otp"), so tokens show a second
#     factor in "amr" (the EstatePro API requires one for owner, office admin and
#     accountant roles). Bound as the realm's browser flow.
#  2. Realm role "demo-seed" for the seed and verification identities.
#  3. seed-direct-grant: a copy of the built-in direct-grant flow that refuses anyone
#     WITHOUT demo-seed. Bound to the estatepro-seeder client only, so a staff, portal or
#     evaluator password can never be turned into a token through it (its password grant
#     has no second factor). Its one-time-code step is disabled: during a reset window the
#     portal identities hold demo-seed so that the reset can accept their invitations, and a
#     landlord who has enrolled an authenticator would otherwise be refused. Its tokens say
#     amr "pwd" only, so EstatePro still refuses them everything that needs a second factor
#     (the whole landlord portal, approvals, owner and accountant work).
#  4. browser-amr refuses anyone WITH demo-seed: seed identities cannot use the web app.
#  5. Password grants switched off on every other client of the realm (Keycloak's built-in
#     admin-cli accepts them by default).
#  6. User-profile attribute "evaluator_expires_at" (ISO 8601 UTC), visible to and editable
#     by administrators only. Keycloak 26 silently drops attributes its user profile does
#     not declare, which would leave evaluators without an expiry.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
kc_login
R=estatepro-demo

flows() { kc get authentication/flows -r "$R" --fields alias,id --format csv --noquotes; }
flow_id() { flows | awk -F, -v a="$1" '$1==a{print $2}'; }
enc() { python3 -c "import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))" "$1"; }
executions() { kc get "authentication/flows/$(enc "$1")/executions" -r "$R"; }
# Field of the first execution in flow $1 matching key $2 == value $3.
exec_field() {
  executions "$1" | python3 -c "
import json,sys
for e in json.load(sys.stdin):
    if e.get(sys.argv[1])==sys.argv[2]: print(e.get(sys.argv[3]) or ''); break" "$2" "$3" "$4"
}
set_requirement() { # flow execution-id requirement
  kc update "authentication/flows/$(enc "$1")/executions" -r "$R" -b "{\"id\":\"$2\",\"requirement\":\"$3\"}" >/dev/null
}
copy_flow() { # built-in new
  [ -n "$(flow_id "$2")" ] || kc create "authentication/flows/$(enc "$1")/copy" -r "$R" -s "newName=$2" >/dev/null 2>&1
}

# A conditional sub-flow in flow $1, placed right after the execution whose providerId is
# $3: "if the user has (or, with negate, lacks) realm role demo-seed, deny access".
role_gate() { # parent sub-alias after-provider negate
  local parent="$1" sub="$2" after="$3" negate="$4" sid cond deny
  if [ -z "$(exec_field "$parent" displayName "$sub" id)" ]; then
    kc create "authentication/flows/$(enc "$parent")/executions/flow" -r "$R" -s "alias=$sub" -s type=basic-flow \
      -s provider=registration-page-form -s "description=demo-seed role gate" >/dev/null 2>&1
  fi
  sid="$(exec_field "$parent" displayName "$sub" id)"
  set_requirement "$parent" "$sid" CONDITIONAL
  # Move the gate down until it sits after the step that identifies the user.
  for _ in 1 2 3 4 5; do
    order="$(executions "$parent" | python3 -c "
import json,sys
top=[e for e in json.load(sys.stdin) if e.get('level')==0]
names=[(e.get('providerId') or e.get('displayName')) for e in top]
print(names.index(sys.argv[1]) - names.index(sys.argv[2]))" "$sub" "$after")"
    [ "$order" -gt 0 ] && break
    kc create "authentication/executions/$sid/lower-priority" -r "$R" >/dev/null 2>&1
  done
  cond="$(exec_field "$sub" providerId conditional-user-role id)"
  if [ -z "$cond" ]; then
    kc create "authentication/flows/$(enc "$sub")/executions/execution" -r "$R" -s provider=conditional-user-role >/dev/null 2>&1
    cond="$(exec_field "$sub" providerId conditional-user-role id)"
  fi
  deny="$(exec_field "$sub" providerId deny-access-authenticator id)"
  if [ -z "$deny" ]; then
    kc create "authentication/flows/$(enc "$sub")/executions/execution" -r "$R" -s provider=deny-access-authenticator >/dev/null 2>&1
    deny="$(exec_field "$sub" providerId deny-access-authenticator id)"
  fi
  set_requirement "$sub" "$cond" REQUIRED
  set_requirement "$sub" "$deny" REQUIRED
  if [ -z "$(exec_field "$sub" providerId conditional-user-role authenticationConfig)" ]; then
    kc create "authentication/executions/$cond/config" -r "$R" -s "alias=$sub-condition" \
      -s "config={\"condUserRole\":\"demo-seed\",\"negate\":\"$negate\"}" >/dev/null 2>&1
  fi
}

# 1. browser-amr with amr references
copy_flow browser browser-amr
for pair in "auth-username-password-form:pwd" "auth-otp-form:otp"; do
  provider="${pair%%:*}"; ref="${pair##*:}"
  id="$(exec_field browser-amr providerId "$provider" id)"
  [ -n "$id" ] || { echo "execution $provider not found in browser-amr" >&2; exit 1; }
  if [ -z "$(exec_field browser-amr providerId "$provider" authenticationConfig)" ]; then
    kc create "authentication/executions/$id/config" -r "$R" \
      -s "alias=amr-$ref" -s "config={\"default.reference.value\":\"$ref\",\"default.reference.maxAge\":\"36000\"}" >/dev/null 2>&1
  fi
done

# 2. demo-seed role
kc get roles/demo-seed -r "$R" >/dev/null 2>&1 || \
  kc create roles -r "$R" -s name=demo-seed -s "description=Demo seed and verification identities (reset job only)" >/dev/null 2>&1

# 3. seeder client: only demo-seed identities
copy_flow "direct grant" seed-direct-grant
role_gate seed-direct-grant seed-only direct-grant-validate-password true
otp_sub="$(exec_field seed-direct-grant displayName "seed-direct-grant Direct Grant - Conditional OTP" id)"
[ -n "$otp_sub" ] || { echo "conditional OTP step not found in seed-direct-grant" >&2; exit 1; }
set_requirement seed-direct-grant "$otp_sub" DISABLED
seeder="$(kc get clients -r "$R" -q clientId=estatepro-seeder --fields id --format csv --noquotes)"
kc update "clients/$seeder" -r "$R" -s "authenticationFlowBindingOverrides.direct_grant=$(flow_id seed-direct-grant)" >/dev/null

# 4. browser: never demo-seed identities
role_gate "browser-amr forms" no-seed-in-browser auth-username-password-form false
kc update "realms/$R" -s browserFlow=browser-amr >/dev/null

# 5. no password grant on any other client
kc get clients -r "$R" --fields id,clientId,directAccessGrantsEnabled --format csv --noquotes | while IFS=, read -r id client direct; do
  if [ "$client" != estatepro-seeder ] && [ "$direct" = true ]; then
    kc update "clients/$id" -r "$R" -s directAccessGrantsEnabled=false >/dev/null
  fi
done

# 6. evaluator expiry attribute (admin-only)
profile="$(kc get users/profile -r "$R" | python3 -c "$(cat <<'PY'
import json, sys
p = json.load(sys.stdin)
if not any(a['name'] == 'evaluator_expires_at' for a in p['attributes']):
    p['attributes'].append({
        'name': 'evaluator_expires_at',
        'displayName': 'Evaluator access ends (UTC)',
        'permissions': {'view': ['admin'], 'edit': ['admin']},
        'validations': {'pattern': {'pattern': r'^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$', 'error-message': 'ISO 8601 UTC'}},
        'multivalued': False,
    })
print(json.dumps(p))
PY
)")"
kc update users/profile -r "$R" -b "$profile" >/dev/null

echo "Realm $R configured: browser-amr (amr pwd/otp, no demo-seed), seed-direct-grant on estatepro-seeder (demo-seed only), password grant only on estatepro-seeder."
