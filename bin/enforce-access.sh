#!/usr/bin/env bash
# Evaluator access enforcement, run every 15 s (deploy/systemd/estatepro-demo-access.timer) and after each
# reset:
# 1. Keycloak: disable evaluators whose access has ended and end their sessions.
# 2. EstatePro: evaluator memberships = exactly the evaluators Keycloak still allows; any
#    other evaluator membership is suspended, which the API refuses on the next request.
# If Keycloak cannot be read, nothing is changed in EstatePro and the script fails (alert):
# an empty list must never be mistaken for "no evaluators" or for "everyone".
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
list="$(mktemp)"; trap 'rm -f "$list"' EXIT
bash "$ROOT/identity/manage-users.sh" evaluators-expire
bash "$ROOT/identity/manage-users.sh" evaluators-active > "$list"
bash "$ROOT/sql/bootstrap.sh" evaluators-sync "$list"
