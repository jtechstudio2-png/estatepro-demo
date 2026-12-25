# Step 5 test results

Recorded on 25 December 2026 in a cloud development container (Docker 4 CPUs, 15 GB), from
application release `178a19f3642a0f8ac4225038b75e444fb4b58762` (application `main`,
unmodified). Nothing was deployed.

## Image build (clean, build cache emptied first)

`EXTRA_CA_FILE=… BUILD_NETWORK=host bin/demo-build.sh`: exit 0 in 147 s. Images:
`estatepro-demo/api` (API and worker, about 536 MB, user `node`), `estatepro-demo/web`
(about 1.7 GB, user `node`), `estatepro-demo/migrate` (user `postgres`), each tagged with the
release commit and `:current`. The earlier pnpm build problem does not occur: install with
`--frozen-lockfile`, the packages' own build scripts, then `pnpm deploy --prod --legacy`
(with the proxy CA available to that step as well as to the install step).

## Container suite: `tests/test-containers.sh`: 150 passed, 0 failed

A throwaway Compose stack (own project, ports, subnets, secrets), removed afterwards.

```
== A. start-up from nothing
ok   A1 demo-init: secrets, certificates and settings generated
ok   A2 a separate Compose project for this test
ok   A3 demo-up: the whole stack starts (161s)
ok   A4 all 47 application migrations applied once, recorded with their checksums
ok   A5 the 15 roster accounts created in Keycloak
ok   A6 api ran the outbound guard before starting
ok   A6 worker ran the outbound guard before starting
ok   A7 every service running (and healthy where it has a health check)
ok   A8 migrations are not applied twice
== B. container hardening and secrets
ok   B1 postgres: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 migrate: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 keycloak: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 seaweedfs: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 clamav: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 egress: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 api: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 worker: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 web: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1 nginx: every capability dropped (only listed ones added back), no-new-privileges, not privileged
ok   B1b postgres: memory and process limits (1073741824 512)
ok   B1b migrate: memory and process limits (268435456 512)
ok   B1b keycloak: memory and process limits (1610612736 512)
ok   B1b seaweedfs: memory and process limits (536870912 512)
ok   B1b clamav: memory and process limits (3221225472 512)
ok   B1b egress: memory and process limits (268435456 512)
ok   B1b api: memory and process limits (805306368 512)
ok   B1b worker: memory and process limits (805306368 512)
ok   B1b web: memory and process limits (1073741824 512)
ok   B1b nginx: memory and process limits (268435456 512)
ok   B2 migrate: read-only root file system
ok   B2 api: read-only root file system
ok   B2 worker: read-only root file system
ok   B2 web: read-only root file system
ok   B2 nginx: read-only root file system
ok   B3 api runs as the unprivileged node user
ok   B4 api cannot change its application files
ok   B3 worker runs as the unprivileged node user
ok   B4 worker cannot change its application files
ok   B3 web runs as the unprivileged node user
ok   B4 web cannot change its application files
ok   B5 no secret or account password appears in any container's configuration (Docker secrets files only)
ok   B6 the build directory with the secrets is private to its owner
ok   B7 build/ (secrets, certificates, settings) is ignored by git
ok   B8 the API holds only its own secrets (not the database superuser's)
ok   B9 the web app holds no API database or storage credentials
== C. network isolation and egress
ok   C1 only nginx publishes ports
ok   C2 nginx is bound to the configured address only (127.0.0.1 here)
ok   C3 network frontend is internal (no route outside the machine)
ok   C3 network backend is internal (no route outside the machine)
ok   C3 network av_egress is internal (no route outside the machine)
ok   C4 api has no default route
ok   C4 worker has no default route
ok   C4 web has no default route
ok   C4 keycloak has no default route
ok   C4 postgres has no default route
ok   C4 seaweedfs has no default route
ok   C4 clamav has no default route
ok   C5 api cannot open a connection to an outside address (ENETUNREACH)
ok   C6 api cannot reach an outside web service (EAI_AGAIN)
ok   C5 worker cannot open a connection to an outside address (ENETUNREACH)
ok   C6 worker cannot reach an outside web service (EAI_AGAIN)
ok   C5 web cannot open a connection to an outside address (ENETUNREACH)
ok   C6 web cannot reach an outside web service (EAI_AGAIN)
ok   C7 the application cannot even resolve the egress proxy (EAI_AGAIN)
ok   C8 the database cannot reach an outside address
ok   C9 internal service port 5432 is not reachable from the host
ok   C9 internal service port 8080 is not reachable from the host
ok   C9 internal service port 9000 is not reachable from the host
ok   C9 internal service port 3000 is not reachable from the host
ok   C9 internal service port 3100 is not reachable from the host
ok   C9 internal service port 8333 is not reachable from the host
ok   C9 internal service port 3310 is not reachable from the host
ok   C9 internal service port 3128 is not reachable from the host
ok   C10 egress proxy refuses any other site (HTTPS)
ok   C11 egress proxy refuses plain HTTP to any other site
ok   C12 egress proxy refuses mail ports, even to the allowed host
ok   C13 egress proxy refuses mail submission ports
ok   C14 egress proxy lets the scanner's signature host through policy (upstream answer here: 503)
ok   C15 refusals are logged by the egress proxy (4)
ok   C16 the API cannot use the egress proxy (EAI_AGAIN)
== D. the nginx edge
ok   D1 web app served over TLS
ok   D2 demo realm's sign-in discovery served
ok   D3 Keycloak /admin/ not served
ok   D3 Keycloak /admin/master/console/ not served
ok   D3 Keycloak /realms/master/ not served
ok   D3 Keycloak /realms/master/protocol/openid-connect/token not served
ok   D3 Keycloak /health/ready not served
ok   D3 Keycloak /metrics not served
ok   D3 Keycloak /realms/estatepro-demo/../master/ not served
ok   D4 token endpoint refused from outside the demo network
ok   D5 the application API is not exposed (no API host name)
ok   D6 an unknown host name is refused at the TLS handshake
ok   D7 plain HTTP redirects to HTTPS
ok   D8 TLS below 1.2 refused
ok   D9 header strict-transport-security: max-age=31536000
ok   D9 header x-robots-tag: noindex, nofollow
ok   D9 header content-security-policy: default-src 'self'
ok   D9 header x-frame-options: DENY
ok   D9 header x-content-type-options: nosniff
ok   D10 nginx does not reveal its version
ok   D11 request bodies over 1 MB refused by the web host
ok   D12 storage refuses unsigned requests
ok   D13 the issuer is the public sign-in name
== E. the outbound guard at start-up (fail closed)
ok   E1 api refuses to start with an external geocoder (exit 78)
ok   E1 worker refuses to start with an external geocoder (exit 78)
ok   E2 the API refuses to start with outside object storage
ok   E3 the API refuses to start with an outside key service
ok   E4 the API refuses to start with a mail server setting
ok   E5 with the demo's own settings the guard passes
== F. the demo workflow
ok   F1 fictional data seeded through the API inside the stack
ok   F2 portal invitations captured, not sent (8)
ok   F3 captured invitations are on this machine only, private to their owner
ok   F4 every seeded document stored and scanned clean (20)
ok   F5 evaluator copy is read-only outside a reset
ok   F6 C1 evaluator reads the evaluator copy through the API
ok   F6 C2 evaluator cannot create records (read-only company)
ok   F6 C3 evaluator cannot change settings
ok   F6 C4 evaluator refused the guided company (company isolation)
ok   F6 C5 a guided-company record is not visible through the evaluator copy
ok   F6 C6 the evaluator copy's records are separate from the guided company's
ok   F6 C7 upload URL is the public storage name over TLS (through nginx)
ok   F6 C8 a clean fictional PDF is stored and scanned clean
ok   F6 C9 the EICAR test file is detected as infected by the scanner
ok   F6 C10 an infected file cannot be downloaded
ok   F6 C11 storage refuses an unsigned request for a stored file
ok   F7 reset window closed again after the checks
ok   F8 landlord signs in through nginx and enrols an authenticator app (MFA)
ok   F8b EstatePro itself required the second factor before opening the company (a sign-in that only enrolled it was not enough)
ok   F9 landlord portal shows the landlord's fictional property (through web app, API and database)
ok   F10 the web session cookie is __Host-, HttpOnly, Secure, SameSite=Lax
ok   F11 landlord signs in again with a one-time code (MFA)
ok   F12 tenant signs in through nginx and sees their fictional lease
ok   F13 payment instructions are marked fictional: do not send money
ok   F14 a tenant does not get the landlord portal
ok   F15 presenter (staff) signs in with MFA through nginx
ok   F16 in the evaluator copy the web app shows the company as read-only
ok   F17 demo property manager signs in through nginx
== G. no outbound communication, no financial action
ok   G1 nothing delivered, paid out or published (webhooks, messages, notifications, payouts, statements, outbox)
ok   G2 the egress proxy let nothing out except the scanner's signature host
ok   G3 api logged no mail, SMS, payment or webhook delivery attempt
ok   G3 worker logged no mail, SMS, payment or webhook delivery attempt
== H. recovery
ok   H1 a crashed API is restarted, re-runs its guard and becomes healthy
ok   H2 the stack stops and starts again
ok   H3 data kept across a stop and start
ok   H4 restart applies no migration twice
ok   H5 seeding again succeeds
ok   H6 seeding again creates nothing twice
ok   H7 the edge closed to every client outside the access list (403)
ok   H8 and opened again
== I. rate limit (last: it uses up this address's sign-in allowance)
ok   I1 sign-in pages are rate limited per client (19 of 40 rapid requests refused)
containers: 150 passed, 0 failed
```

## Regression suites (unchanged suites, run after the Step 5 changes)

| Suite | Result |
|---|---|
| `tests/test-realm.sh` | passed |
| `tests/test-identity.sh` | 57 passed, 0 failed |
| `tests/test-tenancy.sh` | 98 passed, 0 failed |
| `tests/test-seed.sh` | 89 passed, 0 failed (outside 62, window 11, plus runner checks) |

ShellCheck (`-S warning`) clean on every shell script; gitleaks: no leaks in the committed
files or in the history. The application repository was not changed (clean, `178a19f`).

## Not verifiable in this environment

- A real ClamAV signature update through the egress proxy: this environment has no
  internet. The proxy's policy is verified (C10 to C14); the scanner used the signatures
  bundled in its image.
- A real public certificate, DNS and a host firewall: deployment guide (step 8).
