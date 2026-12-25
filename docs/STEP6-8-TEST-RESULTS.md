# Steps 6 to 8 test results

Recorded on 25 December 2026 in a cloud development container (Docker, 4 CPUs, 15 GB), from
application release `178a19f3642a0f8ac4225038b75e444fb4b58762` (application `main`,
unmodified). **Nothing was deployed**: every result below comes from local Compose stacks
with the rehearsal names (`demo.estatepro.test` and so on) and local certificates.

## Summary

| Check | Result |
|---|---|
| Container suite `tests/test-containers.sh` (steps 5 to 7) | **191 passed, 0 failed** (46 min) |
| Regression `tests/test-realm.sh` | passed (realm import, configuration twice, seeder token, browser sign-in with authenticator) |
| Regression `tests/test-identity.sh` | **57 passed, 0 failed** |
| Regression `tests/test-tenancy.sh` (real EstatePro API) | **98 passed, 0 failed** |
| Regression `tests/test-seed.sh` (real EstatePro API) | **89 passed, 0 failed** (outside the reset window 62, inside 11) |
| ShellCheck (warnings and errors) on every script | clean |
| gitleaks on the files committed | no leaks found (64 files; `build/`, which holds the generated secrets, is gitignored and not committed) |
| `systemd-analyze verify` on the units | no errors apart from the `/opt/estatepro-demo` paths not existing in the test container |

## Requirements of the approval message, and where each is shown

