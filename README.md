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
| 5 | Docker images, Compose, nginx, egress proxy | To do |
| 6 | Verification script (acceptance checks) | To do |
| 7 | Nightly reset job with rollback | To do |
| 8 | Deployment guide (steps, DNS records, secrets) | To do |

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
| `evaluators-expire` | Disables every evaluator whose `evaluator_expires_at` has passed and ends their sessions. Idempotent. To run hourly (step 7 adds the timer). |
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
   step 3: `bin/enforce-access.sh` runs every minute and, besides disabling the Keycloak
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

`bin/enforce-access.sh`, every minute (timer in step 7) and after each reset: disables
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
- No egress firewall yet (step 5).
- Still open, not resolved by this step: exact-time evaluator expiry (above); automated CI
  security testing (the suites run locally, not in CI); real file-storage and upload
  verification on the deployed storage. The tests use local SeaweedFS and ClamAV, which
  proves the upload and scanning path locally only.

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
