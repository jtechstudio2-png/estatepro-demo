#!/usr/bin/env bash
# Post-import configuration of the demo realm that a realm file cannot express without
# replacing Keycloak's built-in flows (an import that lists flows or client scopes stops
# Keycloak creating its built-in ones):
#   - a copy of the built-in browser flow whose password and one-time-code steps carry
#     Authentication Method References ("pwd", "otp"), so tokens report a second factor in
#     "amr" (the EstatePro API requires it for owner, office admin and accountant roles);
#   - that flow bound as the realm's browser flow.
# Idempotent.
set -euo pipefail
. "$(dirname "$0")/lib.sh"
kc_login
R=estatepro-demo

if ! kc get authentication/flows -r "$R" --fields alias --format csv --noquotes | grep -qx browser-amr; then
  kc create authentication/flows/browser/copy -r "$R" -s newName=browser-amr >/dev/null 2>&1
fi

executions="$(kc get authentication/flows/browser-amr/executions -r "$R")"
exec_field() { # provider field
  printf '%s' "$executions" | python3 -c "
import json,sys
for e in json.load(sys.stdin):
    if e.get('providerId')=='$1': print(e.get('$2') or ''); break"
}

for pair in "auth-username-password-form:pwd" "auth-otp-form:otp"; do
  provider="${pair%%:*}"; ref="${pair##*:}"
  id="$(exec_field "$provider" id)"
  [ -n "$id" ] || { echo "execution $provider not found in browser-amr" >&2; exit 1; }
  if [ -z "$(exec_field "$provider" authenticationConfig)" ]; then
    kc create "authentication/executions/$id/config" -r "$R" \
      -s "alias=amr-$ref" -s "config={\"default.reference.value\":\"$ref\",\"default.reference.maxAge\":\"36000\"}" >/dev/null 2>&1
  fi
done

kc update "realms/$R" -s browserFlow=browser-amr
echo "Realm $R: browser flow browser-amr with amr references (pwd, otp)."
