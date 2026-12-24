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
| 2 | Identity script (demo accounts, seed accounts, evaluators) | To do |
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

## Tests

- `tests/test-realm.sh` (Docker; Playwright for part 2): throwaway Keycloak, import,
  configure twice, then checks the seeder token and a browser sign-in with an enrolled
  authenticator.
