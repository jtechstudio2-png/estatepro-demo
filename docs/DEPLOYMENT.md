# EstatePro demo: deployment and handover guide (step 8)

This guide takes the demo from this repository to a **private preview** on one virtual machine,
reachable only from networks you allow. It does not cover a public demo: that needs the
product owner's explicit approval and the open items in §10 first.

Everything here runs the **unmodified EstatePro application** (`main`, built by
`bin/demo-build.sh`) with **fictional data only**. Nothing in this repository changes the
application, and the demo never sends e-mail, SMS, payments or any other outbound message.

## 1. Decisions and payments needed from the product owner

| # | Decision | Recommendation | Why it is needed |
|---|---|---|---|
| D1 | Hosting provider and account | A **new, separate** account at DigitalOcean (or Hetzner), used for nothing else (plan §3, DM-D2) | No shared credentials or networks with production |
| D2 | Machine size | 4 vCPU / 8 GB / 160 GB minimum; 8 vCPU / 16 GB for comfort (see §2) | Measured use is about 2.5 GB idle; ClamAV briefly needs about twice its 1 GB when it reloads signatures |
| D3 | Region | Frankfurt or Amsterdam (reasonable latency to both Accra and Doha); fictional data only, so not a data-residency decision | |
| D4 | Domain | A sub-domain of a domain you already own, e.g. `demo.`, `id.demo.`, `files.demo.` under it; or a new domain (about US$10–20 a year) | Three names for the TLS certificate |
| D5 | Who may connect | The public IPv4 addresses (or ranges) of the offices and people who will use the preview | The edge refuses everyone else (`DEMO_ALLOW_CIDRS`) |
| D6 | Operator | A named person who runs resets, adds and removes evaluators, and receives alerts | Plan §10, §13.2 item 8 |
| D7 | Spending | Approve the monthly cost in §2 | Plan §15.1 |

Payment is made by the product owner directly to the hosting provider (and the domain
registrar, if a new domain is bought). No payment, card or account credential is ever given to
this repository or to the demo.

## 2. Hosting recommendation and estimated monthly cost

**Recommended:** one virtual machine running the whole Compose stack, as rehearsed. Managed
services (database, storage, identity) would add cost and new integration work without making
a fictional-data preview safer.

Indicative prices (checked in December 2026 on third-party price listings, **not quotes**;
confirm on the provider's own pricing page before ordering; excluding VAT):

| Item | Option | Approx. per month |
|---|---|---|
| VM 4 vCPU / 8 GB / 160 GB (minimum) | DigitalOcean Basic | US$48 |
| VM 8 vCPU / 16 GB / 320 GB (comfortable) | DigitalOcean Basic | US$96 |
| VM 8 vCPU / 16 GB (alternative) | Hetzner CPX42, EU locations, after its 2026 price changes | about €60–70 |
| Provider backups of the VM (optional; the demo can always be rebuilt from git) | 20 % of the VM price at DigitalOcean (weekly) | US$10–19 |
| DNS | Existing DNS provider, or Cloudflare's free plan | US$0 |
| TLS certificates | Let's Encrypt | US$0 |
| Domain (only if a new one is bought) | | about US$1–2 (US$10–20 a year) |
| **Total** | | **about US$50–120 per month** |

This sits inside the plan's estimate for the guided demo plus evaluator copy (§11.2: US$60–150).
It does **not** include a paid web application firewall or CDN (see §10) or operator time, which
the plan notes is likely to cost more than the hosting.

## 3. DNS

Point three **A records** at the VM's public IPv4 address (no AAAA records: the demo is
published on IPv4 only, see §4):

```
demo.<your-domain>    A   <VM IPv4>
id.demo.<your-domain> A   <VM IPv4>      (or id.<your-domain>; any three names work)
files.demo.<your-domain> A <VM IPv4>
```

Optional but recommended: a CAA record allowing only Let's Encrypt to issue for the domain
(`<your-domain> CAA 0 issue "letsencrypt.org"`). Keep the TTL short (300 s) during set-up.
These names must not be shared with production.

## 4. Machine set-up (about one hour)

1. **Create the VM** (Ubuntu 24.04 LTS) in the separate account, with an SSH key only (no
   password log-in). Note its public IPv4 address.
2. **Provider firewall** (in the hosting console), inbound:
   - TCP 22 from the operator's address only;
   - TCP 443 from the addresses in D5 (the nginx access list enforces the same list again);
   - TCP 80 from **anywhere**: Let's Encrypt validates from changing addresses. Port 80 serves
     only the certificate challenge files and a redirect to HTTPS, even while the demo is offline;
   - nothing else. Outbound: allow all (the host firewall below restricts the containers).
