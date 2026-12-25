# EstatePro demo

Infrastructure, fictional data and checks for the EstatePro commercial demo, kept separate
from the application repository (ESTATEPRO-MASTER-DEVELOPMENT) as decision DM-D3 requires.
The approved plan is `docs/demo/DEMO-ARCHITECTURE-AND-SECURITY-PLAN.md` on the application
repository's `demo/plan` branch (DM-D1 to DM-D10).

Nothing here changes the application. The demo runs unmodified application images built
from an approved, merged release; only configuration differs.

**Status: being rebuilt step by step. Nothing is deployed.**

| Step | Content | State |
|---|---|---|
| 1 | Keycloak realm and post-import configuration | Tested (`tests/test-realm.sh`) |
| 2 | Identity script (demo accounts, seed accounts, evaluators) | Tested (`tests/test-identity.sh`) |
| 3 | Company bootstrap, memberships, role isolation | Tested (`tests/test-tenancy.sh`) |
| 4 | Fictional data seed through the EstatePro API, portal invitations | Tested (`tests/test-seed.sh`) |
| 5 | Docker images, Compose, nginx, egress proxy, network isolation | Tested (`tests/test-containers.sh`) |
| 6 | Deployment verification (`bin/demo-verify.sh`) | Tested (`tests/test-containers.sh` J) |
| 7 | Nightly reset, golden snapshot, fallback, evaluator expiry timer, kill switch, host firewall | Tested (`tests/test-containers.sh` K–N) |
| 8 | Deployment and handover guide | `docs/DEPLOYMENT.md` (not yet deployed: needs the product owner's hosting decisions) |

## Identity (step 1)

- `identity/keycloak/realm-estatepro-demo.json`: the demo realm. No self-registration, no
  password reset by e-mail, brute-force protection, a 14-character password policy, short
  token lifetimes. Two clients:
  - `estatepro-web`: the web app, public client, authorisation code with PKCE only.
  - `estatepro-seeder`: the reset job only, confidential, password grant, reachable only on
    the demo server's private network.
  Both add the API audience (`estatepro-api-demo`) and the `amr` claim. The realm file
  defines no client scopes or flows on purpose: listing them stops Keycloak creating its
  built-in ones (`basic`, `profile`, `email` and the standard flows).
- `identity/configure-realm.sh`: run after import. Copies the built-in browser flow to
  `browser-amr`, gives its password and one-time-code steps the references `pwd` and `otp`,
  and binds it, so that tokens show a second factor in `amr`. The EstatePro API requires
  one for company owners, office administrators and accountants. Idempotent.
- `identity/lib.sh`: runs Keycloak's admin CLI inside the Keycloak container.

Known behaviour: on a user's first sign-in, while enrolling the authenticator app, `amr` is
only `pwd`. The presenter must sign out and in once more before owner screens open.

## Accounts (step 2)

- `identity/accounts.tsv`: the one roster of fixed demo identities (fictional names,
  `example.com` / `example.org` only). It holds the NAME of each account's secret file,
  never a password. Step 3 reads the same file for EstatePro memberships.
- `identity/manage-users.sh`: the only tool that changes demo accounts.

| Command | Effect |
|---|---|
| `validate` | Checks the roster: fictional addresses, no duplicates, owner/office admin/accountant must enrol an authenticator, reset identities never hold those roles, portal accounts are landlord or tenant. |
| `ensure` | Creates missing accounts; corrects names, verified flag, enabled state and the `demo-seed` role where they differ; changes nothing else. Never touches the password of an existing account. Removes `demo-seed` from anyone not in the roster's reset identities. Lists unmanaged accounts. |
| `rotate-passwords [EMAIL]` | Sets passwords from the secret files and ends the account's sessions. A secret equal to a recent password is reported as unchanged (the realm keeps a 3-password history). |
| `seed run -- COMMAND` | Enables the reset identities, runs the reset, and disables them again on success, failure or interruption (exit, INT, TERM). Exit code is the command's. |
| `seed enable` / `disable` / `status` | Manual control; `disable` also ends their sessions. |
| `evaluator-add EMAIL "NAME" [DAYS] [--mfa]` | 1–14 days (DM-D5), default 14. Random temporary password shown once, to be delivered out of band and changed at first sign-in. |
| `evaluator-renew EMAIL DAYS` | New expiry, 1–14 days from now; re-enables. |
| `evaluators-expire` | Disables every evaluator whose `evaluator_expires_at` has passed and ends their sessions. Idempotent. Run every 15 s by `deploy/systemd/estatepro-demo-access.timer`. |
| `evaluator-remove EMAIL` | Ends sessions and deletes the account. |
| `evaluators-active` / `evaluators-list` | Who still has access / everyone with expiry. |

Controls set by `identity/configure-realm.sh`:

- Seed and verification identities hold the realm role `demo-seed`. The seeder client's
  password grant refuses anyone **without** that role; the web app's sign-in refuses anyone
  **with** it. A staff, portal or evaluator password therefore cannot be turned into a token
  through the seeder client (whose password grant has no second factor), and seed
  identities cannot open the web app even while enabled.
- Portal identities (landlords, tenants) accept their portal invitations through the seeder
  client during a reset, so `seed run` gives them `demo-seed` for the reset's duration only.
- No other client accepts password grants (Keycloak's built-in `admin-cli` does by default).
- Evaluator expiry is the user-profile attribute `evaluator_expires_at`, visible to and
  editable by administrators only. Keycloak 26 silently drops attributes its profile does
  not declare, so the script declares it.
- Keycloak is the authoritative record of evaluators (DM-D5). EstatePro links a sign-in to a
  user by verified e-mail, so each evaluator also has a user row and membership in the demo
  database (step 3); the nightly reset rebuilds that database from Keycloak's list of
  evaluators still allowed, so ended evaluators do not survive a reset there.

What decides access in EstatePro itself (company membership and role, the read-only
evaluator company) is set by the bootstrap SQL in step 3; roles in the roster are checked
here and applied there.

### Limitations: tokens already issued, sessions, revocation

Measured against Keycloak 26.0.7 and the EstatePro web app's session code (main, 06fb486).

1. **An access token already issued stays valid until it expires: at most 5 minutes.**
   The EstatePro API checks tokens by signature and expiry, without asking Keycloak, so
   disabling, expiring or rotating an account does not cancel an access token already in
   use. The realm's access-token lifetime is 300 s, so that is the longest window (test
   check 8m). Shortening it further means more frequent refreshes.
2. **Refresh tokens and sessions end at once.** Disabling (`evaluators-expire`,
   `seed disable`, `ensure` on drift), rotating a password and removing an evaluator all
   end the account's Keycloak sessions; its refresh tokens are then refused (test checks 7c, 8j).
3. **The web app follows within that window.** The web app keeps its own session but
   renews the access token through Keycloak shortly before it expires, and signs the user
   out when the refresh is refused (`apps/web/src/server/session.ts`). A revoked user
   therefore loses the web app within one access-token lifetime.
4. **Expiry needs an enforcement run; Keycloak has no account expiry.** Superseded by
   step 3: `bin/enforce-access.sh` runs every 15 s and, besides disabling the Keycloak
   account, suspends the evaluator's EstatePro membership, which the API refuses on the
   very next request. See "Evaluator expiry" below for the layers and the remaining window.
5. **Immediate cut-off in EstatePro** is a membership change in the EstatePro database:
   suspending the membership refuses the very next request (step 3, tests 4c, 5b, 6o).
   Each evaluator has an individual membership, so one evaluator can be cut off alone.
6. **First sign-in of owner and accountant accounts**: enrolling the authenticator gives
   `amr` = `pwd` only; owner screens open after signing in once more (step 1).
7. **Rotation and password history**: the realm refuses any of the last 3 passwords, so a
   rotation must use a new secret; the script reports a reused one as unchanged.

## Companies, memberships and role isolation (step 3)

`sql/bootstrap.sh` sets up what the EstatePro API does not offer. It reads the same roster
(`identity/accounts.tsv`) that `identity/manage-users.sh` applies in Keycloak, so a role
exists in one place only.

| Command | Effect |
|---|---|
| `apply` | Provisions both companies with EstatePro's own `provision-company` command if absent (owner: the roster's `company_owner`), then in ONE transaction: company statuses, the two demo roles, users, memberships and office links. Idempotent: a second run prints `no changes`. Any error leaves the database untouched. |
| `check [EVALUATORS]` | Read-only. Exit 1 with one line per problem: wrong company status, missing, extra or changed membership (role, status, MFA flag), an MFA role held by someone who does not enrol a second factor, an evaluator not allowed by Keycloak, extra permissions on a demo role, any change to a system role. |
| `seed-memberships active\|suspended` | Opens or closes the reset window in the database. Used only by `bin/reset-window.sh`. |
| `finish` | End of seeding: the evaluator copy becomes read-only before verification. |
| `evaluators-sync [EVALUATORS]` | Evaluator memberships become exactly the list given (Keycloak's `evaluators-active`). |

Companies (fictional):

| Slug | Name | Status | Office |
|---|---|---|---|
| `harbourline-demo` | Harbourline Demo Properties Ltd | active | Accra office (demo), GH, GHS, Africa/Accra |
| `harbourline-demo-evaluator` | Harbourline Demo Properties Ltd (evaluator copy) | read_only | same |

Memberships (from the roster): presenter (`company_owner`), agents and technician in both
companies; property manager and accountant in the guided company only; seed identities
in both, **suspended** outside a reset; the verification identity and evaluators in the
evaluator copy only. Owner and accountant memberships carry `mfa_required`. Portal
memberships (landlords, tenants) come from accepted invitations in step 4, as in production.

Demo roles (company-specific; system roles are never changed):

- `demo_seed_cashier`: exactly `company.view`, `contact.view`, `lease.view`, `rent.view`,
  `payment.record`, `payment.allocate` (scope all). None of them is sensitive, so no
  step-up is needed; the reset job cannot see properties, change settings, approve work,
  export or create contacts with it.
- `demo_evaluator`: the property manager's non-sensitive `*.view` permissions minus
  `audit.view`, `billing.view`, `finance.view`, `privacy.view`, `kyc.view`. No export,
  create, update, approve or reveal permission. Recomputed on every `apply`, so a view
  permission added by a future release appears only after review.

Database security: nothing in the demo changes a policy, grant, role attribute or system
role. The API connects as `estatepro_app` (row-level security) and `estatepro_auth`
(identity resolution), exactly as in production; the tests confirm row-level security from
the runtime role (rows invisible across companies and without a company context; writes
into another company refused).

### How access is decided on every request

The API's single guard re-reads, for every request: the user (disabled or locked users are
refused), the ACTIVE membership in the company named by `X-Company-Id`, the company status
(`suspended`/`cancelled` refused; `read_only` refuses everything except GET/HEAD/OPTIONS),
MFA for owner/office admin/accountant, and the route's permission. Nothing is cached, so a
suspended membership, disabled user or suspended company is refused on the next request
even with an unexpired token (tests 4c, 5b, 5h, 5i, 6o).

