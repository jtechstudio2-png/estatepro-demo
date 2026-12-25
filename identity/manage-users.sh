#!/usr/bin/env bash
# Demo identities in the demo Keycloak realm (plan DM-D5). The roster is
# identity/accounts.tsv; passwords come only from files in SECRETS_DIR, never from git.
#
#   manage-users.sh validate                  check the roster's rules (no Keycloak needed)
#   manage-users.sh ensure                    create missing accounts and bring existing ones
#                                             in line with the roster; changes only what
#                                             differs; never touches passwords of existing
#                                             accounts; reports unmanaged accounts
#   manage-users.sh rotate-passwords [EMAIL]  set passwords from the secret files (all, or
#                                             one account) and end that account's sessions
#   manage-users.sh seed run -- COMMAND...    enable the reset identities, run COMMAND, and
#                                             always disable them again (also on failure)
#   manage-users.sh seed enable|disable|status
#   manage-users.sh evaluator-add EMAIL "NAME" [DAYS] [--mfa]
#   manage-users.sh evaluator-renew EMAIL DAYS
#   manage-users.sh evaluator-remove EMAIL    end sessions and delete
#   manage-users.sh evaluators-expire         disable evaluators whose access has ended and
#                                             end their sessions (run every 15 s by the
#                                             access timer, deploy/systemd)
#   manage-users.sh evaluators-disable-all    kill switch: disable every evaluator, end sessions
#   manage-users.sh logout-all                end every session in the demo realm (resets)
#   manage-users.sh evaluators-active         "email,name" of evaluators still allowed
#   manage-users.sh evaluators-list           every evaluator with expiry and state
#
# SECRETS_DIR defaults to /etc/estatepro-demo/secrets.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
. "$HERE/lib.sh"
SECRETS_DIR="${SECRETS_DIR:-/etc/estatepro-demo/secrets}"
ROSTER="${ROSTER:-$HERE/accounts.tsv}"
R=estatepro-demo
MFA_ROLES="company_owner office_admin accountant"
EMAIL_RE='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'

roster() { grep -v '^#' "$ROSTER" | grep -v '^[[:space:]]*$'; }
secret() {
  local f="$SECRETS_DIR/$1"
  [ -r "$f" ] || { echo "missing secret file $f" >&2; return 1; }
  tr -d '\n' < "$f"
}
log() { printf '%s\n' "$*"; }
user_json() { kc get "users/$1" -r "$R"; }
has_role() { kc get "users/$1/role-mappings/realm" -r "$R" | python3 -c "import json,sys;print(any(r['name']=='demo-seed' for r in json.load(sys.stdin)))"; }
end_sessions() { kc create "users/$1/logout" -r "$R" >/dev/null 2>&1 || true; }
# The "set up an authenticator app" step at the next sign-in, for a user who has none yet
# ($2 true), or lifted ($2 false). Echoes "changed" when it changed something.
otp_action() { # id true|false
  local has_otp actions
  has_otp="$(kc get "users/$1/credentials" -r "$R" | python3 -c "import json,sys;print(any(c.get('type')=='otp' for c in json.load(sys.stdin)))")"
  actions="$(user_json "$1" | python3 -c "import json,sys;print(json.dumps(json.load(sys.stdin).get('requiredActions',[])))")"
  local want; want="$(python3 -c "
import json,sys
a=[x for x in json.loads(sys.argv[1]) if x!='CONFIGURE_TOTP']
if sys.argv[2]=='true' and sys.argv[3]=='False': a.append('CONFIGURE_TOTP')
print(json.dumps(a))" "$actions" "$2" "$has_otp")"
  if [ "$want" != "$actions" ]; then kc update "users/$1" -r "$R" -s "requiredActions=$want" >/dev/null; echo changed; fi
}
set_role() { # id email true|false
  local current; current="$(has_role "$1")"
  if [ "$3" = true ] && [ "$current" = False ]; then kc add-roles -r "$R" --uid "$1" --rolename demo-seed >/dev/null; echo changed
  elif [ "$3" = false ] && [ "$current" = True ]; then kc remove-roles -r "$R" --uid "$1" --rolename demo-seed >/dev/null; echo changed
  fi
}

