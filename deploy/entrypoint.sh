#!/usr/bin/env bash
# Entrypoint of the demo's application containers (API, worker, web). It does not change
# the application; it only prepares its environment, then starts the given command.
#  1. Docker secrets: every file /run/secrets/NAME whose NAME is an environment variable
#     name (upper case) becomes that variable. Secret values therefore never appear in the
#     Compose file, in `docker inspect`, or in an image.
#  2. DEMO_OUTBOUND_GUARD=1 (API and worker): bin/outbound-guard.sh checks the complete
#     settings and the application build before the service starts. If it fails, the
#     container exits and the service never becomes available (fail closed).
set -euo pipefail
shopt -s nullglob
for file in /run/secrets/*; do
  name="$(basename "$file")"
  [[ "$name" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
  export "$name=$(cat "$file")"
done
if [ "${DEMO_OUTBOUND_GUARD:-0}" = 1 ]; then
  dir="$(mktemp -d)"; chmod 700 "$dir"
  export -p | grep -vE '^declare -x (DEMO_OUTBOUND_GUARD|HOSTNAME|HOME|PATH|PWD|SHLVL|OLDPWD|_)=' > "$dir/env"
  if ! API_DIST=/app/dist bash /opt/demo/bin/outbound-guard.sh "$dir/env"; then
    rm -rf "$dir"
    echo "startup refused: the outbound guard failed" >&2
    exit 78
  fi
  rm -rf "$dir"
fi
exec "$@"
