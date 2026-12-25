#!/usr/bin/env bash
# Step 5 verification: the whole demo on the Compose stack (deploy/compose.yaml), from the
# unmodified application images, as an operator would run it. A throwaway stack with its own
# project name, ports, subnets and secrets runs beside any other; it is removed at the end
# (KEEP=1 keeps it). Needs the images from bin/demo-build.sh, Docker, and Playwright for the
# browser sign-ins.
#   A. start-up from nothing (migrations, realm, accounts, bootstrap, guard, health)
#   B. container hardening and secrets handling
#   C. network isolation and egress restrictions
#   D. the nginx edge (names, TLS, blocked Keycloak admin, body limit, headers)
#   E. the outbound guard refuses to start the API or worker with an unsafe setting
#   F. the demo workflow: seeding through the API, invitations captured, browser sign-ins with
#      MFA through nginx, portals, evaluator read-only, company isolation, uploads and malware
#      scanning on real storage (tests/container-checks.mjs inside the stack)
#   G. no outbound communication and no financial action
#   H. recovery: a crashed service restarts; stop and start keeps the data; seeding again
#      changes nothing; the edge can be closed to every client and opened again
#   I. the sign-in rate limit
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
T="${TEST_DIR:-$(mktemp -d /tmp/estatepro-demo-ct.XXXXXX)}"
export DEMO_BUILD_DIR="$T/build" DEMO_PROJECT=estatepro-demo-ct
export DEMO_HOST=demo.estatepro.test ID_HOST=id.estatepro.test FILES_HOST=files.estatepro.test
export HTTPS_PORT="${CT_HTTPS_PORT:-18443}" HTTP_PORT="${CT_HTTP_PORT:-18088}" BIND_ADDRESS=127.0.0.1
export FRONTEND_SUBNET=10.89.11.0/24 AV_EGRESS_SUBNET=10.89.13.0/24
export DEMO_ALLOW_CIDRS="127.0.0.1/32 172.16.0.0/12 192.168.0.0/16"
ORIGIN="https://$DEMO_HOST:$HTTPS_PORT"
HOSTS="$DEMO_HOST=127.0.0.1,$ID_HOST=127.0.0.1,$FILES_HOST=127.0.0.1"
pass=0; fail=0
ok() { echo "ok   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL $1${2:+ ($2)}"; fail=$((fail + 1)); }
expect() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got '$2', want '$3'"; fi; }
# Requests to the stack go straight to it, never through an HTTP proxy of this machine.
unset HTTPS_PROXY HTTP_PROXY https_proxy http_proxy ALL_PROXY all_proxy
CURL=(curl -s --noproxy '*' --cacert "$DEMO_BUILD_DIR/tls/ca.crt" --resolve "$DEMO_HOST:$HTTPS_PORT:127.0.0.1" --resolve "$ID_HOST:$HTTPS_PORT:127.0.0.1" --resolve "$FILES_HOST:$HTTPS_PORT:127.0.0.1")
code() { "${CURL[@]}" -o /dev/null -w '%{http_code}' "$@"; }

cleanup() {
  if [ "${KEEP:-0}" = 1 ]; then echo "kept: . bin/demo-env.sh with DEMO_BUILD_DIR=$DEMO_BUILD_DIR"; return; fi
  $COMPOSE down -v --remove-orphans >/dev/null 2>&1 || true
  rm -rf "$T"
}
trap cleanup EXIT