validate() {
  local errors=0 seen=""
  while IFS=$'\t' read -r email first last file kind role company; do
    [[ "$email" =~ $EMAIL_RE ]] || { echo "invalid e-mail: $email" >&2; errors=1; }
    [[ "$email" =~ @example\.(com|org)$ ]] || { echo "not a fictional address: $email" >&2; errors=1; }
    case " $seen " in *" $email "*) echo "duplicate: $email" >&2; errors=1 ;; esac
    seen="$seen $email"
    [[ "$file" =~ ^[a-z0-9_]+$ ]] || { echo "bad secret file name for $email" >&2; errors=1; }
    case "$kind" in staff|staff-mfa|portal|portal-mfa|seed|verify) ;; *) echo "bad kind $kind for $email" >&2; errors=1 ;; esac
    case "$company" in guided|evaluator|both) ;; *) echo "bad company $company for $email" >&2; errors=1 ;; esac
    if [[ " $MFA_ROLES " == *" $role "* ]] && [ "$kind" != staff-mfa ]; then
      echo "$email has $role, which needs a second factor: kind must be staff-mfa" >&2; errors=1
    fi
    if [ "$kind" = seed ] || [ "$kind" = verify ]; then
      [[ " $MFA_ROLES " == *" $role "* ]] && { echo "$email: a reset identity cannot hold an MFA role" >&2; errors=1; }
    fi
    if [[ "$kind" == portal* ]] && [ "$role" != landlord ] && [ "$role" != tenant ]; then
      echo "$email: portal accounts are landlord or tenant" >&2; errors=1
    fi
    # EstatePro's landlord portal needs a second factor for everything it shows.
    if [ "$role" = landlord ] && [ "$kind" != portal-mfa ]; then
      echo "$email: landlords need a second factor: kind must be portal-mfa" >&2; errors=1
    fi
    if [ "$kind" = verify ] && [ "$company" != evaluator ]; then
      echo "$email: the verification identity belongs to the evaluator copy only" >&2; errors=1
    fi
  done < <(roster)
  [ "$errors" = 0 ] && log "roster valid: $(roster | wc -l) accounts"
  return "$errors"
}

reset_kinds() { roster | awk -F'\t' '$5=="seed"||$5=="verify"{print $1}'; }
portal_emails() { roster | awk -F'\t' '$5=="portal"||$5=="portal-mfa"{print $1}'; }
portal_mfa_emails() { roster | awk -F'\t' '$5=="portal-mfa"{print $1}'; }

ensure() {
  validate >/dev/null
  kc_login
  local created=0 updated=0 unchanged=0
  while IFS=$'\t' read -r email first last file kind role company; do
    local want_enabled=true want_role=false actions='[]'
    case "$kind" in seed|verify) want_enabled=false; want_role=true ;; staff-mfa|portal-mfa) actions='["CONFIGURE_TOTP"]' ;; esac
    local id; id="$(kc_user_id "$email")"
    if [ -z "$id" ]; then
      local pw; pw="$(secret "$file")"
      kc create users -r "$R" -s "username=$email" -s "email=$email" -s "firstName=$first" -s "lastName=$last" \
        -s emailVerified=true -s "enabled=$want_enabled" -s "requiredActions=$actions" >/dev/null 2>&1
      id="$(kc_user_id "$email")"
      kc set-password -r "$R" --userid "$id" --new-password "$pw" >/dev/null 2>&1
      [ "$want_role" = true ] && kc add-roles -r "$R" --uid "$id" --rolename demo-seed >/dev/null
      log "created  $email"; created=$((created + 1))
      continue
    fi
    local diff
    diff="$(user_json "$id" | python3 -c "
import json,sys
u=json.load(sys.stdin); want={'firstName':sys.argv[1],'lastName':sys.argv[2],'emailVerified':True,'enabled':sys.argv[3]=='true'}
print(' '.join(f'-s {k}={str(v).lower() if isinstance(v,bool) else v}' for k,v in want.items() if u.get(k)!=v))" "$first" "$last" "$want_enabled")"
    local role_change; role_change="$(set_role "$id" "$email" "$want_role")"
    # Closed state for landlords: enrol an authenticator at the next sign-in until they have one.
    [ "$kind" = portal-mfa ] && role_change="$role_change$(otp_action "$id" true)"
    if [ -n "$diff" ]; then
      # shellcheck disable=SC2086
      kc update "users/$id" -r "$R" $diff >/dev/null
      [[ "$diff" == *"enabled=false"* ]] && end_sessions "$id"
    fi
    if [ -n "$diff" ] || [ -n "$role_change" ]; then log "updated  $email ${diff:+(${diff//-s /})}${role_change:+ (demo-seed role)}"; updated=$((updated + 1))
    else unchanged=$((unchanged + 1)); fi
  done < <(roster)
  # Nobody outside the roster's reset identities may hold demo-seed (outside a reset).
  local managed; managed="$(roster | cut -f1 | tr '\n' ' ')"
  kc get roles/demo-seed/users -r "$R" --fields email --format csv --noquotes 2>/dev/null | while read -r holder; do
    if ! grep -qx "$holder" <<< "$(reset_kinds)"; then
      kc remove-roles -r "$R" --uid "$(kc_user_id "$holder")" --rolename demo-seed >/dev/null; log "removed demo-seed from $holder"
    fi
  done
  kc get users -r "$R" --limit 1000 | python3 -c "
