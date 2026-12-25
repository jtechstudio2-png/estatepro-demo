#!/usr/bin/env bash
# Deployment verification (step 6): checks the running demo on the machine it runs on.
#   demo-verify.sh smoke   read-only; changes no data. Run after every reset, before the edge
#                          opens (bin/demo-edge.sh online), and at any time
#   demo-verify.sh full    smoke, then the API checks inside a reset window: evaluator
#                          read-only and isolation, real uploads through the public storage
#                          name, malware scanning (EICAR). These WRITE test documents, so the
#                          nightly reset runs them before restoring the golden snapshot
# Prints "ok ..." / "FAIL ..." lines and exits 1 if anything failed. It goes through the real
# nginx edge (from the demo network, and from this machine with --resolve, so it also works
# before DNS points at the machine), the real containers and the real API; nothing is mocked.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/bin/demo-env.sh"
MODE="${1:-smoke}"
case "$MODE" in smoke|full) ;; *) echo "usage: demo-verify.sh smoke|full" >&2; exit 2 ;; esac
E="$DEMO_BUILD_DIR/compose.env"; [ -f "$E" ] || { echo "verify: run bin/demo-init.sh first" >&2; exit 1; }
env_value() { grep "^$1=" "$E" | cut -d= -f2-; }
DEMO_HOST="$(env_value DEMO_HOST)"; ID_HOST="$(env_value ID_HOST)"; FILES_HOST="$(env_value FILES_HOST)"
HTTPS_PORT="$(env_value HTTPS_PORT)"; HTTP_PORT="$(env_value HTTP_PORT)"; SUFFIX="$(env_value PORT_SUFFIX)"
ADDR="$(env_value BIND_ADDRESS)"; [ "$ADDR" = 0.0.0.0 ] && ADDR=127.0.0.1
fails=0; checks=0
ok() { checks=$((checks + 1)); echo "ok   $*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); echo "FAIL $1${2:+ ($2)}"; }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', expected '$3'"; fi; }
CURL=(curl -s --noproxy '*' --max-time 15 --cacert "$DEMO_BUILD_DIR/tls/ca.crt"
  --resolve "$DEMO_HOST:$HTTPS_PORT:$ADDR" --resolve "$ID_HOST:$HTTPS_PORT:$ADDR" --resolve "$FILES_HOST:$HTTPS_PORT:$ADDR")
code() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@"; }
q() { $DEMO_PSQL -X -At -v ON_ERROR_STOP=1 -c "$1" 2>/dev/null; }
cid() { $COMPOSE ps -q "$1"; }
ORIGIN="https://$DEMO_HOST$SUFFIX"; IDP="https://$ID_HOST$SUFFIX"

echo "== services"
for s in postgres keycloak seaweedfs clamav egress api worker web nginx; do
  st="$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$(cid "$s")" 2>/dev/null)"
  case "$st" in "running healthy"|"running ") ok "V1 $s is running${st#running }" ;; *) bad "V1 $s" "${st:-not running}" ;; esac
done
rel="$($COMPOSE exec -T api cat /app/RELEASE 2>/dev/null)"
expect "V2 the API runs the configured release" "$rel" "$(env_value RELEASE)"
pub="$(docker ps --filter "label=com.docker.compose.project=$(env_value COMPOSE_PROJECT_NAME)" --format '{{.Names}} {{.Ports}}' | grep -- '->' | awk '{print $1}' | sed 's/.*-\(nginx\)-.*/\1/' | sort -u | tr '\n' ' ')"
expect "V3 only nginx publishes ports" "$pub" "nginx "

echo "== outbound safeguards"
$GUARD_CMD > /dev/null 2>&1 && ok "V4 the outbound guard passes with the running settings" || bad "V4 outbound guard"
bash "$ROOT/bin/outbound-guard.sh" --delivered-only > /dev/null 2>&1 && ok "V5 nothing has been delivered outside (outbox, notifications)" || bad "V5 delivered check"
for s in api worker web; do
  out="$(docker exec "$(cid "$s")" node -e 'fetch("https://example.com",{signal:AbortSignal.timeout(8000)}).then(r=>console.log("reached",r.status)).catch(e=>console.log(e.cause?.code||e.name))' 2>&1)"
  [[ "$out" != reached* ]] && ok "V6 $s cannot reach the internet ($out)" || bad "V6 $s reached the internet"
done
sq() { docker exec "$(cid clamav)" sh -c "printf '$1' | nc -w 5 egress 3128 | head -1" 2>/dev/null | tr -d '\r'; }
expect "V7 the egress proxy refuses other sites" "$(sq 'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n' | awk '{print $2}')" 403
expect "V8 the egress proxy refuses mail ports" "$(sq 'CONNECT smtp.example.com:25 HTTP/1.1\r\nHost: smtp.example.com:25\r\n\r\n' | awk '{print $2}')" 403

echo "== edge (through nginx)"
# Routing and blocking, seen from the demo network (allowed even while the edge is offline):
IN=(docker exec "$(cid nginx)" curl -s --max-time 15 --cacert /etc/nginx/tls/ca.crt -o /dev/null -w '%{http_code}')
expect "V9 web app answers over TLS" "$("${IN[@]}" "$ORIGIN/sign-in")" 200
expect "V9 sign-in discovery answers" "$("${IN[@]}" "$IDP/realms/estatepro-demo/.well-known/openid-configuration")" 200
for path in /admin/ /admin/master/console/ /realms/master/ /realms/estatepro-demo/account/ /realms/estatepro-demo/account/credentials /metrics /health/ready; do
  expect "V10 Keycloak $path not served" "$("${IN[@]}" --path-as-is "$IDP$path")" 404
