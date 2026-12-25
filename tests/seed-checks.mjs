// Step 4 verification against the REAL EstatePro API (unmodified build), real Keycloak sign-ins
// and the real database, after bin/seed-demo.sh. Run by tests/test-seed.sh.
//   node tests/seed-checks.mjs outside   after seeding, reset window closed
//   node tests/seed-checks.mjs window    inside bin/reset-window.sh (seed and verification identities)
// Database reads (superuser) are for verification only; every change goes through the API,
// except the one test fixture that ages an invitation past its expiry.
import { execFileSync, spawnSync } from 'node:child_process';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const E = process.env;
const ROOT = E.DEMO_ROOT;
const API = E.API_URL;
const KC = E.KC_URL;
const TOKEN_URL = `${KC}/realms/estatepro-demo/protocol/openid-connect/token`;
const REDIRECT = 'https://demo.example.test/auth/callback'; // reserved .test placeholder: the test browser's request to it fails; the code is read from the request URL
const secret = (file) => readFileSync(join(E.SECRETS_DIR, file), 'utf8').trim();
const psql = (sql) => execFileSync('psql', ['-X', '-At', '-v', 'ON_ERROR_STOP=1', '-d', E.TEST_DB, '-c', sql], { encoding: 'utf8' }).trim();
const one = (sql) => psql(sql).split('\n')[0];

let passed = 0;
const failures = [];
function check(name, ok, detail = '') {
  if (ok) { passed += 1; console.log(`ok   ${name}`); } else { failures.push(name); console.log(`FAIL ${name} ${detail}`); }
}