import json,sys
managed=set(sys.argv[1].split())
for u in json.load(sys.stdin):
    if u.get('email') not in managed and 'evaluator_expires_at' not in (u.get('attributes') or {}):
        print('unmanaged', u.get('email') or u.get('username'))" "$managed"
  log "ensure: $created created, $updated updated, $unchanged unchanged"
}

rotate() {
  kc_login
  local failed=0
  while IFS=$'\t' read -r email _ _ file _ _ _; do
    [ -n "${1:-}" ] && [ "$1" != "$email" ] && continue
    local id; id="$(kc_user_id "$email")"
    [ -n "$id" ] || { log "missing  $email (run ensure)"; failed=1; continue; }
    local out
    if out="$(kc set-password -r "$R" --userid "$id" --new-password "$(secret "$file")" 2>&1)"; then
      end_sessions "$id"; log "rotated  $email (sessions ended)"
    elif [[ "$out" == *"invalidPasswordHistoryMessage"* || "$out" == *"last "*"passwords"* || "$out" == *"history"* ]]; then
      log "unchanged $email (secret equals a recent password)"
    else
      log "FAILED   $email"; failed=1
    fi
  done < <(roster)
  return "$failed"
}

seed_state() { # true|false
  kc_login
  local value="$1"
  while read -r email; do
    local id; id="$(kc_user_id "$email")"; [ -n "$id" ] || continue
    kc update "users/$id" -r "$R" -s "enabled=$value" >/dev/null
    [ "$value" = false ] && end_sessions "$id"
  done < <(reset_kinds)
  # Portal identities accept their invitations through the seeder client during a reset,
  # so they hold demo-seed only for the reset's duration (which also keeps them out of the
  # web app meanwhile).
  while read -r email; do
    local id; id="$(kc_user_id "$email")"; [ -n "$id" ] || continue
    set_role "$id" "$email" "$value" >/dev/null
    [ "$value" = false ] && end_sessions "$id"
  done < <(portal_emails)
  # Landlords (portal-mfa): Keycloak refuses any password grant while a sign-in step is
  # pending, so the "set up an authenticator" step is lifted for the reset and put back after
  # (for those who have not enrolled one yet).
  while read -r email; do
    local id; id="$(kc_user_id "$email")"; [ -n "$id" ] || continue
    if [ "$value" = true ]; then otp_action "$id" false >/dev/null; else otp_action "$id" true >/dev/null; fi
  done < <(portal_mfa_emails)
  log "reset identities enabled=$value"
}

seed_status() {
  kc_login
  while read -r email; do
    local id; id="$(kc_user_id "$email")"
    printf '%s enabled=%s\n' "$email" "$( [ -n "$id" ] && user_json "$id" | python3 -c "import json,sys;print(json.load(sys.stdin)['enabled'])" || echo missing)"
  done < <(reset_kinds)
}

expiry_after_days() { date -u -d "+$1 days" +%Y-%m-%dT%H:%M:%SZ; }