| Requirement | Evidence |
|---|---|
| Authentication, MFA, company isolation | Container suite F (browser sign-ins with an authenticator through nginx; `container-checks.mjs` isolation checks), J3 (the same checks inside every full verification); `test-tenancy.sh` (API and row-level security, forged tokens, role escalation) |
| Landlord and tenant portal access | Container suite F (portal sign-ins after EstatePro's own invitation workflow); `test-seed.sh` |
| Evaluator restrictions and account expiry | J3 (evaluator copy read-only); L1–L5 (real browser session refused 22 s after expiry, Keycloak account disabled, membership suspended, account deleted); `test-identity.sh`, `test-tenancy.sh` |
| Nightly resets, failure recovery, data restoration | M0–M15: nightly in 398–428 s, restore, fallback (exit 75), double failure stays offline (exit 1), checksum, recovery, lock, retention |
| Real file storage and malware scanning | J3 (uploads through the public storage name to SeaweedFS, EICAR detected by ClamAV and the document blocked); V21 in every verification (no infected or unscanned document in the demo data) |
| No real payments or external communications | Container suite C and G; V4–V8 in every verification (guard, nothing delivered, no internet from the application, egress proxy refusals including mail ports); N1–N6 (host firewall) |
| Network isolation and container security | Container suite B, C, D; N1–N6 |
| Failed security checks not bypassed | `demo-edge.sh online` refuses while verification fails (K7: scanner stopped); the nightly reset never opens the edge on a failed verification (M10–M11) |

## Problems found by these tests and fixed (no check was relaxed)

1. **Storage not ready after a restart.** A snapshot restarts SeaweedFS; its S3 port accepts
   connections a few seconds after the container reports "running", so one full verification
   saw a 502 (V10) and the nightly reset correctly fell back (exit 75). Fix: a health check on
   the storage container, so every `up --wait` waits for the S3 port.
2. **Evaluator timer unit missing its settings.** Run by systemd without the demo's
   environment, `enforce-access.sh` could not find the Keycloak admin password and failed
   (exit 1, which would have raised an alert). Fix: the unit loads `bin/demo-env.sh`; checked
   from an empty environment.
3. **Keycloak account console.** It allowed whoever signs in with a shared demo persona to
   change that persona's password or authenticator. It is no longer served (404, V9);
   required actions at sign-in still work.
4. **nginx and changing container addresses.** nginx now resolves its upstreams at request
   time, so it keeps working when a container is recreated and can be reloaded while the
   application is stopped during a reset.
5. **Snapshots.** `pg_dump`/`pg_restore` fails on the application's PostGIS generated columns
   (function not found under the restore's empty search path). Snapshots therefore use a
   database copy inside PostgreSQL (`CREATE DATABASE … TEMPLATE`), plus a checksummed tar of
   the storage volume.
6. Test-harness note: the Keycloak sign-in tests use a placeholder callback on a reserved
   `.test` name; the test browser follows the redirect and its request fails (the sandbox
   proxy logged the refusals). The comments that said it was "never contacted" were
   corrected. This is the test browser on the test host, not the application or the demo stack.
7. Test-suite faults (not product faults): a Keycloak helper sourced into the suite turned on
   errexit; the order of sections left a deliberate EICAR file in place before the
   verification tests.

## Manual rehearsal on the long-running local stack

- `demo-up.sh` from initialised settings: 2 min 06 s, all services healthy.
- Nightly reset: 317 s (rebuild about 2 min 40 s, seed about 1 min 45 s, snapshot 26 s, full
  verification 58/58, restore about 33 s, smoke 45/45, edge online). Snapshot: 6 leases, 20
  documents, anchor date 2026-12-25.
- Fallback (seed account password file removed): exit 75, previous snapshot restored, online.
- Double failure (plus storage copy corrupted): exit 1, "storage copy checksum mismatch",
  edge offline, outside clients refused (403).
- Restore after a guided session: about 48–52 s. One run of the smoke verification right after
  a restore failed once and passed on the automatic retry 20 s later; the cause was not
  identified (the storage readiness fix above is the likely one), and `edge online` keeps the
  retry and logs the first failures.
- Evaluator expiry, real browser session: refused 18 s after expiry.
- Kill switch: 8 s.
- Host firewall: nginx outbound blocked (curl exit 60 before, 28 after), egress proxy 443
  still connects, mail ports dropped and logged, inbound unchanged.
- Certificate: issued and installed by `demo-cert.sh` from a local ACME test server (Pebble
  v2.6.0 built from source); nginx served it with all three names. The rehearsal certificates
  were then put back and the test state deleted. A real Let's Encrypt issue needs the real
  domain and is part of the deployment.

## Resources measured (idle, rehearsal stack)

ClamAV 1.0 GB, Keycloak 780 MB, PostgreSQL 185 MB, web 160 MB, SeaweedFS 130 MB, API 100 MB,
worker 70 MB, egress proxy 45 MB, nginx 6 MB: about 2.5 GB. Memory limits add up to about
9 GB. Images about 5.2 GB.

## Outstanding limitations (not resolved by these steps)

- Not deployed: DNS, a real certificate, real client addresses through the provider's network,
  the provider firewall and on-machine upload and scanning must be checked on the VM with
  `demo-verify.sh` (docs/DEPLOYMENT.md §6).
- ClamAV signature updates through the egress proxy: policy verified, a real download not
  observed (no internet in the test container).
- Evaluator expiry is bounded (about 15–25 s; measured 18 s and 22 s), not exact.
- Automated CI security testing of this repository is not set up; the suites run locally.
- No WAF/CDN or bot protection; IP allow-list and nginx rate limits only.
- Penetration test (#21), production identity provider decision (#6), infrastructure review
  (#28): open; required before any public demo or production use, not claimed here.
- Single machine, no high availability; no basemap tiles.

## Container suite output, steps 6 and 7 sections

```
== M. resets (step 7)
ok   M0 nightly rebuild from the used stack: fresh data, verified, online in 398s (target under 600 s)
ok   M1 golden snapshot taken
ok   M2 a snapshot leaves the demo online
ok   M3 restore after a session completes and the edge reopens (79s)
ok   M4 the session's changes are gone (documents back to the snapshot)
ok   M5 web sessions are cleared by a restore
ok   M6 seed identities stay disabled after a restore
ok   M7 nightly rebuild with today's dates, verification and restore in 428s (target under 600 s)
ok   M8 nightly ran the full verification
ok   M9 the new snapshot carries today's anchor date
ok   M10 a failed rebuild falls back to the previous snapshot and stays online (exit 75)
ok   M11 rebuild and fallback both failing: the demo stays offline (exit 1)
ok   M12 a corrupted snapshot is detected by its checksum
ok   M13 the operator recovers with a restore
ok   M14 only one reset at a time
ok   M15 three snapshots at most are kept
== J. deployment verification (step 6)
ok   J1 smoke verification passes on the seeded stack
ok   J2 smoke verification changes no data
ok   J3 full verification passes (API checks in a reset window, uploads, EICAR)
ok   J4 verification fails on a wrong or untrusted certificate
ok   J5 restore discards the test documents of the full verification
== K. edge switch and kill switch (step 7)
ok   K1 edge offline: outside clients refused
ok   K2 edge offline: the demo's own network still served (resets, verification)
ok   K3 the offline state and its reason are recorded
ok   K4 the offline state survives re-running demo-init
ok   K5 edge online after the smoke verification passed
ok   K6 outside clients served again
ok   K7 edge stays offline when verification fails (scanner stopped)
ok   K8 kill switch: edge offline, every evaluator disabled, sessions ended (10s)
ok   K9 edge back online after the kill switch
== L. evaluator expiry (step 7)
ok   L1 a real evaluator signs in through the browser and reads the evaluator copy
ok   L2 the open session is refused 22s after expiry (timer every 15 s)
ok   L3 the Keycloak account is disabled at expiry
ok   L4 the EstatePro membership is suspended
ok   L5 the evaluator's account is deleted at the end (attendee data)
== N. host firewall (step 7)
ok   N1 nginx can no longer open connections out of the machine (curl exit 60 -> 28)
ok   N2 the egress proxy still reaches port 443 (signature downloads)
ok   N3 the egress proxy cannot reach mail ports (25)
ok   N4 clients still reach the demo
ok   N5 refused attempts are counted and logged (12 packets)
ok   N6 applying again is idempotent (one jump rule)
```

Sections A to I (step 5 checks, rerun with these changes): 149 + 1 passed, 0 failed.