3. **Updates and Docker**:
   ```
   sudo apt-get update && sudo apt-get -y upgrade && sudo apt-get -y install unattended-upgrades jq git
   curl -fsSL https://get.docker.com | sudo sh        # Docker Engine and the Compose plugin
   ```
   Keep Docker's iptables integration on (the default): published ports then keep each client's
   real address, which the access list and rate limits depend on. Do not publish the demo on
   IPv6 (Docker's IPv6 proxy would show every client as one internal address).
4. **Checkouts**, owned by root, in the paths the systemd units expect:
   ```
   sudo git clone https://github.com/jtechstudio2-png/estatepro-demo.git /opt/estatepro-demo
   sudo git clone <EstatePro application repository> /opt/estatepro-app     # read-only deploy key
   sudo git -C /opt/estatepro-app checkout <approved release tag or commit>
   ```
   Use a **read-only deploy key** for the application repository, created for this VM only.
5. **Build the images** (about 3 minutes on 4 vCPUs):
   ```
   cd /opt/estatepro-demo && sudo bin/demo-build.sh /opt/estatepro-app
   ```

## 5. First start

```
cd /opt/estatepro-demo
sudo DEMO_HOST=demo.<domain> ID_HOST=id.demo.<domain> FILES_HOST=files.demo.<domain> \
     DEMO_ALLOW_CIDRS="<office IPv4/32> <other allowed ranges>" \
     BIND_ADDRESS=0.0.0.0 bin/demo-init.sh          # secrets, a temporary local certificate, settings
sudo bin/demo-edge.sh offline "first start"           # nobody gets in until verified
sudo bin/demo-up.sh                                   # whole stack, ordered, fail-fast (about 2 min)
sudo bin/demo-cert.sh issue <operator e-mail>         # real Let's Encrypt certificate
sudo docker compose -f deploy/compose.yaml --env-file build/compose.env restart web api worker
sudo bin/demo-reset.sh nightly                        # dataset, golden snapshot, full verification, edge online
```

`demo-reset.sh nightly` ends with the smoke verification and opens the edge only if it passes.
`build/` (secrets, certificates, account passwords, snapshots) never leaves the machine: it
is mode 700, gitignored, and contains no production data.

Then install the scheduled jobs:

```
sudo cp deploy/systemd/estatepro-demo-* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now estatepro-demo-firewall.service \
     estatepro-demo-access.timer estatepro-demo-reset.timer estatepro-demo-cert.timer
sudo bin/demo-firewall.sh status
```

| Unit | What it does |
|---|---|
| `estatepro-demo-firewall.service` | Host firewall at boot: nginx may not open outbound connections; the egress proxy only 80/443/DNS |
| `estatepro-demo-access.timer` | Every 15 s: evaluators past their expiry are disabled, their sessions ended, their memberships suspended |
| `estatepro-demo-reset.timer` | 03:17 nightly: rebuild with today's dates, verify, snapshot, restore, verify, edge online (fails closed) |
| `estatepro-demo-cert.timer` | Daily certificate renewal check |
| `estatepro-demo-alert@.service` | On any failure: an alert-level journal entry and a line in `build/ALERT` |

Set the machine's time zone to the one the nightly time should follow (`timedatectl set-timezone`).

## 6. Checking the deployment

```
sudo bin/demo-verify.sh smoke     # read-only, about 15 s; run any time
sudo bin/demo-verify.sh full      # also writes test documents; run it right after a nightly reset
                                  # and then `demo-reset.sh restore` to discard them
```

Also confirm from an **allowed** network and from a **non-allowed** one (for example a phone
on mobile data):

- allowed: `https://demo.<domain>` shows the sign-in page with a valid certificate;
- not allowed: the same address answers **403**;
- `https://id.demo.<domain>/admin/` answers **404** from everywhere;
- `sudo docker compose -f deploy/compose.yaml --env-file build/compose.env logs nginx | tail`
  shows the clients' real public addresses (not 10.89.0.1).

## 7. Getting the private preview link and signing in

1. The product owner sends the operator the public IPv4 address(es) to allow (search "what is
   my IP" from the office network). The operator adds them to `DEMO_ALLOW_CIDRS`, re-runs
   `bin/demo-init.sh` with the same names, and runs `sudo docker compose ... up -d nginx`
   (or `bin/demo-edge.sh online`).
2. The preview link is `https://demo.<your-domain>`. It works only from the allowed networks.
3. **Presenter and role accounts** (fixed demo personas in `identity/accounts.tsv`): their
   passwords are generated on the machine in `build/secrets/accounts/` and are handed to the
   presenter **in person or through a password manager**, never by e-mail or chat. The
   presenter sets up an authenticator app at the first sign-in (multi-factor sign-in is
   required for the presenter and staff roles).
4. **Evaluators** (named attendees, read-only copy, 1–14 days):
   ```
   identity/manage-users.sh evaluator-add person@company.example "Full Name" 14 --mfa   # in the root shell of §8
   ```
   This prints a one-time temporary password (changed at first sign-in). Deliver it out of band.
   Access ends automatically at the expiry (measured: an open session was refused 18 s after it).
   Remove the account when the evaluation ends (`evaluator-remove`): attendee names and e-mail
   addresses are the only real personal data in the demo (plan DM-D5, DR9).
5. Nobody signs up by themselves, and there is no password-reset e-mail: the demo sends no e-mail.

## 8. Operating the demo (runbook)

Run operator commands in a root shell with the demo's settings loaded:
`sudo -i`, then `cd /opt/estatepro-demo && . bin/demo-env.sh` (the `bin/demo-*.sh` scripts load
them by themselves; `identity/` and `sql/` scripts need them).

| Task | Command (from `/opt/estatepro-demo`, with sudo) | Time |
|---|---|---|
| Reset after a guided session | `bin/demo-reset.sh restore` | about 50 s |
| Full rebuild now | `bin/demo-reset.sh nightly` | about 5–6 min |
| Take the demo offline | `bin/demo-edge.sh offline "reason"` | seconds |
| **Kill switch** (offline, all evaluators disabled, all sessions ended) | `bin/demo-edge.sh kill "reason"` | about 8 s |
| Bring it back (refused unless verification passes) | `bin/demo-edge.sh online` | about 20 s |
| Status | `bin/demo-edge.sh status`; `bin/demo-reset.sh list`; `cat build/ALERT` | |
| Evaluators | `identity/manage-users.sh evaluators-list`, `evaluator-renew`, `evaluator-remove` | |
| Egress refusals | `docker compose ... exec egress cat /var/log/squid/access.log`; `journalctl -k | grep estatepro-demo-fw` | |
| Certificate | `bin/demo-cert.sh renew` (automatic daily) | |

**Nightly reset outcomes:** exit 0, demo online with fresh data; **exit 75**, the rebuild failed
and the previous snapshot was restored (online, alert raised: investigate before the next
session); exit 1, both failed and the demo **stays offline** until the operator fixes it and runs
`bin/demo-reset.sh restore` or `nightly`.

**Monitoring:** add an external uptime check (for example the hosting provider's own, or a free
uptime service) on `https://demo.<domain>/sign-in` from an allowed address, and a daily look
at `build/ALERT` and `journalctl -p alert -t estatepro-demo`. Set a budget alert in the hosting
account (plan §10).

## 9. Upgrading to a new approved EstatePro release

1. `git -C /opt/estatepro-app fetch && git -C /opt/estatepro-app checkout <new approved tag>`
2. `bin/demo-build.sh` (refuses uncommitted application changes)
3. `bin/demo-init.sh` with the same settings (records the new release)
4. `bin/demo-edge.sh offline "upgrade"`, then `bin/demo-up.sh`, then `bin/demo-reset.sh nightly`
   (old snapshots are refused for a new release by design, so the nightly rebuild is required).

Finance (Phase 9) enters the demo only after its close-out and the independent accountant
review (plan §12, DM-D10).

## 10. What is not done, and blockers for anything beyond a private preview

| Item | Status | Needed before |
|---|---|---|
| Hosting account, region, domain, spending | **Decision by the product owner** (§1) | Private preview |
| Real deployment and on-machine verification (certificate, DNS, real client addresses, provider firewall, upload and scanning on the VM) | Rehearsed fully in containers; must be repeated on the VM with `demo-verify.sh` | Private preview |
| ClamAV signature updates through the egress proxy | Proxy policy verified; a real download could not be observed without internet in the rehearsal | Check on the VM (`docker compose logs clamav`) |
| Web application firewall / CDN, bot protection (plan §10, DM-D9) | Not provided: nginx rate limits and the IP allow-list only | Any demo open beyond allow-listed networks |
| Penetration test (#21), production identity provider decision (#6), infrastructure review (#28) | Open launch blockers | A public demo or production; not for a private preview restricted by IP |
| Automated CI security testing of this repository | Not set up (suites run locally) | Recommended before a public demo |
| Evaluator expiry exact to the second | Bounded at about 15–25 s by the 15 s timer, not exact | Acceptable for a private preview; recorded |
| Self-hosted basemap file (plan §11.1) | Not included; map tiles are not shown | If the map is to be demonstrated |
| Presenter script review by the product owner (§13.2 item 9) | Not done | First guided session |
| Single machine, no high availability | By design for a demo | |

A **public** demo (open to any address) must not be enabled without the product owner's explicit
approval, and should wait for a WAF/CDN in front, the penetration test, and CI security tests.
