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
| 3 | Bootstrap SQL (operator steps the API does not offer) | To do |
| 4 | Fictional data seed through the EstatePro API | To do |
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
- Keycloak is the only place attendee e-mail addresses are kept (DM-D5).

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
4. **Expiry is enforced by a job, not by Keycloak.** Keycloak has no built-in account
   expiry. Between the expiry time and the next `evaluators-expire` run an evaluator can
   still sign in: run it hourly (step 7), so the worst case is about 1 hour plus 5 minutes.
   `evaluators-active` already excludes them at the expiry time.
5. **Immediate cut-off in EstatePro** (without waiting for the token to expire) is a
   membership change in the EstatePro database: suspending the membership refuses the very
   next request. Evaluators all share one read-only company, so an individual evaluator
   cannot be cut off that way; the 5-minute window above applies.
6. **First sign-in of owner and accountant accounts**: enrolling the authenticator gives
   `amr` = `pwd` only; owner screens open after signing in once more (step 1).
7. **Rotation and password history**: the realm refuses any of the last 3 passwords, so a
   rotation must use a new secret; the script reports a reused one as unchanged.

## Tests

- `tests/test-realm.sh` (Docker; Playwright for part 2): throwaway Keycloak, import,
  configure twice, then checks the seeder token and a browser sign-in with an enrolled
  authenticator.
- `tests/test-identity.sh` (Docker, Playwright, about 15 minutes): 52 checks of roster
  rules, creation, idempotent sync, drift correction, seed accounts outside and during a
  reset (including failed and interrupted resets), client and role restrictions, password
  rotation, evaluator expiry and revocation, and a gitleaks scan of the repository.
  Random passwords in a temporary directory, deleted on exit.