evaluators() { # prints id,email,name,expires,enabled,state
  kc get users -r "$R" --limit 1000 | python3 -c "
import json,sys,datetime
now=datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
for u in json.load(sys.stdin):
    exp=((u.get('attributes') or {}).get('evaluator_expires_at') or [None])[0]
    if not exp: continue
    state='active' if exp>now and u.get('enabled') else 'ended'
    print(','.join([u['id'],u.get('email',''),u.get('firstName',''),exp,str(u.get('enabled')).lower(),state]))"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  validate) validate ;;
  ensure) ensure ;;
  rotate-passwords) rotate "${1:-}" ;;
  seed)
    sub="${1:-}"; shift || true
    case "$sub" in
      enable) seed_state true ;;
      disable) seed_state false ;;
      status) seed_status ;;
      run)
        [ "${1:-}" = "--" ] && shift
        [ $# -gt 0 ] || { echo "seed run -- COMMAND..." >&2; exit 2; }
        trap 'seed_state false >&2' EXIT INT TERM
        seed_state true >&2
        set +e; "$@"; status=$?; set -e
        exit "$status" ;;
      *) echo "seed enable|disable|status|run -- COMMAND" >&2; exit 2 ;;
    esac ;;
  evaluator-add)
    email="${1:?email}"; name="${2:?display name}"; days="${3:-${EVALUATOR_DAYS:-14}}"; mfa="${4:-}"
    [[ "$email" =~ $EMAIL_RE ]] || { echo "invalid e-mail" >&2; exit 2; }
    [[ "$days" =~ ^[0-9]+$ ]] && [ "$days" -ge 1 ] && [ "$days" -le 14 ] || { echo "days must be 1–14 (DM-D5)" >&2; exit 2; }
    grep -qx "$email" <<< "$(roster | cut -f1)" && { echo "$email is a fixed demo identity" >&2; exit 2; }
    kc_login
    [ -z "$(kc_user_id "$email")" ] || { echo "$email exists: use evaluator-renew" >&2; exit 2; }
    actions='["UPDATE_PASSWORD"]'; [ "$mfa" = --mfa ] && actions='["UPDATE_PASSWORD","CONFIGURE_TOTP"]'
    expires="$(expiry_after_days "$days")"; password="$(openssl rand -base64 18)"
    kc create users -r "$R" -s "username=$email" -s "email=$email" -s "firstName=$name" -s lastName=Evaluator -s emailVerified=true \
      -s enabled=true -s "requiredActions=$actions" -s "attributes.evaluator_expires_at=$expires" >/dev/null 2>&1
    kc set-password -r "$R" --userid "$(kc_user_id "$email")" --new-password "$password" --temporary >/dev/null 2>&1
    log "Evaluator $email created; access ends $expires."
    log "Temporary password (deliver out of band; shown once; must be changed at first sign-in): $password" ;;
  evaluator-renew)
    email="${1:?email}"; days="${2:?days}"
    [[ "$days" =~ ^[0-9]+$ ]] && [ "$days" -ge 1 ] && [ "$days" -le 14 ] || { echo "days must be 1–14 (DM-D5)" >&2; exit 2; }
    kc_login; id="$(kc_user_id "$email")"; [ -n "$id" ] || { echo "no such evaluator" >&2; exit 2; }
    grep -q "^$id," <<< "$(evaluators)" || { echo "$email is not an evaluator" >&2; exit 2; }
    expires="$(expiry_after_days "$days")"
    kc update "users/$id" -r "$R" -s enabled=true -s "attributes.evaluator_expires_at=$expires" >/dev/null
    log "Evaluator $email renewed; access ends $expires." ;;
  evaluator-remove)
    email="${1:?email}"; kc_login; id="$(kc_user_id "$email")"
    [ -n "$id" ] || { log "no such account $email"; exit 0; }
    grep -q "^$id," <<< "$(evaluators)" || { echo "$email is not an evaluator" >&2; exit 2; }
    end_sessions "$id"; kc delete "users/$id" -r "$R"; log "deleted $email (sessions ended)" ;;
  evaluators-expire)
    kc_login
    evaluators | while IFS=, read -r id email name exp enabled state; do
      if [ "$state" = ended ]; then
        [ "$enabled" = true ] && kc update "users/$id" -r "$R" -s enabled=false >/dev/null && log "disabled $email (access ended $exp)"
        end_sessions "$id"
      fi
    done ;;
  evaluators-disable-all)
    kc_login
    evaluators | while IFS=, read -r id email _ _ enabled _; do
      [ "$enabled" = true ] && kc update "users/$id" -r "$R" -s enabled=false >/dev/null && log "disabled $email"
      end_sessions "$id"
    done
    log "every evaluator is disabled" ;;
  logout-all)
    kc_login
    kc create logout-all -r "$R" >/dev/null
    log "every session in realm $R ended" ;;
  evaluators-active) kc_login; evaluators | awk -F, '$6=="active"{print $2","$3}' ;;
  evaluators-list) kc_login; evaluators | awk -F, '{print $2","$3","$4","$6}' ;;
  *) sed -n '2,23p' "$0"; exit 2 ;;
esac
