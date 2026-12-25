#!/usr/bin/env bash
# One-shot database preparation for the demo (the "migrate" Compose service):
#  1. creates the demo database and Keycloak's own database and role, if absent;
#  2. applies the release's SQL migrations that are not yet applied, in order, recording
#     each file's SHA-256 in demo_ops.applied_migrations (a demo-only schema; the
#     application has no migration table of its own). An applied file that has changed
#     stops the run: a database is never silently mixed across releases;
#  3. sets the login passwords of EstatePro's runtime roles (estatepro_app, estatepro_auth,
#     estatepro_platform, estatepro_web) and of Keycloak's role from Docker secrets. The
#     roles' privileges are the application's own and are not changed.
# Secrets (files in /run/secrets): POSTGRES_PASSWORD, APP_DB_PASSWORD, AUTH_DB_PASSWORD,
# PLATFORM_DB_PASSWORD, WEB_DB_PASSWORD, KEYCLOAK_DB_PASSWORD.
set -euo pipefail
secret() { tr -d '\n' < "/run/secrets/$1"; }
export PGHOST="${PGHOST:-postgres}" PGUSER=postgres PGPASSWORD; PGPASSWORD="$(secret POSTGRES_PASSWORD)"
DB="${DEMO_DB:-estatepro_demo}"
psql_() { psql -X -q -At -v ON_ERROR_STOP=1 "$@"; }
for _ in $(seq 60); do pg_isready -q -d postgres && break; sleep 2; done
pg_isready -q -d postgres || { echo "migrate: database not reachable" >&2; exit 1; }

psql_ -d postgres -v kc_pw="$(secret KEYCLOAK_DB_PASSWORD)" -v db="$DB" <<'SQL'
SELECT format('CREATE DATABASE %I', :'db') WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db') \gexec
SELECT 'CREATE ROLE keycloak LOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'keycloak') \gexec
ALTER ROLE keycloak WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'kc_pw';
SELECT 'CREATE DATABASE keycloak OWNER keycloak' WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = 'keycloak') \gexec
REVOKE ALL ON DATABASE keycloak FROM PUBLIC;
SQL

psql_ -d "$DB" -c "CREATE SCHEMA IF NOT EXISTS demo_ops AUTHORIZATION postgres;
  REVOKE ALL ON SCHEMA demo_ops FROM PUBLIC;
  CREATE TABLE IF NOT EXISTS demo_ops.applied_migrations (
    file_name text PRIMARY KEY, sha256 text NOT NULL, release text NOT NULL, applied_at timestamptz NOT NULL DEFAULT now())"
release="$(cat /migrations/RELEASE)"
applied=0
for f in /migrations/*.sql; do
  name="$(basename "$f")"; sum="$(sha256sum "$f" | cut -d' ' -f1)"
  recorded="$(psql_ -d "$DB" -c "SELECT sha256 FROM demo_ops.applied_migrations WHERE file_name = '$name'")"
  if [ -n "$recorded" ]; then
    [ "$recorded" = "$sum" ] || { echo "migrate: $name was applied with different content (release mismatch); stopping" >&2; exit 1; }
    continue
  fi
  psql_ -d "$DB" -f "$f" >/dev/null
  psql_ -d "$DB" -c "INSERT INTO demo_ops.applied_migrations (file_name, sha256, release) VALUES ('$name', '$sum', '$release')"
  applied=$((applied + 1))
done
psql_ -d "$DB" -v app="$(secret APP_DB_PASSWORD)" -v auth="$(secret AUTH_DB_PASSWORD)" \
  -v plat="$(secret PLATFORM_DB_PASSWORD)" -v web="$(secret WEB_DB_PASSWORD)" <<'SQL'
ALTER ROLE estatepro_app LOGIN PASSWORD :'app';
ALTER ROLE estatepro_auth LOGIN PASSWORD :'auth';
ALTER ROLE estatepro_platform LOGIN PASSWORD :'plat';
ALTER ROLE estatepro_web LOGIN PASSWORD :'web';
SQL
total="$(psql_ -d "$DB" -c 'SELECT count(*) FROM demo_ops.applied_migrations')"
echo "migrate: release $release, $applied applied now, $total in total"