Endpoints that do not check a company membership (all three verified in the code):

| Endpoint | What it checks instead |
|---|---|
| `GET /health` | Public, no data. |
| `GET /api/v1/me` | Valid token and a usable user; returns only the caller's ACTIVE memberships. |
| `POST /api/v1/portal-invitations/accept` | Verifies the sign-in token itself, then the single-use invitation token (portal onboarding). |

### Seed identities: the reset window

`bin/reset-window.sh run -- COMMAND` is the only way seed and verification identities
become usable. It enables them in Keycloak, activates their memberships, makes the
evaluator copy writable (refused if any evaluator is active in that database), runs the
reset, then always (success, failure, INT, TERM) suspends the memberships first, makes the
evaluator copy read-only and disables the Keycloak accounts. If closing fails it exits 70
with an `ALERT` line. Seed identities can never use the web app (step 2).

### Evaluator expiry

`bin/enforce-access.sh`, every 15 s (`deploy/systemd/estatepro-demo-access.timer`) and after each reset: disables
expired evaluators in Keycloak, ends their sessions, then makes EstatePro's evaluator
memberships exactly Keycloak's allowed list. If Keycloak cannot be read it changes nothing
and fails (alert). Layers, so expiry does not rest on one job:

1. Membership suspension is checked on every API request: no token-lifetime window.
2. Keycloak disable + session end: no new tokens, refresh refused.
3. The nightly reset rebuilds the evaluator copy with only the evaluators still allowed.
4. `check` (step 6 verification) fails on any evaluator not allowed by Keycloak.
5. Access tokens live 300 s, which bounds anything the layers above miss.