done
expect "V10 storage refuses unsigned requests" "$("${IN[@]}" "https://$FILES_HOST$SUFFIX/estatepro-demo-media/")" 403
# From outside the demo network (this machine's own address is not on the access list):
expect "V11 token endpoint refused from outside the demo network" "$(code -X POST "$IDP/realms/estatepro-demo/protocol/openid-connect/token")" 403
expect "V12 HTTP redirects to HTTPS" "$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' -H "Host: $DEMO_HOST" "http://$ADDR:$HTTP_PORT/")" 301
"${CURL[@]}" --resolve "unknown.example:$HTTPS_PORT:$ADDR" -k -o /dev/null "https://unknown.example:$HTTPS_PORT/" && bad "V13 unknown name served" || ok "V13 unknown host names refused at the TLS handshake"
served="$(openssl s_client -connect "$ADDR:$HTTPS_PORT" -servername "$DEMO_HOST" -CAfile "$DEMO_BUILD_DIR/tls/ca.crt" </dev/null 2>/dev/null)"
grep -q "Verify return code: 0 (ok)" <<< "$served" && ok "V14 the served certificate verifies" || bad "V14 served certificate does not verify" "$(grep 'Verify return' <<< "$served")"
end="$(openssl x509 -noout -enddate <<< "$served" | cut -d= -f2)"
days=$(( ( $(date -d "${end:-now}" +%s) - $(date +%s) ) / 86400 ))
[ "$days" -ge 14 ] && ok "V14 the served certificate is valid for $days more days" || bad "V14 served certificate expires in $days days" "renew: bin/demo-cert.sh"
for n in "$DEMO_HOST" "$ID_HOST" "$FILES_HOST"; do
  grep -q "does match" <<< "$(openssl x509 -noout -checkhost "$n" <<< "$served")" && ok "V15 certificate covers $n" || bad "V15 certificate does not cover $n"
done
iss="$($COMPOSE exec -T web node -e "fetch('$IDP/realms/estatepro-demo/.well-known/openid-configuration').then(r=>r.json()).then(j=>console.log(j.issuer)).catch(e=>console.log('error',e.cause?.code||e.message))" 2>&1)"
expect "V16 the issuer is the public sign-in name (seen by the web app)" "$iss" "$IDP/realms/estatepro-demo"

echo "== data and identities"
bash "$ROOT/sql/bootstrap.sh" check - > /dev/null 2>&1 && ok "V17 companies, roles and roster match identity/accounts.tsv" || bad "V17 bootstrap check" "run sql/bootstrap.sh check"
expect "V18 the evaluator copy is read-only" "$(q "SELECT status FROM companies WHERE slug = 'harbourline-demo-evaluator'")" read_only
expect "V19 the guided company is active" "$(q "SELECT status FROM companies WHERE slug = 'harbourline-demo'")" active
n="$(q "SELECT count(*) FROM leases")"; [ "${n:-0}" -gt 0 ] && ok "V20 fictional dataset present ($n leases)" || bad "V20 dataset missing" "$n"
bad_scan="$(q "SELECT count(*) FROM document_versions WHERE scan_status NOT IN ('clean')")"
expect "V21 no infected or unscanned document in the demo data" "$bad_scan" 0
real="$(q "SELECT count(*) FROM contacts WHERE primary_email IS NOT NULL AND primary_email::text !~* '@([a-z0-9-]+\.)*(example\.(com|org|net)|example)$'")"
expect "V22 contact e-mail addresses only use reserved example domains (RFC 2606)" "$real" 0
seed_on="$(bash "$ROOT/identity/manage-users.sh" seed status 2>/dev/null | grep -c 'enabled=True' || true)"
expect "V23 seed and verification identities are disabled outside a reset" "$seed_on" 0
nginx_ok="$($COMPOSE exec -T nginx nginx -t 2>&1 | grep -c 'successful')"
expect "V24 nginx configuration is valid" "$nginx_ok" 1

if [ "$MODE" = full ]; then
  echo "== API checks inside a reset window (writes test documents)"
  G="$(q "SELECT id FROM companies WHERE slug = 'harbourline-demo'")"; V="$(q "SELECT id FROM companies WHERE slug = 'harbourline-demo-evaluator'")"
  log="$(mktemp)"
  bash "$ROOT/bin/reset-window.sh" run -- bash -c "bash '$ROOT/sql/bootstrap.sh' finish >/dev/null && $DEMO_NODE '$ROOT/tests/container-checks.mjs' $G $V" > "$log" 2>&1
  while read -r line; do case "$line" in "ok "*) ok "V25 ${line#ok }" ;; "FAIL "*) bad "V25 ${line#FAIL }" ;; esac; done < "$log"
  grep -q "^ok " "$log" || bad "V25 API checks did not run" "$(tail -5 "$log")"
  grep -q "reset window closed" "$log" && ok "V26 reset window closed again" || bad "V26 reset window" "$(tail -3 "$log")"
  expect "V27 the evaluator copy is read-only again" "$(q "SELECT status FROM companies WHERE id = '$V'")" read_only
  rm -f "$log"
fi

echo "verify ($MODE): $((checks - fails)) passed, $fails failed"
[ "$fails" -eq 0 ]
