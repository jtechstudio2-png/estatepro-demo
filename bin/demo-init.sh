#!/usr/bin/env bash
# Prepares build/ (gitignored, mode 700) for the Compose stack: settings, random secrets,
# TLS files, the nginx access list and the egress proxy configuration. Idempotent: existing
# secrets and certificates are kept; settings are rewritten from the variables below.
#   DEMO_HOST=demo.example.com ID_HOST=id.example.com FILES_HOST=files.example.com \
#   DEMO_ALLOW_CIDRS="203.0.113.0/24" bin/demo-init.sh
# Variables:
#   DEMO_HOST, ID_HOST, FILES_HOST   public names (web app, sign-in, file storage); required
#   DEMO_ALLOW_CIDRS   client networks allowed through nginx, space-separated; required.
#                      "any" opens the demo to every address: only with the product owner's
#                      explicit approval of a public demo
#   HTTPS_PORT (443), HTTP_PORT (80), BIND_ADDRESS (127.0.0.1: reachable from this machine only)
#   TLS_MODE   local (default): a local CA and certificate, for a private rehearsal;
#              provided: put the real certificate in build/tls/server.crt (full chain) and
#              server.key, and the issuing CA bundle in build/tls/ca.crt, before running
#   RELEASE    application commit of the images (default: the :current images' release)
#   FRONTEND_SUBNET (10.89.1.0/24), AV_EGRESS_SUBNET (10.89.3.0/24), EDGE_SUBNET (10.89.0.0/24),
#   EGRESS_SUBNET (10.89.4.0/24): the last two are the only networks with a route out; the host
#   firewall (bin/demo-firewall.sh) restricts what they may open
#   DEMO_BUILD_DIR (build/), DEMO_PROJECT (estatepro-demo): a second stack beside the first (tests)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
B="${DEMO_BUILD_DIR:-$ROOT/build}"
: "${DEMO_HOST:?DEMO_HOST is required}" "${ID_HOST:?ID_HOST is required}" "${FILES_HOST:?FILES_HOST is required}"
: "${DEMO_ALLOW_CIDRS:?DEMO_ALLOW_CIDRS is required (client networks allowed; see the header)}"
HTTPS_PORT="${HTTPS_PORT:-443}"; HTTP_PORT="${HTTP_PORT:-80}"; BIND_ADDRESS="${BIND_ADDRESS:-127.0.0.1}"
FRONTEND_SUBNET="${FRONTEND_SUBNET:-10.89.1.0/24}"; AV_EGRESS_SUBNET="${AV_EGRESS_SUBNET:-10.89.3.0/24}"
EDGE_SUBNET="${EDGE_SUBNET:-10.89.0.0/24}"; EGRESS_SUBNET="${EGRESS_SUBNET:-10.89.4.0/24}"
TLS_MODE="${TLS_MODE:-local}"
for h in "$DEMO_HOST" "$ID_HOST" "$FILES_HOST"; do
  [[ "$h" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] || { echo "not a host name: $h" >&2; exit 2; }
done
if [ -z "${RELEASE:-}" ]; then
  RELEASE="$(docker run --rm --entrypoint cat estatepro-demo/api:current /app/RELEASE 2>/dev/null || true)"
  [ -n "$RELEASE" ] || { echo "no images: run bin/demo-build.sh first (or set RELEASE)" >&2; exit 1; }
fi
port_suffix=""; [ "$HTTPS_PORT" = 443 ] || port_suffix=":$HTTPS_PORT"

umask 077
mkdir -p "$B/secrets/accounts" "$B/tls" "$B/capture"; chmod 700 "$B" "$B/secrets" "$B/secrets/accounts" "$B/tls"
rnd() { openssl rand -hex 24; }
keep() { [ -s "$1" ] || { printf '%s' "$2" > "$1"; echo "created $(basename "$1")"; }; }
S="$B/secrets"
for name in postgres_password app_db_password auth_db_password platform_db_password web_db_password \
            keycloak_db_password keycloak_admin_password seeder_client_secret storage_access_key_id storage_secret_access_key; do
  keep "$S/$name" "$(rnd)"
done
keep "$S/web_session_key" "$(openssl rand -base64 32)"
db() { printf 'postgres://%s:%s@postgres:5432/estatepro_demo' "$1" "$(cat "$S/$2")"; }
printf '%s' "$(db estatepro_app app_db_password)" > "$S/app_database_url"
printf '%s' "$(db estatepro_auth auth_db_password)" > "$S/auth_database_url"
printf '%s' "$(db estatepro_platform platform_db_password)" > "$S/platform_database_url"
printf '%s' "$(db estatepro_web web_db_password)" > "$S/web_database_url"
printf '{"identities":[{"name":"estatepro","credentials":[{"accessKey":"%s","secretKey":"%s"}],"actions":["Admin","Read","Write","List","Tagging"]}]}' \
  "$(cat "$S/storage_access_key_id")" "$(cat "$S/storage_secret_access_key")" > "$S/s3_config.json"
# Demo account passwords: one file per name in the roster (never in git).
for f in $(grep -v '^#' "$ROOT/identity/accounts.tsv" | cut -f4 | sort -u); do keep "$S/accounts/$f" "Demo-$(openssl rand -base64 18 | tr -d '/+=')"; done
# Secret files are bind-mounted into the containers that are granted them, where they are
# read by an unprivileged user: readable inside, but build/ and build/secrets are mode 700
# on this machine.
chmod 644 "$S"/* "$S"/accounts/* 2>/dev/null || true
chmod 755 "$S/accounts"   # mounted read-only into the tools container (uid 1000)

if [ "$TLS_MODE" = local ]; then
  if [ ! -s "$B/tls/server.crt" ] || ! grep -q "DNS:$DEMO_HOST," <<< "$(openssl x509 -in "$B/tls/server.crt" -noout -ext subjectAltName 2>/dev/null)"; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 90 -subj "/CN=EstatePro demo local CA (rehearsal only)" \
      -keyout "$B/tls/ca.key" -out "$B/tls/ca.crt" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$DEMO_HOST" -keyout "$B/tls/server.key" -out "$B/tls/server.csr" 2>/dev/null
    printf 'subjectAltName=DNS:%s,DNS:%s,DNS:%s\nextendedKeyUsage=serverAuth\n' "$DEMO_HOST" "$ID_HOST" "$FILES_HOST" > "$B/tls/ext.cnf"
    openssl x509 -req -in "$B/tls/server.csr" -CA "$B/tls/ca.crt" -CAkey "$B/tls/ca.key" -CAcreateserial -days 90 \
      -extfile "$B/tls/ext.cnf" -out "$B/tls/server.crt" 2>/dev/null
    rm -f "$B/tls/server.csr" "$B/tls/ext.cnf"
    echo "created a local CA and certificate (rehearsal only; browsers will not trust it)"
  fi
else
  for f in server.crt server.key ca.crt; do [ -s "$B/tls/$f" ] || { echo "TLS_MODE=provided: build/tls/$f is missing" >&2; exit 1; }; done
fi
# nginx (worker user) and the application containers read these.
chmod 644 "$B/tls/server.crt" "$B/tls/ca.crt" "$B/tls/server.key"; chmod 755 "$B/tls"
[ -f "$B/tls/ca.key" ] && chmod 600 "$B/tls/ca.key"

# nginx access lists (bin/demo-edge.sh switches between them): online lets in the client
# networks; offline only the demo's own containers (the kill switch, and during resets).
mkdir -p "$B/nginx-access" "$B/acme"
{
  echo "# Generated by bin/demo-init.sh. The demo's own containers always pass."
  echo "allow $FRONTEND_SUBNET;"
  if [ "$DEMO_ALLOW_CIDRS" = any ]; then
    echo "allow all;"
  else
    for c in $DEMO_ALLOW_CIDRS; do
      [[ "$c" =~ ^[0-9a-fA-F:.]+(/[0-9]{1,3})?$ ]] || { echo "not a network: $c" >&2; exit 2; }
      echo "allow $c;"
    done
    echo "deny all;"
  fi
} > "$B/nginx-access/online.conf"
printf '# Generated by bin/demo-init.sh: the demo is OFFLINE (only its own containers pass).\nallow %s;\ndeny all;\n' "$FRONTEND_SUBNET" > "$B/nginx-access/offline.conf"
if [ -f "$B/OFFLINE" ]; then state=offline; else state=online; fi
cp "$B/nginx-access/$state.conf" "$B/nginx-access/.current.tmp" && mv "$B/nginx-access/.current.tmp" "$B/nginx-access/current.conf"
rm -f "$B/nginx-access.conf"
sed "s#\${AV_EGRESS_SUBNET}#$AV_EGRESS_SUBNET#" "$ROOT/deploy/squid/squid.conf" > "$B/squid.conf"
chmod 644 "$B"/nginx-access/*.conf "$B/squid.conf"; chmod 755 "$B/nginx-access" "$B/acme"
# The tools container (uid 1000) writes captured invitation links here.
chmod 700 "$B/capture"; chown 1000:1000 "$B/capture" 2>/dev/null || true

cat > "$B/compose.env" <<ENV
COMPOSE_PROJECT_NAME=${DEMO_PROJECT:-estatepro-demo}
RELEASE=$RELEASE
DEMO_HOST=$DEMO_HOST
ID_HOST=$ID_HOST
FILES_HOST=$FILES_HOST
PORT_SUFFIX=$port_suffix
HTTPS_PORT=$HTTPS_PORT
HTTP_PORT=$HTTP_PORT
BIND_ADDRESS=$BIND_ADDRESS
FRONTEND_SUBNET=$FRONTEND_SUBNET
AV_EGRESS_SUBNET=$AV_EGRESS_SUBNET
EDGE_SUBNET=$EDGE_SUBNET
EGRESS_SUBNET=$EGRESS_SUBNET
DEMO_ROOT=$ROOT
BUILD_DIR=$B
ENV
chmod 600 "$B/compose.env"
echo "init: release ${RELEASE:0:12}, https://$DEMO_HOST$port_suffix (bound to $BIND_ADDRESS), access: $DEMO_ALLOW_CIDRS, edge $state"