**Limitation:** neither Keycloak nor this EstatePro release can refuse a user at a stored
time by itself (EstatePro memberships have no end date; `estatepro_auth` bypasses
row-level security by design, so a database policy cannot add one). Between the expiry
moment and the next enforcement run, at most about one minute if the timer is healthy, an
evaluator can still work. Exact-time enforcement would need an application change (a
membership end date checked by the guard); it is not made here because the demo must not
change the application.

## Fictional dataset and portal access (step 4)

`bin/seed-demo.sh API_ENV_FILE` seeds both demo companies (the guided company and the
evaluator copy) with the same fictional dataset (`seed/dataset.mjs`). Order:

1. `bin/outbound-guard.sh` on the API's settings and build (fail closed, below).
2. `sql/bootstrap.sh apply`: roles, roster, and one fictional client bank account per company.
3. Inside `bin/reset-window.sh`: the guard again, now also on the database; staff-side
   records through the EstatePro API (`seed/seed.mjs data`); invitations captured locally
   (`bin/deliver-invitations.mjs`); portal users accept them and use the portals
   (`seed/seed.mjs portal`); evaluator copy read-only; the guard again; consistency check.

Every write goes through the unmodified EstatePro API as a seed identity with a narrow role.
The API's validation, permissions, `If-Match` versions, idempotency keys, document scanning
and row-level security all apply. The one exception is the bank account, created by SQL as
the `estatepro_app` runtime role with the company set, so row-level security and every
constraint still apply. It carries a name only: no account number, last four digits or
provider. EstatePro's API has no "create bank account" endpoint in this release.
Every step looks for what already exists first, so a run that stopped part-way is completed
by the next run, and a run on a complete dataset changes nothing.