echo "== A. start-up from nothing"
bash "$ROOT/bin/demo-init.sh" > "$T/init.log" 2>&1 && ok "A1 demo-init: secrets, certificates and settings generated" || { bad "A1 demo-init" "$(tail -3 "$T/init.log")"; exit 1; }
# shellcheck disable=SC1091
. "$ROOT/bin/demo-env.sh"
p="$($COMPOSE config --format json | python3 -c 'import json,sys;print(json.load(sys.stdin)["name"])')"
expect "A2 a separate Compose project for this test" "$p" "$DEMO_PROJECT"
start=$(date +%s)
if bash "$ROOT/bin/demo-up.sh" > "$T/up.log" 2>&1; then ok "A3 demo-up: the whole stack starts ($(( $(date +%s) - start ))s)"; else bad "A3 demo-up" "$(tail -15 "$T/up.log")"; exit 1; fi
grep -q "migrate: release .*, 47 applied now, 47 in total" "$T/up.log" && ok "A4 all 47 application migrations applied once, recorded with their checksums" || bad "A4 migrations" "$(grep migrate: "$T/up.log")"
grep -q "ensure: 15 created" "$T/up.log" && ok "A5 the 15 roster accounts created in Keycloak" || bad "A5 accounts" "$(grep ensure: "$T/up.log")"
for s in api worker; do
  [ "$($COMPOSE logs "$s" 2>/dev/null | grep -c "outbound guard: passed")" -ge 1 ] && ok "A6 $s ran the outbound guard before starting" || bad "A6 $s guard at start-up"
done
unhealthy="$($COMPOSE ps --format '{{.Service}} {{.State}} {{.Health}}' | awk '$2!="running" || ($3!="" && $3!="healthy")')"
expect "A7 every service running (and healthy where it has a health check)" "$unhealthy" ""
again="$($COMPOSE run --rm -T migrate 2>&1 | grep 'migrate:')"
[[ "$again" == *", 0 applied now, 47 in total" ]] && ok "A8 migrations are not applied twice" || bad "A8 migrations re-run" "$again"

echo "== B. container hardening and secrets"
cid() { $COMPOSE ps -aq "$1"; }
for s in postgres migrate keycloak seaweedfs clamav egress api worker web nginx; do
  j="$(docker inspect "$(cid "$s")")"
  caps="$(jq -r '.[0].HostConfig.CapDrop | join(",")' <<< "$j")"
  nnp="$(jq -r '.[0].HostConfig.SecurityOpt | join(",")' <<< "$j")"
  priv="$(jq -r '.[0].HostConfig.Privileged' <<< "$j")"
  [ "$caps" = ALL ] && [[ "$nnp" == *no-new-privileges:true* ]] && [ "$priv" = false ] \
    && ok "B1 $s: every capability dropped (only listed ones added back), no-new-privileges, not privileged" || bad "B1 $s hardening" "$caps $nnp $priv"
done
for s in postgres migrate keycloak seaweedfs clamav egress api worker web nginx; do
  lim="$(docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.PidsLimit}}' "$(cid "$s")")"
  [[ "$lim" =~ ^[1-9][0-9]*\ 512$ ]] && ok "B1b $s: memory and process limits ($lim)" || bad "B1b $s limits" "$lim"
done
for s in migrate api worker web nginx; do
  expect "B2 $s: read-only root file system" "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$(cid "$s")")" true
done
for s in api worker web; do
  expect "B3 $s runs as the unprivileged node user" "$(docker exec "$(cid "$s")" id -un)" node
  docker exec "$(cid "$s")" sh -c 'touch /app/x' 2>/dev/null && bad "B4 $s cannot change its application files" || ok "B4 $s cannot change its application files"
