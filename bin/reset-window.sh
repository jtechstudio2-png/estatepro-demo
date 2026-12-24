#!/usr/bin/env bash
# The only way seed and verification identities become usable (plan DM-D6):
#   reset-window.sh run -- COMMAND...
# 1. enables them in Keycloak and activates their EstatePro memberships,
# 2. runs COMMAND with RESET_WINDOW=true,
# 3. ALWAYS suspends the memberships and disables the Keycloak accounts again (on success,
#    failure, or INT/TERM), memberships first: the API refuses a suspended membership on the
#    very next request, whereas a Keycloak access token can outlive the account by 5 min.
# Exit status: COMMAND's, or 70 if closing the window failed (then alert: seed access may
# still be open).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
[ "${1:-}" = run ] && [ "${2:-}" = -- ] && [ $# -gt 2 ] || { echo "reset-window.sh run -- COMMAND..." >&2; exit 2; }
shift 2

closed=0
close_window() {
  [ "$closed" = 1 ] && return; closed=1
  local failed=0
  bash "$ROOT/sql/bootstrap.sh" seed-memberships suspended >&2 || failed=1
  bash "$ROOT/identity/manage-users.sh" seed disable >&2 || failed=1
  if [ "$failed" = 1 ]; then
    echo "ALERT: the reset window did not close cleanly; seed access may still be open" >&2
    return 1
  fi
  echo "reset window closed" >&2
}
on_exit() { local status=$?; close_window || status=70; exit "$status"; }
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

bash "$ROOT/identity/manage-users.sh" seed enable >&2 || exit 1
bash "$ROOT/sql/bootstrap.sh" seed-memberships active >&2 || exit 1
echo "reset window open" >&2
RESET_WINDOW=true "$@"