### What the dataset contains (per company)

- People, all invented, e-mail on `example.org` only, no telephone numbers: 2 landlords,
  3 tenants, a guarantor, a seller, a buyer, a lettings applicant, 2 suppliers ("(fictional)"
  in their names).
- 3 properties in Accra with invented street names (each address marked
  "(fictional demo address)"), 6 units, ownership records.
- 2 management agreements, active, with signed fictional PDFs (each page says
  "FICTIONAL DEMONSTRATION DOCUMENT").
- 3 leases, active, with rent charges for the past months. 15 recorded receipts (GHS 69,900
  per company), allocated to charges. One lease is GHS 2,300 in arrears, from a part payment.
- 2 published listings (a flat to let, a villa for sale), 2 leads, 1 sale deal with a
  viewing and an offer.
- 4 work orders: one closed after a supplier quote and an invoice, one waiting for the
  landlord's approval (over the agreement's limit), one in progress with a staff
  technician, one reported by a tenant through the portal. Plus a planned-maintenance
  schedule (EstatePro's daily job may generate its first visit) and an inspection booked.
- Supplier insurance certificates (fictional PDFs) with expiry dates.
- Lettings settings with one payment instruction, which reads "DEMONSTRATION ONLY: this
  is a fictional account in a demo system. Do not send money to anyone because of this demo."

### Portal access: EstatePro's own invitation workflow

The seed's property manager invites the 2 landlords and 2 tenants that have demo
accounts. Each invitation's link is written to `CAPTURE_DIR` (mode 700, files mode 600,
marked "CAPTURED LOCALLY - NOT SENT"), not sent. `bin/deliver-invitations.mjs` calls
EstatePro's own token issuer, for invitations that have no token yet, so a token is never
issued twice. During the reset window each portal identity holds `demo-seed`, signs in
through the seeder client, and accepts its own invitation with EstatePro's accept endpoint.
That endpoint checks the token, expiry, withdrawal, and that the signed-in e-mail matches.