done
leak=0
for s in api worker web keycloak migrate; do
  env_dump="$(docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$(cid "$s")")"
  while read -r f; do v="$(cat "$f")"; [ ${#v} -ge 16 ] && [[ "$env_dump" == *"$v"* ]] && leak=$((leak + 1)); done < <(find "$DEMO_BUILD_DIR/secrets" -type f)
done
expect "B5 no secret or account password appears in any container's configuration (Docker secrets files only)" "$leak" 0
expect "B6 the build directory with the secrets is private to its owner" "$(stat -c %a "$DEMO_BUILD_DIR")$(stat -c %a "$DEMO_BUILD_DIR/secrets")" 700700
ign="$(cd "$ROOT" && git check-ignore build/secrets/x build/compose.env 2>&1)"
[ "$ign" = "$(printf 'build/secrets/x\nbuild/compose.env')" ] && ok "B7 build/ (secrets, certificates, settings) is ignored by git" || bad "B7 build/ ignored by git" "$ign"
docker exec "$(cid api)" sh -c 'cat /run/secrets/DATABASE_URL >/dev/null && ! cat /run/secrets/POSTGRES_PASSWORD 2>/dev/null' && ok "B8 the API holds only its own secrets (not the database superuser's)" || bad "B8 API secrets scope"
docker exec "$(cid web)" sh -c '! ls /run/secrets/DATABASE_URL /run/secrets/STORAGE_SECRET_ACCESS_KEY 2>/dev/null' && ok "B9 the web app holds no API database or storage credentials" || bad "B9 web secrets scope"

echo "== C. network isolation and egress"
published="$(docker ps --filter "label=com.docker.compose.project=$DEMO_PROJECT" --format '{{.Names}} {{.Ports}}' | grep -- '->' | awk '{print $1}')"
expect "C1 only nginx publishes ports" "$published" "$DEMO_PROJECT-nginx-1"
binds="$(docker port "$(cid nginx)" | awk '{print $3}' | cut -d: -f1 | sort -u)"
expect "C2 nginx is bound to the configured address only (127.0.0.1 here)" "$binds" 127.0.0.1
for n in frontend backend av_egress; do
  expect "C3 network $n is internal (no route outside the machine)" "$(docker network inspect -f '{{.Internal}}' "${DEMO_PROJECT}_$n")" true
done
for s in api worker web keycloak postgres seaweedfs clamav; do
  r="$(docker exec "$(cid "$s")" cat /proc/net/route | awk 'NR>1 && $2=="00000000"' | wc -l)"
  expect "C4 $s has no default route" "$r" 0
done
probe='const s=require("net").connect({host:"1.1.1.1",port:443,timeout:4000});s.on("connect",()=>{console.log("connected");process.exit(0)});s.on("timeout",()=>{console.log("timeout");process.exit(0)});s.on("error",e=>{console.log(e.code);process.exit(0)})'
for s in api worker web; do
  out="$(docker exec "$(cid "$s")" node -e "$probe")"
  [ "$out" != connected ] && ok "C5 $s cannot open a connection to an outside address ($out)" || bad "C5 $s reached 1.1.1.1"
  out="$(docker exec "$(cid "$s")" node -e 'fetch("https://example.com").then(r=>console.log("reached",r.status)).catch(e=>console.log(e.cause?.code||e.message))')"
  [[ "$out" != reached* ]] && ok "C6 $s cannot reach an outside web service ($out)" || bad "C6 $s reached example.com"
done
out="$(docker exec "$(cid api)" node -e 'require("dns").lookup("egress",e=>console.log(e?e.code:"resolved"))')"
[[ "$out" == ENOTFOUND || "$out" == EAI_AGAIN ]] && ok "C7 the application cannot even resolve the egress proxy ($out)" || bad "C7 egress proxy resolvable from the API" "$out"
docker exec "$(cid postgres)" bash -c 'timeout 5 bash -c "exec 3<>/dev/tcp/1.1.1.1/443"' 2>/dev/null && bad "C8 database reached an outside address" || ok "C8 the database cannot reach an outside address"
for port in 5432 8080 9000 3000 3100 8333 3310 3128; do
  (exec 3<>/dev/tcp/127.0.0.1/$port) 2>/dev/null && bad "C9 port $port answered on this machine" "unexpected listener: check nothing else uses it" || ok "C9 internal service port $port is not reachable from the host"
done
sq() { docker exec "$(cid clamav)" sh -c "printf '$1' | nc -w 5 egress 3128 | head -1"; }
expect "C10 egress proxy refuses any other site (HTTPS)" "$(sq 'CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n' | awk '{print $2}')" 403
expect "C11 egress proxy refuses plain HTTP to any other site" "$(sq 'GET http://example.com/ HTTP/1.1\r\nHost: example.com\r\n\r\n' | awk '{print $2}')" 403
expect "C12 egress proxy refuses mail ports, even to the allowed host" "$(sq 'CONNECT database.clamav.net:25 HTTP/1.1\r\nHost: database.clamav.net:25\r\n\r\n' | awk '{print $2}')" 403
expect "C13 egress proxy refuses mail submission ports" "$(sq 'CONNECT smtp.example.com:587 HTTP/1.1\r\nHost: smtp.example.com:587\r\n\r\n' | awk '{print $2}')" 403
allowed="$(sq 'CONNECT database.clamav.net:443 HTTP/1.1\r\nHost: database.clamav.net:443\r\n\r\n' | awk '{print $2}')"
[ "$allowed" != 403 ] && ok "C14 egress proxy lets the scanner's signature host through policy (upstream answer here: ${allowed:-none})" || bad "C14 signature host refused"
denied="$($COMPOSE exec -T egress cat /var/log/squid/access.log | grep -c TCP_DENIED)"
[ "$denied" -ge 4 ] && ok "C15 refusals are logged by the egress proxy ($denied)" || bad "C15 refusals logged" "$denied"
out="$(docker exec "$(cid api)" node -e 'require("net").connect({host:"egress",port:3128}).on("error",e=>console.log(e.code)).on("connect",()=>console.log("connected"))')"
[ "$out" != connected ] && ok "C16 the API cannot use the egress proxy ($out)" || bad "C16 API reached the egress proxy"

echo "== D. the nginx edge"
expect "D1 web app served over TLS" "$(code "$ORIGIN/sign-in")" 200
expect "D2 demo realm's sign-in discovery served" "$(code "https://$ID_HOST:$HTTPS_PORT/realms/estatepro-demo/.well-known/openid-configuration")" 200
for path in /admin/ /admin/master/console/ /realms/master/ /realms/master/protocol/openid-connect/token /health/ready /metrics /realms/estatepro-demo/../master/; do
  expect "D3 Keycloak $path not served" "$(code --path-as-is "https://$ID_HOST:$HTTPS_PORT$path")" 404
done
expect "D4 token endpoint refused from outside the demo network" "$(code -X POST "https://$ID_HOST:$HTTPS_PORT/realms/estatepro-demo/protocol/openid-connect/token")" 403
expect "D5 the application API is not exposed (no API host name)" "$(code "$ORIGIN/api/v1/health")" 404
"${CURL[@]}" -k --resolve "unknown.example:$HTTPS_PORT:127.0.0.1" -o /dev/null "https://unknown.example:$HTTPS_PORT/" && bad "D6 an unknown host name was served" || ok "D6 an unknown host name is refused at the TLS handshake"
expect "D7 plain HTTP redirects to HTTPS" "$(curl -s --noproxy '*' -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $DEMO_HOST" "http://127.0.0.1:$HTTP_PORT/x")" "301 $ORIGIN/x"
"${CURL[@]}" --tls-max 1.1 -o /dev/null "$ORIGIN/" 2>/dev/null && bad "D8 TLS 1.1 accepted" || ok "D8 TLS below 1.2 refused"
h="$("${CURL[@]}" -D - -o /dev/null "$ORIGIN/sign-in" | tr -d '\r')"
for header in "strict-transport-security: max-age=31536000" "x-robots-tag: noindex, nofollow" "content-security-policy: default-src 'self'" "x-frame-options: DENY" "x-content-type-options: nosniff"; do
  grep -qi "^$header" <<< "$h" && ok "D9 header $header" || bad "D9 header $header"
done
grep -qi '^server: nginx$' <<< "$h" && ok "D10 nginx does not reveal its version" || bad "D10 server header" "$(grep -i ^server <<< "$h")"
big="$(head -c 2000000 /dev/zero | "${CURL[@]}" -o /dev/null -w '%{http_code}' -X POST --data-binary @- "$ORIGIN/auth/csrf")"
expect "D11 request bodies over 1 MB refused by the web host" "$big" 413
expect "D12 storage refuses unsigned requests" "$(code "https://$FILES_HOST:$HTTPS_PORT/estatepro-demo-media/")" 403
expect "D13 the issuer is the public sign-in name" "$("${CURL[@]}" "https://$ID_HOST:$HTTPS_PORT/realms/estatepro-demo/.well-known/openid-configuration" | jq -r .issuer)" "https://$ID_HOST:$HTTPS_PORT/realms/estatepro-demo"

echo "== E. the outbound guard at start-up (fail closed)"
for s in api worker; do
  out="$($COMPOSE run --rm --no-deps -T -e GEOCODER_PROVIDER=nominatim "$s" true 2>&1)"; rc=$?
  [ "$rc" = 78 ] && [[ "$out" == *"startup refused"* ]] && ok "E1 $s refuses to start with an external geocoder (exit 78)" || bad "E1 $s geocoder" "$rc ${out: -200}"
done
out="$($COMPOSE run --rm --no-deps -T -e STORAGE_ENDPOINT=https://s3.amazonaws.com api true 2>&1)"; rc=$?
[ "$rc" = 78 ] && ok "E2 the API refuses to start with outside object storage" || bad "E2 storage" "$rc ${out: -200}"
out="$($COMPOSE run --rm --no-deps -T -e KEY_PROVIDER=aws-kms api true 2>&1)"; rc=$?
[ "$rc" = 78 ] && ok "E3 the API refuses to start with an outside key service" || bad "E3 key service" "$rc ${out: -200}"
out="$($COMPOSE run --rm --no-deps -T -e SMTP_HOST=smtp.example.com api true 2>&1)"; rc=$?
[ "$rc" = 78 ] && ok "E4 the API refuses to start with a mail server setting" || bad "E4 mail setting" "$rc ${out: -200}"
$COMPOSE run --rm --no-deps -T api true > /dev/null 2>&1 && ok "E5 with the demo's own settings the guard passes" || bad "E5 normal settings"

echo "== F. the demo workflow"
if bash "$ROOT/bin/seed-demo.sh" --compose > "$T/seed.log" 2>&1 && grep -q "^seed: complete" "$T/seed.log"; then ok "F1 fictional data seeded through the API inside the stack"; else bad "F1 seed" "$(grep -v '^ Container' "$T/seed.log" | tail -8)"; fi
expect "F2 portal invitations captured, not sent (8)" "$(grep -c '^captured (not sent)' "$T/seed.log")" 8
expect "F3 captured invitations are on this machine only, private to their owner" "$(find "$DEMO_BUILD_DIR/capture" -name '*.txt' | wc -l) $(stat -c %a "$DEMO_BUILD_DIR/capture")" "8 700"
q() { $DEMO_PSQL -X -At -v ON_ERROR_STOP=1 -c "$1"; }
expect "F4 every seeded document stored and scanned clean (20)" "$(q "SELECT scan_status || ':' || count(*) FROM document_versions GROUP BY scan_status")" clean:20
G="$(q "SELECT id FROM companies WHERE slug = 'harbourline-demo'")"; V="$(q "SELECT id FROM companies WHERE slug = 'harbourline-demo-evaluator'")"
expect "F5 evaluator copy is read-only outside a reset" "$(q "SELECT status FROM companies WHERE id = '$V'")" read_only
bash "$ROOT/bin/reset-window.sh" run -- bash -c "bash '$ROOT/sql/bootstrap.sh' finish >/dev/null && $DEMO_NODE '$ROOT/tests/container-checks.mjs' $G $V" > "$T/checks.log" 2>&1
while read -r line; do case "$line" in "ok "*) ok "F6 ${line#ok }" ;; "FAIL "*) bad "F6 ${line#FAIL }" ;; esac; done < "$T/checks.log"
grep -q "reset window closed" "$T/checks.log" && ok "F7 reset window closed again after the checks" || bad "F7 reset window" "$(tail -3 "$T/checks.log")"
signin() { # email password-file totp-file path [company]; spaced: sign-in pages allow 10 a minute per address
  sleep 8
  COMPANY="${5:-}" NODE_PATH="$(npm root -g)" node "$ROOT/tests/web-signin.cjs" "$ORIGIN" "$1" "$(cat "$DEMO_BUILD_DIR/secrets/accounts/$2")" "$T/$3" "$4" "$HOSTS"
}
j="$(signin landlord.one@example.org seed_landlord1_password l1.totp /portal/landlord)"
[ "$(jq -r .outcome <<< "$j")" = signed_in ] && [ -s "$T/l1.totp" ] && ok "F8 landlord signs in through nginx and enrols an authenticator app (MFA)" || bad "F8 landlord first sign-in" "$(jq -r '.message // .url' <<< "$j")"
[ "$(jq -r .stepUp <<< "$j")" = true ] && ok "F8b EstatePro itself required the second factor before opening the company (a sign-in that only enrolled it was not enough)" || bad "F8b MFA step-up required" "$(jq -r .stepUp <<< "$j")"
[[ "$(jq -r .text <<< "$j")" == *"Palm Court Apartments (demo)"* ]] && ok "F9 landlord portal shows the landlord's fictional property (through web app, API and database)" || bad "F9 landlord portal" "$(jq -r '.text' <<< "$j" | cut -c1-200)"
sc="$(jq -r '[.cookies[] | select(.name|startswith("__Host-ep_session"))][0] | "\(.httpOnly) \(.secure) \(.sameSite)"' <<< "$j")"
expect "F10 the web session cookie is __Host-, HttpOnly, Secure, SameSite=Lax" "$sc" "true true Lax"
j="$(signin landlord.one@example.org seed_landlord1_password l1.totp /portal/landlord)"
[ "$(jq -r .outcome <<< "$j")" = signed_in ] && [[ "$(jq -r .url <<< "$j")" == "$ORIGIN/portal/landlord" ]] && ok "F11 landlord signs in again with a one-time code (MFA)" || bad "F11 landlord MFA sign-in" "$(jq -r '.message // .url' <<< "$j")"
j="$(signin tenant.one@example.org seed_tenant1_password t1.totp /portal/tenant)"
t="$(jq -r .text <<< "$j")"
[[ "$t" == *"Palm Court Apartments (demo) · A1"* ]] && ok "F12 tenant signs in through nginx and sees their fictional lease" || bad "F12 tenant portal" "$(jq -r '.message // .text' <<< "$j" | cut -c1-200)"
[[ "$t" == *"DEMONSTRATION ONLY"* && "$t" == *"Do not send money"* ]] && ok "F13 payment instructions are marked fictional: do not send money" || bad "F13 payment instructions warning"
j="$(signin tenant.one@example.org seed_tenant1_password t1.totp /portal/landlord)"
[[ "$(jq -r .text <<< "$j")" != *"Your properties"* ]] && ok "F14 a tenant does not get the landlord portal" || bad "F14 tenant in landlord portal" "$(jq -r .url <<< "$j")"
j="$(signin presenter@example.com presenter_password presenter.totp / "Harbourline Demo Properties Ltd")"
[ "$(jq -r .outcome <<< "$j")" = signed_in ] && [ -s "$T/presenter.totp" ] && [[ "$(jq -r .url <<< "$j")" != *sign-in* ]] && ok "F15 presenter (staff) signs in with MFA through nginx" || bad "F15 presenter sign-in" "$(jq -r '.message // .url' <<< "$j")"
j="$(signin presenter@example.com presenter_password presenter.totp / "Harbourline Demo Properties Ltd (evaluator copy)")"
[[ "$(jq -r .text <<< "$j")" == *"This company is read-only"* ]] && ok "F16 in the evaluator copy the web app shows the company as read-only" || bad "F16 read-only notice" "$(jq -r '.message // .text' <<< "$j" | cut -c1-200)"
j="$(signin demo.pm@example.com demo_pm_password pm.totp / "Harbourline Demo Properties Ltd")"
[ "$(jq -r .outcome <<< "$j")" = signed_in ] && [[ "$(jq -r .url <<< "$j")" != *sign-in* ]] && ok "F17 demo property manager signs in through nginx" || bad "F17 demo PM sign-in" "$(jq -r '.message // .url' <<< "$j")"

