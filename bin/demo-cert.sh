#!/usr/bin/env bash
# Public TLS certificate for the three demo names, from Let's Encrypt (HTTP-01 through
# nginx's port 80, which serves only the challenge files and the redirect to HTTPS, even
# while the edge is offline). Uses the official certbot image; nothing is installed on the host.
#   demo-cert.sh issue EMAIL    first certificate (DNS must already point at this machine,
#                               port 80 open to the internet; EMAIL gets expiry notices)
#   demo-cert.sh renew          renew if due (daily timer); installs and reloads nginx
#   demo-cert.sh install        copy the current certificate into build/tls and reload nginx
# State in build/letsencrypt (account key, certificates). The stack must have been initialised
# with TLS_MODE=provided (or local, for the first start: issue replaces the local certificate).
# ACME_SERVER overrides the directory URL (tests use a local Pebble server).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/bin/demo-env.sh"
B="$DEMO_BUILD_DIR"; E="$B/compose.env"
[ -f "$E" ] || { echo "cert: run bin/demo-init.sh first" >&2; exit 1; }
env_value() { grep "^$1=" "$E" | cut -d= -f2-; }
NAMES=("$(env_value DEMO_HOST)" "$(env_value ID_HOST)" "$(env_value FILES_HOST)")
mkdir -p "$B/letsencrypt" "$B/acme"; chmod 700 "$B/letsencrypt"; chmod 755 "$B/acme"
CERTBOT=(docker run --rm ${CERTBOT_NETWORK:+--network "$CERTBOT_NETWORK"}
  -v "$B/letsencrypt:/etc/letsencrypt" -v "$B/acme:/var/www/acme" "${CERTBOT_IMAGE:-certbot/certbot:v3.0.1}")
SERVER=(); [ -n "${ACME_SERVER:-}" ] && SERVER=(--server "$ACME_SERVER" ${ACME_INSECURE:+--no-verify-ssl})
live="$B/letsencrypt/live/${NAMES[0]}"

install() {
  [ -s "$live/fullchain.pem" ] || { echo "cert: no certificate yet (run issue)" >&2; return 1; }
  local tmp; tmp="$(mktemp -d)"
  cp -L "$live/fullchain.pem" "$tmp/server.crt"; cp -L "$live/privkey.pem" "$tmp/server.key"; cp -L "$live/chain.pem" "$tmp/ca.crt"
  for n in "${NAMES[@]}"; do
    grep -q "does match" <<< "$(openssl x509 -in "$tmp/server.crt" -noout -checkhost "$n")" || { echo "cert: certificate does not cover $n" >&2; rm -rf "$tmp"; return 1; }
  done
  # rewrite in place: nginx and the apps bind-mount these files, so their inodes must stay
  for f in server.crt server.key ca.crt; do cat "$tmp/$f" > "$B/tls/$f"; done
  rm -rf "$tmp"; rm -f "$B/tls/ca.key"
  if grep -qx nginx <<< "$($COMPOSE ps --status running --services 2>/dev/null)"; then
    $COMPOSE exec -T nginx nginx -t -q && $COMPOSE exec -T nginx nginx -s reload
  fi
  echo "cert: installed, valid until $(openssl x509 -in "$B/tls/server.crt" -noout -enddate | cut -d= -f2)"
  echo "cert: restart web, api and worker at a quiet moment to reload the CA bundle ($COMPOSE restart web api worker)"
}

case "${1:-}" in
  issue)
    email="${2:?usage: demo-cert.sh issue EMAIL}"
    args=(); for n in "${NAMES[@]}"; do args+=(-d "$n"); done
    "${CERTBOT[@]}" certonly --webroot -w /var/www/acme "${args[@]}" --cert-name "${NAMES[0]}" \
      --agree-tos -m "$email" --non-interactive --no-eff-email "${SERVER[@]}"
    install ;;
  renew)
    before="$(sha256sum "$live/fullchain.pem" 2>/dev/null | cut -c1-64)"
    "${CERTBOT[@]}" renew --non-interactive --webroot -w /var/www/acme "${SERVER[@]}"
    after="$(sha256sum "$live/fullchain.pem" | cut -c1-64)"
    if [ "$before" != "$after" ]; then install; else echo "cert: not due"; fi ;;
  install) install ;;
  *) echo "usage: demo-cert.sh issue EMAIL | renew | install" >&2; exit 2 ;;
esac