Landlords (`portal-mfa` in the roster) must enrol an authenticator. EstatePro requires a
second factor for the whole landlord portal. Keycloak refuses password grants while a
sign-in step is pending, so the "set up an authenticator" step is lifted only during the
reset window, and put back afterwards for landlords who have not enrolled. Inside the
seeder client's flow the OTP step is disabled, so seeder tokens carry `amr: pwd` only, and
EstatePro refuses them anything that needs a second factor. The landlord's cost approval
is therefore left pending for the demo: the landlord decides in the portal after an MFA
sign-in.

### Outbound communication: fail closed

What this EstatePro release can send was inspected in the built API (`apps/api/dist`):
no mail, SMS, push, webhook or payment library, and no code that sends invitation links.
Outbox events are written but nothing publishes them. The only network modules are the
token verifier (Keycloak JWKS), PostgreSQL, S3 storage, ClamAV and an optional geocoder.
`bin/outbound-guard.sh` refuses to continue unless all of these hold:

- the geocoder is off, there is no Mapbox token, and the key provider is local;
- no mail, SMS, webhook, push or payment provider setting is present;
- every network endpoint in the settings is on an internal host (`DEMO_INTERNAL_HOSTS`);
- the build imports network modules only from the reviewed list, and nothing mail-, SMS-,
  SES-, SNS-, SQS- or KMS-related;
- with the database: no webhook endpoint or delivery, message delivery, notification,
  payout or statement, and no published outbox event.

The guard runs with a clean environment built from the settings file, so the caller's
environment cannot hide a setting. The network egress block (an egress proxy that allows
no outside host) is added in step 5. Until then, the guard and the code inventory are the
safeguards.

### Financial safety

The demo records fictional receipts and allocations through EstatePro's existing lettings
features only. No Phase 9 Finance feature is used or added. EstatePro's payout,
statement, ledger, finance transaction, payment import and bank statement tables stay empty,
and the tests check this. No payment file is produced; EstatePro's bank file module reads
statements and is not used.

### Limitations (step 4)

- The bank account is the only record not created through the API (above).
- The landlord's cost approval stays pending; deciding it needs the landlord's MFA sign-in.
- The seeder client's OTP step is disabled by design (above). Seeder tokens can never
  satisfy EstatePro's second-factor checks.
- Egress restrictions: added in step 5 (below).
- Still open, not resolved by this step: exact-time evaluator expiry (above); automated CI
  security testing (the suites run locally, not in CI); real file-storage and upload
  verification on the deployed storage. The tests use local SeaweedFS and ClamAV, which
  proves the upload and scanning path locally only.

## Container stack (step 5)

All of the demo on one machine (plan §11), from **unmodified** application images built from
a committed application checkout. The demo repository adds only configuration, a start-up
check and operator scripts.