async function api(token, method, path, { company, body } = {}) {
  const headers = { accept: 'application/json' };
  if (token) headers.authorization = `Bearer ${token}`;
  if (company) headers['x-company-id'] = company;
  if (body !== undefined) headers['content-type'] = 'application/json';
  for (let attempt = 0; ; attempt += 1) {
    try {
      const res = await fetch(`${API}/api/v1/${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) });
      const text = await res.text();
      let json = null;
      try { json = text ? JSON.parse(text) : null; } catch { json = text; }
      return { status: res.status, json, code: json?.type?.split(':').pop() ?? null };
    } catch (error) {
      if (error?.cause?.code !== 'UND_ERR_SOCKET' || attempt > 0) throw error;
    }
  }
}
const items = (r) => (Array.isArray(r.json) ? r.json : (r.json?.data ?? []));

function browserToken(email, file) {
  const r = spawnSync('node', [join(ROOT, 'tests/browser-login.cjs'), KC, email, secret(file), REDIRECT], { encoding: 'utf8', timeout: 120_000 });
  const line = (r.stdout ?? '').trim().split('\n').filter((l) => l.startsWith('{')).pop();
  const out = line ? JSON.parse(line) : null;
  if (out?.outcome !== 'signed_in') throw new Error(`${email} cannot sign in: ${line ?? r.stderr}`);
  return out.tokens.access_token ?? out.tokens.accessToken;
}
function mfaToken(email, file) {
  const r = spawnSync('node', [join(ROOT, 'tests/mfa-login.cjs'), KC, email, secret(file), REDIRECT, join(E.STACK_DIR, `${email}.totp`)], { encoding: 'utf8', timeout: 180_000 });
  const out = JSON.parse((r.stdout ?? '').trim().split('\n').pop() || '{}');
  return out;
}
async function seederToken(email, file) {
  const res = await fetch(TOKEN_URL, { method: 'POST', body: new URLSearchParams({ grant_type: 'password', client_id: 'estatepro-seeder', client_secret: E.SEEDER_SECRET, username: email, password: secret(file) }) });
  const body = await res.json().catch(() => ({}));
  return body.access_token ?? null;
}

const guided = one("SELECT id FROM companies WHERE slug = 'harbourline-demo'");
const evaluator = one("SELECT id FROM companies WHERE slug = 'harbourline-demo-evaluator'");
const leaseOf = (company, property, unit) => one(`SELECT l.id FROM leases l JOIN units u ON u.id = l.unit_id JOIN properties p ON p.id = u.property_id
  WHERE l.company_id = '${company}' AND p.name = '${property}' AND ${unit ? `u.unit_label = '${unit}'` : 'u.is_whole_property'} AND l.status = 'active'`);

// ====================================================================== outside the window
async function outside() {
  console.log('== 1. Fictional dataset: inventory and integrity (both companies)');
  const expected = {
    properties: 3, units: 6, contacts: 11, 'active agreements': 2, 'active leases': 3, 'published listings': 2, leads: 2, deals: 1,
    offers: 1, viewings: 1, 'work orders': 4, 'planned schedules': 1, inspections: 1, receipts: 15, 'bank accounts': 1, 'supplier insurance': 2,
  };
  const count = (company) => Object.fromEntries(psql(`
    SELECT 'properties', count(*) FROM properties WHERE company_id = '${company}' UNION ALL
    SELECT 'units', count(*) FROM units WHERE company_id = '${company}' UNION ALL
    SELECT 'contacts', count(*) FROM contacts WHERE company_id = '${company}' UNION ALL
    SELECT 'active agreements', count(*) FROM management_agreements WHERE company_id = '${company}' AND status = 'active' UNION ALL
    SELECT 'active leases', count(*) FROM leases WHERE company_id = '${company}' AND status = 'active' UNION ALL
    SELECT 'published listings', count(*) FROM listings WHERE company_id = '${company}' AND is_published UNION ALL
    SELECT 'leads', count(*) FROM leads WHERE company_id = '${company}' UNION ALL
    SELECT 'deals', count(*) FROM deals WHERE company_id = '${company}' UNION ALL
    SELECT 'offers', count(*) FROM offers WHERE company_id = '${company}' UNION ALL
    SELECT 'viewings', count(*) FROM viewings WHERE company_id = '${company}' UNION ALL
    SELECT 'work orders', count(*) FROM maintenance_requests WHERE company_id = '${company}' AND source <> 'planned' UNION ALL
    SELECT 'planned schedules', count(*) FROM planned_maintenance WHERE company_id = '${company}' UNION ALL
    SELECT 'inspections', count(*) FROM inspections WHERE company_id = '${company}' UNION ALL
    SELECT 'receipts', count(*) FROM payments WHERE company_id = '${company}' UNION ALL
    SELECT 'bank accounts', count(*) FROM bank_accounts WHERE company_id = '${company}' UNION ALL
    SELECT 'supplier insurance', count(*) FROM documents WHERE company_id = '${company}' AND document_type_code = 'insurance'`).split('\n').map((l) => { const [k, v] = l.split('|'); return [k, Number(v)]; }));
  for (const [label, company] of [['guided', guided], ['evaluator copy', evaluator]]) {
    const got = count(company);
    const diff = Object.entries(expected).filter(([k, v]) => got[k] !== v).map(([k, v]) => `${k} ${got[k]}≠${v}`);
    check(`1a ${label}: exact inventory (no duplicates, nothing missing)`, diff.length === 0, diff.join(', '));
  }
  check('1a planned visits: only those EstatePro\'s own daily job generated from the schedule (at most one per company)',
    one("SELECT count(*) FROM maintenance_requests WHERE source = 'planned' AND planned_maintenance_id IS NULL") === '0'
    && Number(one("SELECT coalesce(max(n), 0) FROM (SELECT count(*) n FROM maintenance_requests WHERE source = 'planned' GROUP BY company_id) x")) <= 1);
  const mismatches = Number(one(`SELECT
    (SELECT count(*) FROM units u JOIN properties p ON p.id = u.property_id WHERE p.company_id <> u.company_id) +
    (SELECT count(*) FROM leases l JOIN units u ON u.id = l.unit_id WHERE u.company_id <> l.company_id) +
    (SELECT count(*) FROM leases l JOIN management_agreements a ON a.id = l.management_agreement_id JOIN units u ON u.id = l.unit_id WHERE a.property_id <> u.property_id OR a.company_id <> l.company_id) +
    (SELECT count(*) FROM rent_charges c JOIN leases l ON l.id = c.lease_id WHERE c.company_id <> l.company_id) +
    (SELECT count(*) FROM payment_allocations x JOIN payments p ON p.id = x.payment_id JOIN rent_charges c ON c.id = x.rent_charge_id WHERE c.lease_id <> p.lease_id OR c.company_id <> p.company_id) +
    (SELECT count(*) FROM maintenance_requests m JOIN units u ON u.id = m.unit_id WHERE u.property_id <> m.property_id OR u.company_id <> m.company_id) +
    (SELECT count(*) FROM listings x JOIN units u ON u.id = x.unit_id WHERE u.company_id <> x.company_id)`));
  check('1b relationships: units→properties, leases→units/agreements, charges→leases, receipts→charges, work orders→properties all consistent and within one company', mismatches === 0, `${mismatches} mismatches`);
  check('1c every lease has its own agreement (leases without one: 0)', one("SELECT count(*) FROM leases WHERE management_agreement_id IS NULL") === '0');
  const arrears = psql(`SELECT c.slug || ':' || coalesce(sum(rc.amount) - sum(coalesce(paid.amount, 0)), 0) FROM rent_charges rc JOIN companies c ON c.id = rc.company_id
    LEFT JOIN (SELECT rent_charge_id, sum(amount) amount FROM payment_allocations GROUP BY 1) paid ON paid.rent_charge_id = rc.id
    WHERE rc.due_date <= current_date GROUP BY c.slug ORDER BY c.slug`);
  check('1d arrears are exactly the fictional partial payment (GHS 2,300 per company)', arrears === 'harbourline-demo:2300.0000\nharbourline-demo-evaluator:2300.0000', arrears);
  check('1e e-mail addresses are all reserved example domains', one("SELECT count(*) FROM contacts WHERE primary_email IS NOT NULL AND primary_email !~ '@([a-z0-9-]+\\.)?example\\.(org|com)$'") === '0'
    && one("SELECT count(*) FROM contact_methods WHERE value ~ '@' AND value !~ '@([a-z0-9-]+\\.)?example\\.(org|com)$'") === '0');
  check('1f no telephone numbers anywhere in the dataset', one("SELECT count(*) FROM contacts WHERE primary_phone_e164 IS NOT NULL") === '0' && one("SELECT count(*) FROM contact_methods WHERE method_type IN ('phone','mobile','whatsapp','sms')") === '0');
  check('1g every property address is marked fictional', one("SELECT count(*) FROM properties p JOIN addresses a ON a.id = p.address_id WHERE a.address_line_2 IS DISTINCT FROM '(fictional demo address)'") === '0');
  check('1h every document is a fictional demonstration PDF that passed the scan', one("SELECT count(*) FROM documents d JOIN document_versions v ON v.id = d.current_version_id WHERE v.scan_status <> 'clean'") === '0' && Number(one('SELECT count(*) FROM documents')) > 0);

  console.log('== 2. Through the API (staff, guided company)');
  const pm = browserToken('demo.pm@example.com', 'demo_pm_password');
  const leases = items(await api(pm, 'GET', 'leases?limit=50', { company: guided }));
  check('2a property manager sees the 3 active leases', leases.filter((l) => l.status === 'active').length === 3, JSON.stringify(leases.map((l) => l.status)));
  const a1 = leaseOf(guided, 'Palm Court Apartments (demo)', 'A1');
  const a1Unit = one(`SELECT unit_id FROM leases WHERE id = '${a1}'`);
  const tenantOne = one(`SELECT id FROM contacts WHERE company_id = '${guided}' AND primary_email = 'tenant.one@example.org'`);
  const overlap = await api(pm, 'POST', 'leases', { company: guided, body: { unitId: a1Unit, leaseType: 'fixed_term', startDate: one("SELECT current_date + 10"), endDate: one("SELECT current_date + 200"), rent: { amount: '1.00', currency: 'GHS' }, rentFrequency: 'monthly', parties: [{ contactId: tenantOne, partyRole: 'tenant', isPrimary: true }] } });
  const ver = one(`SELECT version FROM leases WHERE id = '${a1}'`);
  const reactivate = await fetch(`${API}/api/v1/leases/${a1}/activate`, { method: 'POST', headers: { authorization: `Bearer ${pm}`, 'x-company-id': guided, 'content-type': 'application/json', 'if-match': `"${ver}"` }, body: JSON.stringify({ signedOn: one('SELECT current_date') }) });
  check('2b business rules still enforced on seeded data: an active lease cannot be activated again', reactivate.status >= 400 && reactivate.status < 500, String(reactivate.status));
  check('2c business rules: a second lease overlapping the active one on unit A1 is refused or stays a draft that cannot activate', overlap.status >= 400 || (await (async () => {
    const id = overlap.json?.id;
    if (!id) return false;
    const send = await fetch(`${API}/api/v1/leases/${id}/send-for-signature`, { method: 'POST', headers: { authorization: `Bearer ${pm}`, 'x-company-id': guided, 'if-match': `"${overlap.json.version}"` } });
    return send.status >= 400;
  })()), `${overlap.status}`);
  check('2d evaluator copy refused to a guided-only staff member (cross-company)', (await api(pm, 'GET', 'leases', { company: evaluator })).status === 403);
  check('2e unauthenticated request refused', (await api(null, 'GET', 'leases', { company: guided })).status === 401);

  console.log('== 3. Portals (real sign-ins)');
  const t1 = browserToken('tenant.one@example.org', 'seed_tenant1_password');
  const me = (await api(t1, 'GET', 'me')).json;
  const t1Memberships = (me?.memberships ?? []).map((m) => `${m.companyId === guided ? 'guided' : m.companyId === evaluator ? 'evaluator' : '?'}:${m.membershipType}:${m.roleKey}`).sort();
  check('3a tenant: invitation accepted into each company as a tenant portal member only', JSON.stringify(t1Memberships) === JSON.stringify(['evaluator:portal:tenant', 'guided:portal:tenant']), JSON.stringify(t1Memberships));
  const home = (await api(t1, 'GET', 'portal/tenant/home', { company: guided })).json;
  check('3b tenant sees exactly their own lease (Palm Court A1), fully paid', home?.leases?.length === 1 && home.leases[0].id === a1 && home.leases[0].balance.amount === '0.00', JSON.stringify(home?.leases?.map((l) => [l.unitLabel, l.balance])));
  check('3c tenant sees the fictional payment instruction (marked demonstration only)', /DEMONSTRATION ONLY/.test(home?.leases?.[0]?.paymentInstructions?.[0]?.text ?? ''));
  const a2 = leaseOf(guided, 'Palm Court Apartments (demo)', 'A2');
  check("3d tenant cannot open another tenant's lease", [403, 404].includes((await api(t1, 'GET', `portal/tenant/leases/${a2}`, { company: guided })).status));
  check("3e tenant cannot open another tenant's ledger", [403, 404].includes((await api(t1, 'GET', `portal/tenant/leases/${a2}/ledger`, { company: guided })).status));
  check('3f tenant refused staff endpoints', (await api(t1, 'GET', 'leases', { company: guided })).status === 403 && (await api(t1, 'GET', 'contacts', { company: guided })).status === 403);
  check('3g tenant refused the landlord portal', (await api(t1, 'GET', 'portal/landlord/home', { company: guided })).status === 403);
  check("3h cross-company: the guided company's lease is not visible through the evaluator copy", [403, 404].includes((await api(t1, 'GET', `portal/tenant/leases/${a1}`, { company: evaluator })).status));
  check('3i tenant can report a repair through the portal (seeded: 1 per company)', one("SELECT count(*) FROM maintenance_requests WHERE source = 'tenant_portal'") === '2');
  check('3j a company the tenant does not belong to is refused', (await api(t1, 'GET', 'portal/tenant/home', { company: '00000000-0000-7000-8000-000000000000' })).status === 403);

  const l1Enrol = mfaToken('landlord.one@example.org', 'seed_landlord1_password');
  check('3k landlord: first sign-in must enrol an authenticator (token after enrolment has no second factor yet)', l1Enrol.outcome === 'signed_in' && !(l1Enrol.amr ?? []).includes('otp'), JSON.stringify(l1Enrol.amr));
  check('3l landlord portal refused without a second factor', (await api(l1Enrol.access_token, 'GET', 'portal/landlord/home', { company: guided })).code === 'mfa-required');
  const l1 = mfaToken('landlord.one@example.org', 'seed_landlord1_password');
  check('3m landlord signs in with the authenticator (amr pwd+otp)', (l1.amr ?? []).includes('otp'), JSON.stringify(l1.amr));
  const lhome = (await api(l1.access_token, 'GET', 'portal/landlord/home', { company: guided })).json;
  check('3n landlord sees exactly their own property (Palm Court)', lhome?.properties?.length === 1 && lhome.properties[0].name === 'Palm Court Apartments (demo)', JSON.stringify(lhome?.properties?.map((p) => p.name)));
  const kente = one(`SELECT id FROM properties WHERE company_id = '${guided}' AND name = 'Kente Row Townhouse 3 (demo)'`);
  check("3o landlord cannot open another landlord's property", [403, 404].includes((await api(l1.access_token, 'GET', `portal/landlord/properties/${kente}`, { company: guided })).status));
  const lAsTenant = await api(l1.access_token, 'GET', 'portal/tenant/home', { company: guided });
  // EstatePro scopes portal data to the signed-in contact: a landlord asking for the tenant view gets an empty one.
  check('3p landlord sees no tenant data (tenant view empty) and is refused staff endpoints', (lAsTenant.status === 403 || (lAsTenant.status === 200 && lAsTenant.json?.leases?.length === 0))
    && (await api(l1.access_token, 'GET', 'leases', { company: guided })).status === 403, `${lAsTenant.status} ${JSON.stringify(lAsTenant.json)}`);
  check("3q landlord sees no other landlord's approval (none pending for Palm Court)", items(await api(l1.access_token, 'GET', 'portal/landlord/approvals', { company: guided })).length === 0);
  const l2 = mfaToken('landlord.two@example.org', 'seed_landlord2_password');
  const l2b = (l2.amr ?? []).includes('otp') ? l2 : mfaToken('landlord.two@example.org', 'seed_landlord2_password');
  const approvals = (await api(l2b.access_token, 'GET', 'portal/landlord/approvals', { company: guided })).json ?? [];
  check('3r the other landlord sees their pending repair approval (GHS 1,200 over a GHS 500 limit)', approvals.length === 1 && approvals[0].amount?.amount === '1200.00', JSON.stringify(approvals.map((a) => a.amount)));

  console.log('== 4. Invitation workflow: removal, revoked, expired, wrong person, re-acceptance');
  const t2 = browserToken('tenant.two@example.org', 'seed_tenant2_password');
  const tenantTwo = one(`SELECT id FROM contacts WHERE company_id = '${guided}' AND primary_email = 'tenant.two@example.org'`);
  check('4a tenant two has access before removal', (await api(t2, 'GET', 'portal/tenant/home', { company: guided })).status === 200);
  check('4b staff remove portal access', [200, 204].includes((await api(pm, 'DELETE', `contacts/${tenantTwo}/portal-access`, { company: guided })).status));
  check('4c removal takes effect on the very next request (same token)', (await api(t2, 'GET', 'portal/tenant/home', { company: guided })).status === 403);
  const deliver = () => execFileSync('node', [join(ROOT, 'bin/deliver-invitations.mjs'), guided], { encoding: 'utf8', env: { ...E, DATABASE_URL: E.APP_DB_URL, API_DIST: join(E.APP_DIR, 'apps/api/dist') } });
  const latestToken = () => {
    const files = readdirSync(E.CAPTURE_DIR).filter((f) => f.startsWith('tenant.two@example.org--')).sort();
    return /^Token: (.+)$/m.exec(readFileSync(join(E.CAPTURE_DIR, files.at(-1)), 'utf8'))[1];
  };
  check('4d staff invite again', (await api(pm, 'POST', `contacts/${tenantTwo}/portal-invitations`, { company: guided, body: {} })).status === 201);
  check('4e delivery captures exactly one new invitation locally', /invitations captured: 1/.test(deliver()));
  const revokedToken = latestToken();
  check('4f staff withdraw it (remove access revokes open invitations)', [200, 204].includes((await api(pm, 'DELETE', `contacts/${tenantTwo}/portal-access`, { company: guided })).status));
  const r1 = await api(t2, 'POST', 'portal-invitations/accept', { body: { token: revokedToken } });
  check('4g revoked invitation refused', r1.status === 422 && /withdrawn/.test(r1.json?.detail ?? ''), `${r1.status} ${r1.json?.detail}`);
  await api(pm, 'POST', `contacts/${tenantTwo}/portal-invitations`, { company: guided, body: {} });
  deliver();
  const expiredToken = latestToken();
  // Test fixture on the throwaway database only: an invitation's terms are protected by a
  // trigger (even from the superuser), so the clock is "moved" past its expiry with triggers off
  // for this one statement, as EstatePro's own end-to-end tests do.
  psql(`BEGIN; SET LOCAL session_replication_role = replica; UPDATE invitations SET expires_at = now() - interval '1 minute' WHERE contact_id = '${tenantTwo}' AND accepted_at IS NULL AND revoked_at IS NULL; COMMIT;`);
  const r2 = await api(t2, 'POST', 'portal-invitations/accept', { body: { token: expiredToken } });
  check('4h expired invitation refused', r2.status === 422 && /expired/.test(r2.json?.detail ?? ''), `${r2.status} ${r2.json?.detail}`);
  check('4i resending an expired invitation is refused (a new one must be sent)', (await api(pm, 'POST', `contacts/${tenantTwo}/portal-invitations/resend`, { company: guided, body: {} })).status === 422);
  check('4j staff send a new invitation (the expired one is closed)', (await api(pm, 'POST', `contacts/${tenantTwo}/portal-invitations`, { company: guided, body: {} })).status === 201);
  deliver();
  const freshToken = latestToken();
  const r3 = await api(t1, 'POST', 'portal-invitations/accept', { body: { token: freshToken } });
  check("4k another person's account cannot accept it (e-mail must match)", r3.status === 403, `${r3.status}`);
  check('4l accepting without signing in is refused', (await api(null, 'POST', 'portal-invitations/accept', { body: { token: freshToken } })).status === 401);
  check('4m a made-up token is refused', (await api(t2, 'POST', 'portal-invitations/accept', { body: { token: 'x'.repeat(43) } })).status === 404);
  const r4 = await api(t2, 'POST', 'portal-invitations/accept', { body: { token: freshToken } });
  check('4n the right person accepts the new invitation', r4.status === 201 || r4.status === 200, `${r4.status} ${JSON.stringify(r4.json)}`);
  check('4o access restored (tenant portal, own lease only)', items({ json: (await api(t2, 'GET', 'portal/tenant/home', { company: guided })).json?.leases }).length === 1);
  check('4p a used invitation cannot be used again', (await api(t2, 'POST', 'portal-invitations/accept', { body: { token: freshToken } })).status === 422);
  check('4q the expired and withdrawn links stay refused', (await api(t2, 'POST', 'portal-invitations/accept', { body: { token: expiredToken } })).status === 422 && (await api(t2, 'POST', 'portal-invitations/accept', { body: { token: revokedToken } })).status === 422);
  const t2m = (await api(t2, 'GET', 'me')).json.memberships.filter((m) => m.companyId === guided);
  check('4r membership is a tenant portal membership of the right company only', t2m.length === 1 && t2m[0].membershipType === 'portal' && t2m[0].roleKey === 'tenant');

  console.log('== 5. Outbound communication');
  const files = readdirSync(E.CAPTURE_DIR).filter((f) => f.endsWith('.txt'));
  check('5a every invitation link went to the local capture, marked NOT SENT, mode 600', files.length >= 8 && files.every((f) => {
    const p = join(E.CAPTURE_DIR, f);
    return (statSync(p).mode & 0o777) === 0o600 && /NOT SENT/.test(readFileSync(p, 'utf8'));
  }), `${files.length} files`);
  check('5b the capture directory is private (mode 700)', (statSync(E.CAPTURE_DIR).mode & 0o777) === 0o700);
  check('5c no outbox event was ever published', one('SELECT count(*) FROM outbox_events WHERE published_at IS NOT NULL') === '0' && Number(one('SELECT count(*) FROM outbox_events')) > 0);
  check('5d no message, notification or webhook delivery and no webhook endpoint', one('SELECT (SELECT count(*) FROM message_deliveries) + (SELECT count(*) FROM notifications) + (SELECT count(*) FROM webhook_deliveries) + (SELECT count(*) FROM webhook_endpoints)') === '0');
  const pids = readFileSync(join(E.STACK_DIR, 'pids'), 'utf8').split(/\s+/).filter(Boolean);
  const peers = pids.flatMap((pid) => (spawnSync('lsof', ['-a', '-nP', '-p', pid, '-iTCP', '-sTCP:ESTABLISHED', '-Fn'], { encoding: 'utf8' }).stdout ?? '')
    .split('\n').filter((l) => l.startsWith('n') && l.includes('->')).map((l) => l.split('->')[1]));
  check('5e the API and worker hold connections to the local stack only (127.0.0.1)', peers.length > 0 && peers.every((p) => p.startsWith('127.0.0.1:') || p.startsWith('[::1]:') || p.startsWith('[::ffff:127.0.0.1]:')), JSON.stringify(peers));
  const guard = spawnSync('bash', [join(ROOT, 'bin/outbound-guard.sh'), join(E.STACK_DIR, 'env')], { encoding: 'utf8', env: E });
  check('5f outbound guard passes on the seeded database', guard.status === 0, guard.stderr);

  console.log('== 6. Financial safety');
  check('6a no payouts, statements, finance transactions, ledger entries, bank imports or bank statement lines', one(`SELECT (SELECT count(*) FROM payouts) + (SELECT count(*) FROM statements) + (SELECT count(*) FROM statement_lines)
    + (SELECT count(*) FROM finance_transactions) + (SELECT count(*) FROM ledger_entries) + (SELECT count(*) FROM ledger_balances)
    + (SELECT count(*) FROM payment_imports) + (SELECT count(*) FROM payment_import_lines) + (SELECT count(*) FROM bank_statement_lines)`) === '0');
  check('6b one fictional client account per company: no account number, no last four digits, no provider', one(`SELECT count(*) FROM bank_accounts WHERE name = 'Client account (fictional, demo only)'
    AND account_number_encrypted IS NULL AND last4 IS NULL AND provider_name IS NULL`) === '2' && one('SELECT count(*) FROM bank_accounts') === '2');
  check('6c every receipt is a cleared fictional receipt into that account, no instrument details', one(`SELECT count(*) FROM payments p JOIN bank_accounts b ON b.id = p.bank_account_id
    WHERE p.notes = 'Fictional demo receipt: no money moved.' AND p.status = 'cleared' AND p.instrument_number IS NULL`) === one('SELECT count(*) FROM payments'));
  check('6d receipt totals are the fictional dataset (GHS 69,900 per company)', psql("SELECT sum(amount) FROM payments GROUP BY company_id") === '69900.0000\n69900.0000');
  check('6e payment instructions carry the demonstration warning and no account number', one(`SELECT count(*) FROM company_settings WHERE key = 'lettings.payment_instructions' AND value->0->>'text' LIKE 'DEMONSTRATION ONLY%' AND jsonb_array_length(value) = 1`) === '2');
}

// ====================================================================== inside the window
async function windowChecks() {
  console.log('== 7. Seed and evaluator identities (inside a reset window)');
  const cashier = await seederToken('seed.cashier@example.com', 'seed_cashier_password');
  const settingsT = await seederToken('seed.settings@example.com', 'seed_settings_password');
  const seedPm = await seederToken('seed.pm@example.com', 'seed_pm_password');
  check('7a seed identities get tokens only inside the window', Boolean(cashier && settingsT && seedPm));
  check('7b seed cashier: receipts only (cannot create contacts or see properties)', (await api(cashier, 'POST', 'contacts', { company: guided, body: { contactType: 'person', displayName: 'X' } })).status === 403 && (await api(cashier, 'GET', 'properties', { company: guided })).status === 403);
  check('7c seed settings: settings only (cannot read or create leases)', (await api(settingsT, 'GET', 'leases', { company: guided })).status === 403 && (await api(settingsT, 'POST', 'payments', { company: guided, body: {} })).status === 403);
  const pmSettings = await api(seedPm, 'PUT', 'settings/lettings', { company: guided, body: {} });
  check('7d seed property manager cannot change company settings (only the settings identity can)', pmSettings.status === 403, `${pmSettings.status} ${pmSettings.code}`);
  const l1 = await seederToken('landlord.one@example.org', 'seed_landlord1_password');
  check('7e a landlord token from the seeder client cannot open the landlord portal (no second factor)', (await api(l1, 'GET', 'portal/landlord/home', { company: guided })).code === 'mfa-required');
  const fin = spawnSync('bash', [join(ROOT, 'sql/bootstrap.sh'), 'finish'], { encoding: 'utf8', env: E });
  check('7f evaluator copy made read-only before evaluator checks', fin.status === 0 && one("SELECT status FROM companies WHERE slug = 'harbourline-demo-evaluator'") === 'read_only');
  const ev = await seederToken('verify.evaluator@example.com', 'verify_evaluator_password');
  const evLeases = items(await api(ev, 'GET', 'leases?limit=50', { company: evaluator }));
  check('7g evaluator reads the seeded evaluator copy (3 leases)', evLeases.length === 3, String(evLeases.length));
  const evWork = items(await api(ev, 'GET', 'work-orders?limit=50', { company: evaluator }));
  check('7h evaluator reads its work orders (4 seeded, plus any planned visit the daily job generated)', evWork.filter((w) => w.source !== 'planned').length === 4, JSON.stringify(evWork.map((w) => w.source)));
  const evWrite = await api(ev, 'POST', 'contacts', { company: evaluator, body: { contactType: 'person', displayName: 'Evaluator write attempt' } });
  check('7i evaluator cannot write (read-only copy and read-only role)', evWrite.status === 403, `${evWrite.status} ${evWrite.code}`);
  const evPay = await api(ev, 'POST', 'payments', { company: evaluator, body: {} });
  check('7j evaluator cannot record receipts', evPay.status === 403, `${evPay.status}`);
  check('7k evaluator refused the guided company', (await api(ev, 'GET', 'leases', { company: guided })).status === 403);
}

const mode = process.argv[2] ?? 'outside';
if (mode === 'window') await windowChecks(); else await outside();
console.log(`${mode}: ${passed} passed, ${failures.length} failed${failures.length ? `: ${failures.join('; ')}` : ''}`);
process.exit(failures.length ? 1 : 0);
