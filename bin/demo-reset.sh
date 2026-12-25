#!/usr/bin/env bash
# Demo-data restoration (step 7, plan §9 and DM-D8). Fails closed: the edge is taken offline
# first and is opened again only by bin/demo-edge.sh online, which runs the smoke verification
# and refuses on any failure. A half-restored demo is never served.
#
#   demo-reset.sh nightly          rebuild from nothing with today's dates: empty database
#                                  and storage, migrations, companies and roster, the
#                                  fictional dataset through the API; then a new golden
#                                  snapshot, the full verification (it writes test files),
#                                  a restore of the new snapshot (so every night also proves
#                                  the restore path), the smoke verification, edge online.
#                                  If the rebuild fails, the previous golden snapshot is
#                                  restored instead (exit 75); if that fails too, the demo
#                                  stays offline (exit 1).
#   demo-reset.sh restore [DIR]    after a guided session: back to the golden snapshot
#                                  (default: the current one), then edge online
#   demo-reset.sh snapshot         a new golden snapshot of the running demo
#   demo-reset.sh list             golden snapshots on this machine
#
# A snapshot is a copy of the demo database inside PostgreSQL (estatepro_golden_<UTC time>,
# made with CREATE DATABASE ... TEMPLATE, which copies it exactly; connections to it are
# refused), plus build/golden/<UTC time>/ with media.tar (the storage volume) and MANIFEST
# (release, database copy, counts, checksum). Three are kept. (pg_dump/pg_restore is not used:
# restoring with the empty search_path pg_restore sets fails on the application's PostGIS
# generated columns, and a copy inside the server is faster.)
# Keycloak is not restored: accounts, passwords and authenticator enrolments stay; every
# session is ended instead. Evaluator memberships are re-applied from Keycloak after every
# restore (bin/enforce-access.sh), so a restore never revives an evaluator.
# One reset at a time (build/reset.lock); the evaluator access timer skips while one runs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/bin/demo-env.sh"
B="$DEMO_BUILD_DIR"; G="$B/golden"; DB=estatepro_demo
E="$B/compose.env"; [ -f "$E" ] || { echo "reset: run bin/demo-init.sh first" >&2; exit 1; }
RELEASE="$(grep '^RELEASE=' "$E" | cut -d= -f2)"
PG="$COMPOSE exec -T postgres"
say() { echo "[$(date -u +%T)] $*"; }
sql() { $PG psql -X -q -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
count() { $PG psql -X -At -U postgres -d "$DB" -c "$1"; }
mkdir -p "$G"; chmod 700 "$G"
if [ -z "${DEMO_RESET_LOCKED:-}" ]; then
  exec 9> "$B/reset.lock"
  flock -n 9 || { echo "reset: another reset is running" >&2; exit 1; }
  export DEMO_RESET_LOCKED=1
fi

app_stop() { $COMPOSE stop -t 30 api worker web > /dev/null 2>&1; }
app_start() {
  if ! $COMPOSE up -d --wait api worker web nginx > /dev/null 2>&1; then
    $COMPOSE logs --tail 20 api worker web >&2 || true; return 1
  fi
}
storage() {   # the storage volume: storage dump > file | storage load < file | storage wipe
  local cmd
  case "$1" in
    dump) cmd='tar -C /data -cf - .' ;;
    load) cmd='find /data -mindepth 1 -delete && tar -C /data -xof -' ;;
    wipe) cmd='find /data -mindepth 1 -delete' ;;
  esac
  $COMPOSE stop -t 20 seaweedfs > /dev/null 2>&1
  $COMPOSE run --rm --no-deps -T --entrypoint sh seaweedfs -c "$cmd"
  $COMPOSE up -d --wait seaweedfs > /dev/null 2>&1
}
bucket() {   # weed shell exits 0 even when the master is not ready yet: check the listing
  for _ in $(seq 40); do
    echo "s3.bucket.create -name estatepro-demo-media" | $COMPOSE exec -T seaweedfs weed shell > /dev/null 2>&1 || true
    grep -q estatepro-demo-media <<< "$(echo "s3.bucket.list" | $COMPOSE exec -T seaweedfs weed shell 2>/dev/null)" && return 0
    sleep 3
  done
  echo "reset: storage bucket could not be created" >&2; return 1
}
drop_db() { sql -c "DROP DATABASE IF EXISTS $DB WITH (FORCE)"; }
after_restore() {   # sessions, evaluator memberships, consistency
  bash "$ROOT/identity/manage-users.sh" logout-all
  $PG psql -X -q -U postgres -d "$DB" -v ON_ERROR_STOP=1 -c "DELETE FROM web_sessions" > /dev/null
  bash "$ROOT/bin/enforce-access.sh" > /dev/null
  bash "$ROOT/sql/bootstrap.sh" check - > /dev/null
}