| File | Purpose |
|---|---|
| `deploy/app.Dockerfile` | Builds the API/worker, web and migration images from the application checkout as it is (`pnpm install --frozen-lockfile`, the packages' own build scripts, `pnpm deploy --prod`). The release commit is a build argument and is written into each image. |
| `deploy/entrypoint.sh` | Loads Docker secrets into the process environment, then (API and worker) runs `bin/outbound-guard.sh` on the exact settings the process will use: on any finding the container exits with 78 and never starts. |
| `deploy/postgres/migrate.sh` | One-shot: creates the demo and Keycloak databases and roles, applies the application's SQL migrations in order, records each with its SHA-256 and release in `demo_ops.applied_migrations`, refuses a changed migration, sets the four application role passwords from secrets. |
| `deploy/compose.yaml` | Services, networks, secrets, hardening, health checks, start order. |
| `deploy/nginx/` | TLS edge: three public names, access list, rate limits, security headers, Keycloak admin blocked. |
| `deploy/squid/squid.conf` | The egress proxy: the malware scanner's signature host only. |
| `deploy/clamav/freshclam.conf` | Signature updates through the egress proxy only. |
| `bin/demo-build.sh` | Builds and tags the three images (`estatepro-demo/<target>:<commit>` and `:current`). Refuses an application checkout with uncommitted changes. |
| `bin/demo-init.sh` | Writes `build/` (gitignored, mode 700): random secrets, account passwords, the TLS files, the nginx access list, the egress proxy configuration and `build/compose.env`. Keeps existing secrets. |
| `bin/demo-up.sh` | Starts the stack in order and stops at the first failure: database, migrations, Keycloak, storage, scanner, egress proxy; realm configuration and accounts; storage bucket; companies and roster; then API and worker (each guarded), web and nginx. |
| `bin/demo-env.sh` | Operator environment (source it): every operator task runs inside the stack. |

### Running it

```
bin/demo-build.sh [APP_DIR]          # a clean, committed checkout (default ../estatepro-master-development)
DEMO_HOST=demo.example.com ID_HOST=id.example.com FILES_HOST=files.example.com \
  DEMO_ALLOW_CIDRS="203.0.113.0/24" TLS_MODE=provided BIND_ADDRESS=0.0.0.0 bin/demo-init.sh
bin/demo-up.sh
. bin/demo-env.sh && bin/seed-demo.sh --compose       # fictional data, inside the reset window
```

`DEMO_ALLOW_CIDRS` is required: the client networks nginx lets in (everyone else gets 403).
`any` opens the demo to every address and must only be used with the product owner's
explicit approval of a public demo. `BIND_ADDRESS` defaults to `127.0.0.1` (this machine
only). `TLS_MODE=local` (default) creates a local CA and certificate for a private
rehearsal; browsers do not trust it. The deployment guide (step 8) covers DNS, real
certificates and the host firewall.

### Networks and egress

| Network | Internal | Members |
|---|---|---|
| `edge` | no (published ports) | nginx |
| `frontend` | yes | nginx, web, API, worker, Keycloak, SeaweedFS, tools |
| `backend` | yes | PostgreSQL, migrations, web, API, worker, Keycloak, ClamAV, tools |
| `av_egress` | yes | ClamAV, egress proxy |
| `egress` | no | egress proxy |

An internal network has no route outside the machine: the application, worker, web app,
database, Keycloak and storage have **no default route at all**, so no setting, bug or
dependency can make them send an email, an SMS, a webhook or a payment request. The only
container with an outside route besides nginx is the egress proxy, which ClamAV alone can
reach, and which allows `database.clamav.net` on port 443 and refuses everything else
(including mail ports), logging each refusal. The outbound guard (step 4) still runs at
every API and worker start, so a release that adds a network client or a setting that names
an outside service stops the demo before it serves anything.

Inside the stack the three public names resolve to nginx (network aliases), so the web app,
API and worker reach Keycloak and storage under the same names and certificates as
browsers, and pre-signed upload URLs are the public storage name. The API verifies tokens
with the realm's keys fetched from Keycloak directly over the internal network; the issuer
it requires is the public one.

### nginx (the only published service)

- Three names only (`DEMO_HOST`, `ID_HOST`, `FILES_HOST`); any other name is refused at the
  TLS handshake. TLS 1.2 and 1.3. HTTP redirects to HTTPS. HSTS, `X-Robots-Tag: noindex`,
  no version in the `Server` header; the web app adds its own CSP and security headers.
- Keycloak: only the demo realm's pages and their resources. The admin console, the admin
  API, the master realm, health and metrics are not served (404). The token endpoint
  answers only the demo's own network (the web app's server-side code exchange).
- The application API has no public name: browsers talk to the web app, which calls the
  API on the internal network.
- Storage: proxied with the Host header unchanged (signatures cover it); unsigned requests
  are refused by SeaweedFS.
- Rate limits per client address (plan §10): sign-in pages 10 per minute (burst 20),
  everything else 300 per minute; 50 connections per address; request bodies 1 MB (30 MB
  on storage, for uploads).