echo "== G. no outbound communication, no financial action"
out="$(bash "$ROOT/bin/outbound-guard.sh" --delivered-only 2>&1)" && ok "G1 nothing delivered, paid out or published (webhooks, messages, notifications, payouts, statements, outbox)" || bad "G1 delivered check" "$out"
passed="$($COMPOSE exec -T egress cat /var/log/squid/access.log | grep -v TCP_DENIED | grep -v ' database.clamav.net:443 ' | wc -l)"
expect "G2 the egress proxy let nothing out except the scanner's signature host" "$passed" 0
for s in api worker; do
  n="$($COMPOSE logs "$s" 2>/dev/null | grep -ciE 'smtp|sendmail|twilio|stripe|paystack|webhook deliver' || true)"
  expect "G3 $s logged no mail, SMS, payment or webhook delivery attempt" "$n" 0
done

echo "== H. recovery"
# A crash, not an operator stop (Docker's restart policy rightly ignores "docker kill"/"stop").
kill -9 "$(docker inspect -f '{{.State.Pid}}' "$(cid api)")"
sleep 3
for _ in $(seq 60); do [ "$($COMPOSE ps api --format '{{.Health}}')" = healthy ] && break; sleep 2; done
expect "H1 a crashed API is restarted, re-runs its guard and becomes healthy" "$($COMPOSE ps api --format '{{.Health}}')" healthy
before="$(q "SELECT count(*) FROM properties")"
$COMPOSE down > /dev/null 2>&1
bash "$ROOT/bin/demo-up.sh" > "$T/up2.log" 2>&1 && ok "H2 the stack stops and starts again" || bad "H2 restart" "$(tail -8 "$T/up2.log")"
expect "H3 data kept across a stop and start" "$(q "SELECT count(*) FROM properties")" "$before"
grep -q "0 applied now, 47 in total" "$T/up2.log" && ok "H4 restart applies no migration twice" || bad "H4 migrations on restart"
bash "$ROOT/bin/seed-demo.sh" --compose > "$T/seed2.log" 2>&1 && grep -q "^seed: complete" "$T/seed2.log" && ok "H5 seeding again succeeds" || bad "H5 seed again" "$(tail -5 "$T/seed2.log")"
expect "H6 seeding again creates nothing twice" "$(q "SELECT count(*) FROM properties")" "$before"
DEMO_ALLOW_CIDRS="192.0.2.0/24" bash "$ROOT/bin/demo-init.sh" > /dev/null && $COMPOSE up -d --force-recreate nginx > /dev/null 2>&1; sleep 2
expect "H7 the edge closed to every client outside the access list (403)" "$(code "$ORIGIN/sign-in")" 403
bash "$ROOT/bin/demo-init.sh" > /dev/null && $COMPOSE up -d --force-recreate nginx > /dev/null 2>&1; sleep 2
expect "H8 and opened again" "$(code "$ORIGIN/sign-in")" 200

echo "== I. rate limit (last: it uses up this address's sign-in allowance)"
limited=0
for _ in $(seq 40); do [ "$(code "https://$ID_HOST:$HTTPS_PORT/realms/estatepro-demo/protocol/openid-connect/auth?client_id=estatepro-web")" = 429 ] && limited=$((limited + 1)); done
[ "$limited" -gt 0 ] && ok "I1 sign-in pages are rate limited per client ($limited of 40 rapid requests refused)" || bad "I1 sign-in rate limit"

echo
echo "containers: $pass passed, $fail failed"
[ "$fail" = 0 ]