snapshot() {   # leaves the application running
  local ts d gdb old
  ts="$(date -u +%Y%m%dT%H%M%SZ)"; d="$G/$ts"; gdb="estatepro_golden_${ts,,}"
  mkdir -m 700 "$d.partial"
  say "snapshot: application stopped for a consistent copy"; app_stop
  say "snapshot: database copy $gdb"
  sql -c "CREATE DATABASE $gdb TEMPLATE $DB" -c "ALTER DATABASE $gdb ALLOW_CONNECTIONS false"
  say "snapshot: storage"; storage dump > "$d.partial/media.tar"
  app_start
  [ -s "$d.partial/media.tar" ] || { echo "snapshot: empty storage copy" >&2; return 1; }
  {
    echo "release=$RELEASE"
    echo "created=$(date -u +%FT%TZ)"
    echo "anchor_date=$(date -u +%F)"
    echo "database=$gdb"
    echo "leases=$(count 'SELECT count(*) FROM leases')"
    echo "documents=$(count 'SELECT count(*) FROM document_versions')"
    (cd "$d.partial" && sha256sum media.tar | sed 's/^/sha256 /')
  } > "$d.partial/MANIFEST"
  mv "$d.partial" "$d"; ln -sfn "$ts" "$G/current"
  # keep the three newest (directory and database copy together)
  for old in $(find "$G" -mindepth 1 -maxdepth 1 -type d -name '20*Z' | sort | head -n -3); do
    old="$(basename "$old")"
    sql -c "DROP DATABASE IF EXISTS estatepro_golden_${old,,}" && rm -rf "${G:?}/$old"
  done
  find "$G" -mindepth 1 -maxdepth 1 -type d -name '*.partial' -mmin +60 -exec rm -rf {} +
  say "snapshot: $ts"
}

restore() {   # [DIR]; leaves the edge offline (demo-edge.sh online opens it after verifying)
  local d="${1:-$G/current}" rel gdb
  d="$(cd "$d" && pwd -P)"
  [ -f "$d/MANIFEST" ] || { echo "restore: $d is not a snapshot" >&2; return 1; }
  rel="$(grep '^release=' "$d/MANIFEST" | cut -d= -f2)"
  [ "$rel" = "$RELEASE" ] || { echo "restore: snapshot is for release $rel, the stack runs $RELEASE" >&2; return 1; }
  (cd "$d" && grep '^sha256 ' MANIFEST | cut -d' ' -f2- | sha256sum -c --quiet) || { echo "restore: storage copy checksum mismatch" >&2; return 1; }
  gdb="$(grep '^database=' "$d/MANIFEST" | cut -d= -f2)"
  [ "$($PG psql -X -At -U postgres -d postgres -c "SELECT count(*) FROM pg_database WHERE datname = '$gdb'")" = 1 ] \
    || { echo "restore: database copy $gdb is missing" >&2; return 1; }
  bash "$ROOT/bin/demo-edge.sh" offline "restore from $(basename "$d")"
  say "restore: application stopped"; app_stop
  say "restore: database (from $gdb)"
  drop_db
  sql -c "CREATE DATABASE $DB TEMPLATE $gdb"
  say "restore: storage"; storage load < "$d/media.tar"
  say "restore: application (outbound guard at start-up)"; app_start
  after_restore
  say "restore: done ($(basename "$d"), anchor date $(grep '^anchor_date=' "$d/MANIFEST" | cut -d= -f2))"
}

rebuild() {
  bash "$ROOT/bin/demo-edge.sh" offline "nightly rebuild"
  say "rebuild: application stopped"; app_stop
  say "rebuild: empty database, migrations"
  drop_db
  $COMPOSE run --rm -T migrate 2>&1 | grep -E '^migrate:' | tail -1
  say "rebuild: empty storage"; storage wipe; bucket
  say "rebuild: companies, roles, roster"; bash "$ROOT/sql/bootstrap.sh" apply | tail -1
  say "rebuild: application (outbound guard at start-up)"; app_start
  say "rebuild: fictional dataset through the API"
  bash "$ROOT/bin/seed-demo.sh" --compose > "$B/last-seed.log" 2>&1 || { tail -15 "$B/last-seed.log" >&2; return 1; }
  grep -q '^seed: complete' "$B/last-seed.log"
  bash "$ROOT/identity/manage-users.sh" logout-all > /dev/null
}

case "${1:-}" in
  list)
    for d in "$G"/20*Z; do [ -d "$d" ] && echo "$(basename "$d"): $(tr '\n' ' ' < "$d/MANIFEST" | cut -c1-200)"; done
    [ -L "$G/current" ] && echo "current -> $(readlink "$G/current")"; true ;;
  snapshot) snapshot ;;
  restore)
    start=$(date +%s)
    restore "${2:-}"
    bash "$ROOT/bin/demo-edge.sh" online
    say "reset: complete in $(( $(date +%s) - start ))s" ;;
  _pipeline)   # the nightly steps, in their own process so that any failure stops them
    rebuild
    snapshot
    say "verify: full (writes test files; the restore below discards them)"
    bash "$ROOT/bin/demo-verify.sh" full > "$B/last-verify-full.log" 2>&1 || { grep -v '^ok' "$B/last-verify-full.log" >&2; exit 1; }
    tail -1 "$B/last-verify-full.log"
    restore
    bash "$ROOT/bin/demo-edge.sh" online ;;
  _fallback) restore "$2"; bash "$ROOT/bin/demo-edge.sh" online ;;
  nightly)
    start=$(date +%s)
    previous="$(readlink -f "$G/current" 2>/dev/null || true)"
    if bash "$0" _pipeline; then say "nightly: complete in $(( $(date +%s) - start ))s"; exit 0; fi
    echo "nightly: rebuild or verification failed (see build/last-seed.log, build/last-verify-full.log)" >&2
    if [ -n "$previous" ] && [ -d "$previous" ] && bash "$0" _fallback "$previous"; then
      echo "nightly: FELL BACK to the previous golden snapshot $(basename "$previous"); investigate before the next session" >&2
      exit 75
    fi
    bash "$ROOT/bin/demo-edge.sh" offline "nightly reset failed; operator action needed" > /dev/null || true
    echo "nightly: FAILED; the demo stays offline" >&2; exit 1 ;;
  *) echo "usage: demo-reset.sh nightly|restore [DIR]|snapshot|list" >&2; exit 2 ;;
esac