- Access list from `DEMO_ALLOW_CIDRS`; the demo's own containers always pass.

### Container hardening and secrets

- Every service: all Linux capabilities dropped (only the few that PostgreSQL, ClamAV,
  Squid and nginx need to switch to their unprivileged users are added back),
  `no-new-privileges`, never privileged, memory and process limits, log rotation, restart
  unless stopped.
- API, worker, web, nginx and migrations: read-only root file system; the application
  files are owned by root and the processes run as `node` (uid 1000) or `postgres`.
  Writable: small tmpfs only. The web app's SWC native addon unpacks itself into
  `~/.cache` at every start, so that one tmpfs allows execution.
- Secrets are Docker secrets (files under `/run/secrets`), never environment variables in
  the Compose configuration, never in images, never in git. Each service gets only its own:
  the API holds its three database URLs and the storage keys; the web app only its own
  database URL and session key; the database superuser password only reaches PostgreSQL and
  the migration job.
- No database, Keycloak, API, storage or scanner port is published on the machine.

Results of the Step 5 run (clean build, 150 container checks, regression suites):
`docs/STEP5-TEST-RESULTS.md`.

### Limitations (step 5)

- The egress proxy's allowed path (ClamAV signature updates) is configured and its policy
  checked, but this environment has no internet, so a real update through it was not
  observed. ClamAV here uses the signatures bundled in its image.
- nginx has an outside route (it must answer clients). Step 7 adds the host firewall
  (`bin/demo-firewall.sh`): nginx may no longer open outbound connections, the egress proxy
  only ports 80, 443 and DNS.
- The web image is large (about 1.7 GB) because the application's web package declares its
  test tooling as dependencies; the demo does not change the application to slim it.
- One Keycloak and one PostgreSQL serve both demo companies (isolation is EstatePro's own,
  tested in steps 3 to 5); no high availability, by design for a demo.
- Still open, not resolved by this step: exact-time evaluator expiry (step 2; step 7 bounds it
  at about 15–25 s with a 15 s timer, measured 18 s); automated CI
  security testing (the suites run locally, not in CI). Real file storage and upload
  verification is now covered on the container stack (SeaweedFS behind nginx, ClamAV via
  the worker, EICAR detection); it must be repeated on the deployed machine.

## Operations: verification, resets, edge and kill switch, firewall (steps 6 to 8)

| File | Purpose |
|---|---|
| `bin/demo-verify.sh smoke\|full` | Checks the running demo on its machine: services and release, outbound guard and nothing delivered, no internet from the application containers, egress refusals, nginx routing and blocked Keycloak paths (from the demo network and from outside), the certificate actually served (trust, names, days left), the issuer, roster and company states, dataset present, no infected or unscanned documents, only reserved example e-mail domains, seed identities disabled. `full` adds the API checks in a reset window (evaluator read-only and isolation, uploads through the public storage name, EICAR detection); it writes test documents, so the nightly reset runs it before restoring |
| `bin/demo-edge.sh status\|offline\|online\|kill` | Switches nginx's access list (online: the allowed networks; offline: only the demo's own containers) without dropping connections. `online` runs the smoke verification first and refuses on failure. `kill`: offline, every evaluator disabled, every Keycloak session ended (about 8 s) |
| `bin/demo-reset.sh nightly\|restore\|snapshot\|list` | `nightly`: empty database and storage, migrations, roster, fictional data through the API with today's dates, golden snapshot, full verification, restore of the snapshot, smoke verification, edge online (about 5 min). A failed rebuild falls back to the previous snapshot (exit 75); if that fails too the demo stays offline (exit 1). `restore`: back to the golden snapshot after a guided session (about 50 s). Snapshots: a database copy inside PostgreSQL (`CREATE DATABASE ... TEMPLATE`) plus a checksummed tar of the storage volume; three kept; a snapshot for another release is refused. Keycloak is not restored (accounts and authenticators stay); all sessions are ended and evaluator memberships re-applied from Keycloak |
| `bin/demo-firewall.sh apply\|remove\|status` | Host firewall in Docker's `DOCKER-USER` chain for the two networks with a route out (fixed subnets `EDGE_SUBNET`, `EGRESS_SUBNET`) |
| `bin/demo-cert.sh issue\|renew\|install` | Let's Encrypt certificate for the three names through nginx's port 80 (challenge files and redirect only); rehearsed against a local Pebble ACME server |
| `deploy/systemd/` | Firewall at boot; evaluator access every 15 s; nightly reset 03:17; daily certificate renewal; alert unit on failure |
| `docs/DEPLOYMENT.md` | Deployment and handover: decisions needed, hosting and costs, DNS, machine set-up, first start, preview access, runbook, upgrades, open items |

