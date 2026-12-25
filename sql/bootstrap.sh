#!/usr/bin/env bash
# Demo company bootstrap (plan §4.2, DM-D4): the operator steps EstatePro's API does not
# offer. Reads identity/accounts.tsv, the same roster identity/manage-users.sh applies in
# Keycloak, so roles cannot drift between the two.
#
#   bootstrap.sh apply                       provision both companies if absent (EstatePro's
#                                            own provision-company command), then statuses,
#                                            demo roles, users, memberships, offices
#   bootstrap.sh check [EVALUATORS|-]        read-only; exit 1 and list problems on any drift
#   bootstrap.sh seed-memberships active|suspended   (bin/reset-window.sh only)
#   bootstrap.sh finish                      evaluator copy read-only (end of seeding)
#   bootstrap.sh evaluators-sync [EVALUATORS|-]
#                                            evaluator memberships = the list given
#   EVALUATORS: lines "email,name", as printed by manage-users.sh evaluators-active.
#
# Environment:
#   DEMO_PSQL      psql as the database superuser, connected to the demo database
#                  (default: psql inside the compose postgres service)
#   PROVISION_CMD  runs EstatePro's provision-company with PLATFORM_DATABASE_URL set
#                  (default: the compose api-seed service)
#   RESET_WINDOW   true while a reset runs (check then expects seed memberships active)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
ROSTER="${ROSTER:-$ROOT/identity/accounts.tsv}"
COMPOSE="docker compose -f $ROOT/deploy/compose.yaml --env-file $ROOT/build/compose.env"
DEMO_PSQL="${DEMO_PSQL:-$COMPOSE exec -T postgres psql -U postgres -d ${DEMO_DB:-estatepro_demo}}"
PROVISION_CMD="${PROVISION_CMD:-$COMPOSE run --rm -T tools node dist/cli/provision-company.js}"
GUIDED_SLUG=harbourline-demo
EVALUATOR_SLUG=harbourline-demo-evaluator
DATA_REGION="${DEMO_DATA_REGION:-demo}"

psql_run() { # extra psql args...; SQL on stdin
  # shellcheck disable=SC2086
  $DEMO_PSQL -X -q -At -v ON_ERROR_STOP=1 -v "guided_slug=$GUIDED_SLUG" -v "evaluator_slug=$EVALUATOR_SLUG" "$@"
}

# SQL that loads the roster (and optionally an evaluator list) into temp tables. Values are
# validated, then quoted; nothing from the files reaches SQL unquoted.
preamble() { # [evaluators-file]
  ROSTER="$ROSTER" python3 - "${1:-}" <<'PY'
import os, re, sys
email_re = re.compile(r'^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$')
name_re = re.compile(r"^[^\x00-\x1f\x7f]{1,120}$")
def q(v): return "'" + v.replace("'", "''") + "'"
rows = []
for line in open(os.environ['ROSTER'], encoding='utf-8'):
    if line.startswith('#') or not line.strip(): continue
    email, first, last, _secret, kind, role, company = line.rstrip('\n').split('\t')
    assert email_re.match(email) and name_re.match(first) and name_re.match(last), line
    assert re.match(r'^[a-z_-]+$', kind + role + company), line
    rows.append(f"({q(email.lower())},{q(first)},{q(last)},{q(kind)},{q(role)},{q(company)})")
print("CREATE TEMP TABLE roster (email citext PRIMARY KEY, first_name text, last_name text, kind text, role_key text, company text) ON COMMIT DROP;")
print("INSERT INTO roster VALUES " + ",\n".join(rows) + ";")
print("CREATE TEMP TABLE evaluators (email citext PRIMARY KEY, name text NOT NULL) ON COMMIT DROP;")
src = sys.argv[1]
if src:
    lines = sys.stdin.read().splitlines() if src == '-' else open(src, encoding='utf-8').read().splitlines()
    seen = set()
    for line in lines:
        if not line.strip(): continue
        email, _, name = line.partition(',')
        email, name = email.strip().lower(), (name.strip() or email.strip())
        if not email_re.match(email) or not name_re.match(name):
            sys.exit(f"invalid evaluator line: {line!r}")
        if email in seen: continue
        seen.add(email)
        print(f"INSERT INTO evaluators VALUES ({q(email)},{q(name)});")
PY
}

roster_field() { grep -v '^#' "$ROSTER" | awk -F'\t' -v k="$1" '$5 == "staff-mfa" && $6 == "company_owner" && $7 == "both" {print $k; exit}'; }

provision() { # slug legal-name
  if [ "$(echo "SELECT count(*) FROM companies WHERE slug = :'s';" | psql_run -v "s=$1")" = 1 ]; then
    echo "company $1 exists"; return
  fi
  local owner_email owner_name
  owner_email="$(roster_field 1)"; owner_name="$(roster_field 2) $(roster_field 3)"
  [ -n "$owner_email" ] || { echo "the roster names no company_owner for both companies" >&2; exit 1; }
  # shellcheck disable=SC2086
  $PROVISION_CMD --staff-email provisioning@example.com --legal-name "$2" --slug "$1" \
    --country GH --currency GHS --locale en --timezone Africa/Accra --data-region "$DATA_REGION" \
    --business-types agency,property_manager --status active \
    --office-code ACC --office-name "Accra office (demo)" \
    --owner-email "$owner_email" --owner-name "$owner_name" >/dev/null
  echo "company $1 provisioned"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  apply)
    bash "$ROOT/identity/manage-users.sh" validate >/dev/null
    psql_run -1 -f - < "$HERE/platform-staff.sql"   # stdin: psql may run in a container
    provision "$GUIDED_SLUG" "Harbourline Demo Properties Ltd"
    provision "$EVALUATOR_SLUG" "Harbourline Demo Properties Ltd (evaluator copy)"
    { preamble; cat "$HERE/apply.sql"; } | psql_run -1 -f -
    { preamble; cat "$HERE/bank-account.sql"; } | psql_run -1 -f - ;;
  check)
    out="$({ preamble "${1:-}"; cat "$HERE/check.sql"; } | psql_run -1 -v "reset_window=${RESET_WINDOW:-false}" -f -)"
    if [ -n "$out" ]; then echo "$out"; echo "check: $(echo "$out" | wc -l) problem(s)" >&2; exit 1; fi
    echo "check: consistent with the roster" ;;
  seed-memberships)
    state="${1:-}"
    case "$state" in active|suspended) ;; *) echo "seed-memberships active|suspended" >&2; exit 2 ;; esac
    { echo "SET LOCAL demo.state = '$state'; SET LOCAL demo.evaluator_slug = '$EVALUATOR_SLUG';"
      preamble; cat "$HERE/seed-memberships.sql"; } | psql_run -1 -v "state=$state" -f - ;;
  finish)
    # End of seeding, inside the reset window: the evaluator copy becomes read-only before the
    # verification checks run (closing the window does this too).
    echo "UPDATE companies SET status = 'read_only', updated_at = now(), version = version + 1
           WHERE slug = :'evaluator_slug' AND status <> 'read_only' RETURNING 'evaluator copy now read_only';" | psql_run -1 -f - ;;
  evaluators-sync)
    { preamble "${1:--}"; cat "$HERE/evaluators-sync.sql"; } | psql_run -1 -f - ;;
  *) sed -n '2,22p' "$0"; exit 2 ;;
esac