nginx now looks up its upstreams at request time (Docker DNS), so it keeps working when a
container comes back with another address and can be reloaded while the application is
stopped. Keycloak's account console (`/realms/estatepro-demo/account`) is not served: password
and authenticator changes happen only as required actions at sign-in, so a shared demo
persona's credentials cannot be changed by whoever signs in with them.

Results: `docs/STEP6-8-TEST-RESULTS.md`.

## Tests

- `tests/test-realm.sh` (Docker; Playwright for part 2): throwaway Keycloak, import,
  configure twice, then checks the seeder token and a browser sign-in with an enrolled
  authenticator.
- `tests/test-identity.sh` (Docker, Playwright, about 20 minutes): 57 checks of roster
  rules (including the landlord second-factor rule), creation, idempotent sync, drift correction, seed accounts outside and during a
  reset (including failed and interrupted resets), client and role restrictions, password
  rotation, evaluator expiry and revocation, and a gitleaks scan of the repository.
  Random passwords in a temporary directory, deleted on exit.
- `tests/test-tenancy.sh` (Docker, psql, Playwright; needs the API built from the
  application checkout): throwaway Keycloak and PostgreSQL, all migrations, bootstrap, the
  unmodified EstatePro API, then `tests/api-security.mjs` against the real API: bootstrap
  idempotency and drift, company isolation (API and row-level security), evaluator
  restrictions, expiry, suspended memberships/users/companies, the reset window (normal,
  failed, interrupted, failing to close, recovery), role escalation, forged tokens and
  unauthorised financial operations.
- `tests/test-seed.sh` (Docker, psql, Playwright; needs the API built from the application
  checkout): a fresh `tests/stack.sh` stack (Keycloak, PostgreSQL, SeaweedFS, ClamAV, the
  unmodified API and worker). Checks: the seed refuses unsafe settings before opening the
  window; a run killed part-way still closes the window, and the next run completes;
  a further run creates nothing; then `tests/seed-checks.mjs` against the real API, with
  real browser sign-ins (MFA for landlords, `tests/mfa-login.cjs`): exact inventory and
  relationships, business rules, tenant and landlord isolation, invitation removal,
  withdrawal, expiry, wrong person, reuse, outbound and financial checks; seed and evaluator
  restrictions inside a window; nothing open after it.
- `tests/test-containers.sh` (Docker, Playwright; needs the images from
  `bin/demo-build.sh`): a throwaway Compose stack beside any other. Start-up from nothing;
  hardening and secrets; network isolation and egress (no default routes, outside
  connections fail, egress proxy refusals including mail ports); the nginx edge (names,
  TLS, Keycloak admin blocked, token endpoint, rate limit, headers, body limit); the guard
  refusing unsafe settings at start-up; the workflow: seeding through the API, captured
  invitations, browser sign-ins with MFA through nginx (`tests/web-signin.cjs`), portals,
  then `tests/container-checks.mjs` inside the stack (evaluator read-only, company
  isolation, uploads to real storage, EICAR detection); nothing delivered or paid; recovery
  (crash restart, stop and start, seeding again, closing and reopening the edge). Steps 6
  and 7: nightly rebuild, snapshot, restore, fallback (exit 75), double failure staying
  offline (exit 1), checksum, lock and retention (M); smoke and full verification and a
  wrong certificate (J); edge offline/online, failing closed, kill switch (K); a real
  evaluator's browser session refused after expiry (L); the host firewall (N). About 46
  minutes.
