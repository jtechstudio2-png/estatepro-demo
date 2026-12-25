// Step 3 security tests against the REAL EstatePro API (unmodified build), a real Keycloak
// with the demo realm, and a real PostgreSQL with all migrations. Run by
// tests/test-tenancy.sh, which starts everything and passes the environment below.
// Mode "window-probe OUT": run inside bin/reset-window.sh; records what seed identities can
// and cannot do while the window is open.
import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';

const E = process.env;
const ROOT = E.DEMO_ROOT;
const API = E.API_URL;
const KC = E.KC_URL;
const TOKEN_URL = `${KC}/realms/estatepro-demo/protocol/openid-connect/token`;
const REDIRECT = 'https://demo.example.test/auth/callback'; // reserved .test placeholder: the test browser's request to it fails; the code is read from the request URL
const secret = (file) => readFileSync(join(E.SECRETS_DIR, file), 'utf8').trim();

// ---------------------------------------------------------------- helpers
function sh(cmd, args, opts = {}) {
  const r = spawnSync(cmd, args, { encoding: 'utf8', env: { ...E, ...(opts.env ?? {}) }, timeout: opts.timeout ?? 600_000 });
  return { code: r.status, out: (r.stdout ?? '') + (r.stderr ?? '') };
}
const psql = (sql) => execFileSync('psql', ['-X', '-At', '-v', 'ON_ERROR_STOP=1', '-d', E.TEST_DB, '-c', sql], { encoding: 'utf8' }).trim();
const bootstrap = (...args) => sh('bash', [join(ROOT, 'sql/bootstrap.sh'), ...args]);
const users = (...args) => sh('bash', [join(ROOT, 'identity/manage-users.sh'), ...args]);
const claims = (t) => JSON.parse(Buffer.from(t.split('.')[1], 'base64url'));

async function api(tok, method, path, { company, body } = {}) {
  const headers = { accept: 'application/json' };
  if (tok) headers.authorization = `Bearer ${typeof tok === 'string' ? tok : await access(tok)}`;
  if (company) headers['x-company-id'] = company;
  if (body !== undefined) headers['content-type'] = 'application/json';
  const init = { method, headers, body: body === undefined ? undefined : JSON.stringify(body) };
  let res;
  try {
    res = await fetch(`${API}${path}`, init);
  } catch (error) {
    // A pooled keep-alive connection the server closed while idle (its keep-alive timeout is
    // 5 s; a browser sign-in in between takes longer). The request never reached the server,
    // so it is sent once more on a new connection. Any other error is a failure.
    if (error?.cause?.code !== 'UND_ERR_SOCKET') throw error;
    res = await fetch(`${API}${path}`, init);
  }
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { /* not JSON */ }
  return { status: res.status, json, code: json?.type?.split(/[:/]/).pop() ?? json?.code ?? null };
}

// Browser sign-in through Keycloak's real login pages (web client, PKCE).
function browserLogin(email, password, newPassword) {
  const args = [join(ROOT, 'tests/browser-login.cjs'), KC, email, password, REDIRECT];
  if (newPassword) args.push(newPassword);
  const r = sh('node', args, { timeout: 120_000 });
  const line = r.out.trim().split('\n').filter((l) => l.startsWith('{')).pop();
  return line ? JSON.parse(line) : { outcome: 'error', message: r.out.slice(0, 200) };
}
async function staff(email, file) {
  const r = browserLogin(email, secret(file));
  if (r.outcome !== 'signed_in') throw new Error(`${email}: ${r.outcome} ${r.message ?? ''}`);
  return { email, accessToken: r.tokens.access_token, refreshToken: r.tokens.refresh_token, at: Date.now() };
}
async function refresh(tok) {
  const res = await fetch(TOKEN_URL, { method: 'POST', body: new URLSearchParams({ grant_type: 'refresh_token', client_id: 'estatepro-web', refresh_token: tok.refreshToken }) });
  return res.json();
}
async function access(tok) { // renew before the 300 s access token expires
  if (Date.now() - tok.at > 200_000) {
    const r = await refresh(tok);
    if (!r.access_token) throw new Error(`refresh failed for ${tok.email}: ${r.error}`);
    Object.assign(tok, { accessToken: r.access_token, refreshToken: r.refresh_token, at: Date.now() });
  }
  return tok.accessToken;
}
async function seederGrant(email, file) {
  const res = await fetch(TOKEN_URL, { method: 'POST', body: new URLSearchParams({
    grant_type: 'password', client_id: 'estatepro-seeder', client_secret: E.SEEDER_SECRET, username: email, password: secret(file) }) });
  const text = await res.text();
  try { const j = JSON.parse(text); return j.access_token ? { token: j.access_token } : { error: j.error }; } catch { return { error: 'denied' }; }
}
const ids = () => ({
  guided: psql("select id from companies where slug = 'harbourline-demo'"),
  evaluator: psql("select id from companies where slug = 'harbourline-demo-evaluator'"),
});
const membership = (email, slug) => psql(`select m.status from company_memberships m join users u on u.id = m.user_id join companies c on c.id = m.company_id where u.email = '${email}' and c.slug = '${slug}'`);
const RANDOM_ID = '01a2a9b6-0000-7000-8000-000000000001';
// Fictional people only: example.org addresses; the company's head office (roles are office-scoped).
const headOffice = (companyId) => psql(`select id from offices where company_id = '${companyId}' and is_head_office`);
const person = (name, companyId) => ({ contactType: 'person', displayName: name, givenName: name.split(' ')[0], familyName: name.split(' ')[1],
  primaryEmail: `${name.toLowerCase().replace(/[^a-z]+/g, '.')}@example.org`, officeId: companyId ? headOffice(companyId) : undefined, confirmNotDuplicate: true });

// ---------------------------------------------------------------- window probe
if (process.argv[2] === 'window-probe') {
  const c = ids();
  const out = {};
  const pm = await seederGrant('seed.pm@example.com', 'seed_pm_password');
  const cashier = await seederGrant('seed.cashier@example.com', 'seed_cashier_password');
  const verifier = await seederGrant('verify.evaluator@example.com', 'verify_evaluator_password');
  out.tokens = { pm: !!pm.token, cashier: !!cashier.token, verifier: !!verifier.token };
  out.pmCreateGuided = (await api(pm.token, 'POST', '/api/v1/contacts', { company: c.guided, body: person('Kwesi Mensah-Demo', c.guided) })).status;
  out.pmCreateEvaluator = (await api(pm.token, 'POST', '/api/v1/contacts', { company: c.evaluator, body: person('Ama Owusu-Demo', c.evaluator) })).status;
  out.cashierListContacts = (await api(cashier.token, 'GET', '/api/v1/contacts', { company: c.guided })).status;
  out.cashierCreateContact = await api(cashier.token, 'POST', '/api/v1/contacts', { company: c.guided, body: person('Yaw Tetteh-Demo', c.guided) });
  out.cashierRecordPayment = await api(cashier.token, 'POST', '/api/v1/payments', { company: c.guided, body: {} });
  out.cashierProperties = await api(cashier.token, 'GET', '/api/v1/properties', { company: c.guided });
  out.cashierApproveWork = await api(cashier.token, 'POST', `/api/v1/work-orders/${RANDOM_ID}/approval`, { company: c.guided, body: {} });
  out.cashierSettings = await api(cashier.token, 'PUT', '/api/v1/settings/lettings', { company: c.guided, body: {} });
  out.cashierExport = await api(cashier.token, 'POST', '/api/v1/contacts/exports', { company: c.guided, body: {} });
  out.verifierRead = (await api(verifier.token, 'GET', '/api/v1/contacts', { company: c.evaluator })).status;
  out.verifierWrite = await api(verifier.token, 'POST', '/api/v1/contacts', { company: c.evaluator, body: person('Esi Boateng-Demo', c.evaluator) });
  out.verifierGuided = await api(verifier.token, 'GET', '/api/v1/contacts', { company: c.guided });
  out.pmBrowser = browserLogin('seed.pm@example.com', secret('seed_pm_password')).outcome;
  out.pmToken = pm.token;
  writeFileSync(process.argv[3], JSON.stringify(out));
  process.exit(0);
}

// ---------------------------------------------------------------- tests
let pass = 0; let fail = 0;
function check(name, ok, detail = '') {
  if (ok) { pass += 1; console.log(`PASS ${name}`); } else { fail += 1; console.log(`FAIL ${name} ${detail}`); }
}
const section = (s) => console.log(`== ${s}`);
const c = ids();
const refused = (r, code) => r.status === 403 && (code === undefined || r.code === code);

section('1. Bootstrap: idempotent, consistent, drift detected and repaired');
let r = bootstrap('apply');
check('1a repeated apply changes nothing', r.code === 0 && /no changes/.test(r.out), r.out.slice(-300));
check('1b check: consistent with the roster', bootstrap('check', '/dev/null').code === 0);
psql("update company_memberships set role_id = (select id from roles where is_system and key = 'company_owner') where user_id = (select id from users where email = 'demo.agent1@example.com') and company_id = (select id from companies where slug = 'harbourline-demo')");
r = bootstrap('check', '/dev/null');
check('1c escalation in the database (agent made owner) is detected', r.code === 1 && /demo.agent1.*company_owner/.test(r.out) && /MFA role company_owner held by demo.agent1/.test(r.out), r.out);
psql("insert into role_permissions (role_id, company_id, permission_key, scope) select id, company_id, 'payment.record', 'all' from roles where key = 'demo_evaluator'");
r = bootstrap('check', '/dev/null');
check('1d a financial permission added to the evaluator role is detected', r.code === 1 && /demo_evaluator.*payment.record/.test(r.out), r.out);
r = bootstrap('apply');
check('1e apply repairs both', r.code === 0 && /membership demo.agent1@example.com @ harbourline-demo active/.test(r.out) && /lost payment.record/.test(r.out), r.out.slice(-400));
check('1f then consistent again', bootstrap('check', '/dev/null').code === 0);
const badRoster = join(E.WORK, 'bad-roster.tsv');
writeFileSync(badRoster, readFileSync(join(ROOT, 'identity/accounts.tsv'), 'utf8').replace('demo.tech@example.com\tEdem\tTetteh\tdemo_tech_password\tstaff\tmaintenance_staff', 'demo.tech@example.com\tEdem\tTetteh\tdemo_tech_password\tstaff\tsuper_role'));
const before = psql('select count(*) || md5(string_agg(id::text || status || role_id::text, \',\' order by id)) from company_memberships');
r = sh('bash', [join(ROOT, 'sql/bootstrap.sh'), 'apply'], { env: { ROSTER: badRoster } });
check('1g a roster naming an unknown role is refused with no partial change', r.code !== 0 && /unknown roles: super_role/.test(r.out)
  && psql('select count(*) || md5(string_agg(id::text || status || role_id::text, \',\' order by id)) from company_memberships') === before, r.out.slice(-200));

section('2. Company isolation');
const pm = await staff('demo.pm@example.com', 'demo_pm_password');            // guided only
const agent1 = await staff('demo.agent1@example.com', 'demo_agent_password'); // both companies
const agent2 = await staff('demo.agent2@example.com', 'demo_agent_password');
const tech = await staff('demo.tech@example.com', 'demo_tech_password');
r = await api(pm, 'GET', '/api/v1/me');
check('2a /me lists only the companies the user belongs to', r.status === 200 && r.json.memberships.length === 1 && r.json.memberships[0].companyId === c.guided, JSON.stringify(r.json?.memberships));
check('2b member of one company refused in the other', refused(await api(pm, 'GET', '/api/v1/contacts', { company: c.evaluator }), 'forbidden'));
check('2c unknown company id refused', refused(await api(pm, 'GET', '/api/v1/contacts', { company: RANDOM_ID }), 'forbidden'));
check('2d missing company header refused', (await api(pm, 'GET', '/api/v1/contacts')).status === 400 || (await api(pm, 'GET', '/api/v1/contacts')).status === 422);
check('2e no token refused', (await api(null, 'GET', '/api/v1/contacts', { company: c.guided })).status === 401);
r = await api(pm, 'POST', '/api/v1/contacts', { company: c.guided, body: person('Kofi Asante-Demo', c.guided) });
const contactId = r.json?.id;
check('2f fictional contact created in the guided company', r.status === 201 && !!contactId, JSON.stringify(r.json).slice(0, 200));
check('2g visible in its own company', (await api(pm, 'GET', `/api/v1/contacts/${contactId}`, { company: c.guided })).status === 200);
check('2h not visible through the other company, even to a member of both', (await api(agent1, 'GET', `/api/v1/contacts/${contactId}`, { company: c.evaluator })).status === 404);
r = await api(agent1, 'GET', '/api/v1/contacts?limit=100', { company: c.evaluator });
check('2i not listed in the other company', r.status === 200 && !JSON.stringify(r.json).includes(contactId));
const appUrl = E.APP_DB_URL;
const asApp = (setting, sql) => execFileSync('psql', ['-X', '-At', appUrl, '-c', `begin; ${setting} ${sql}; commit;`], { encoding: 'utf8' }).trim().split('\n').filter((l) => !/^(BEGIN|COMMIT|SET)$/.test(l)).join('');
check('2j row-level security (runtime role): row visible in its company', asApp(`set local app.company_id = '${c.guided}';`, `select count(*) from contacts where id = '${contactId}'`) === '1');
check('2k row-level security: invisible from the other company', asApp(`set local app.company_id = '${c.evaluator}';`, `select count(*) from contacts where id = '${contactId}'`) === '0');
check('2l row-level security: invisible with no company context', asApp('', `select count(*) from contacts where id = '${contactId}'`) === '0');
r = sh('psql', ['-X', '-At', appUrl, '-c', `begin; set local app.company_id = '${c.evaluator}'; update contacts set company_id = '${c.evaluator}' where id = '${contactId}'; commit;`]);
check('2m row-level security: cannot move a row into another company', /UPDATE 0/.test(r.out) && psql(`select company_id from contacts where id = '${contactId}'`) === c.guided, r.out);
r = sh('psql', ['-X', '-At', appUrl, '-c', `begin; set local app.company_id = '${c.evaluator}'; insert into contacts (company_id, contact_type, display_name) values ('${c.guided}', 'person', 'X'); commit;`]);
check('2n row-level security: cannot write into another company', /row-level security/.test(r.out), r.out.slice(0, 200));

section('3. Evaluators: read-only, no exports, no financial actions');
r = users('evaluator-add', 'eval.one@example.net', 'Eval One');
const temp = /Temporary password.*: (\S+)/.exec(r.out)?.[1];
check('3a evaluator account created (Keycloak)', !!temp, r.out);
r = sh('bash', [join(ROOT, 'bin/enforce-access.sh')]);
check('3b access enforcement grants the EstatePro membership', r.code === 0 && membership('eval.one@example.net', 'harbourline-demo-evaluator') === 'active', r.out);
const evalPw = `Ev-${Date.now()}-x9Q`;
let login = browserLogin('eval.one@example.net', temp, evalPw);
check('3c evaluator signs in (password change forced)', login.outcome === 'signed_in', JSON.stringify(login));
const ev = { email: 'eval.one@example.net', accessToken: login.tokens?.access_token, refreshToken: login.tokens?.refresh_token, at: Date.now() };
r = await api(ev, 'GET', '/api/v1/me');
check('3d /me: only the evaluator copy, role demo_evaluator, read_only', r.status === 200 && r.json.memberships.length === 1 && r.json.memberships[0].companyId === c.evaluator
  && r.json.memberships[0].roleKey === 'demo_evaluator' && r.json.memberships[0].companyStatus === 'read_only', JSON.stringify(r.json?.memberships));
check('3e can read contacts', (await api(ev, 'GET', '/api/v1/contacts', { company: c.evaluator })).status === 200);
check('3f can read rent payments (view only)', (await api(ev, 'GET', '/api/v1/payments', { company: c.evaluator })).status === 200);
check('3g cannot create', refused(await api(ev, 'POST', '/api/v1/contacts', { company: c.evaluator, body: person('Abena Darko-Demo', c.evaluator) }), 'company-inactive'));
check('3h cannot update', refused(await api(ev, 'PATCH', `/api/v1/contacts/${RANDOM_ID}`, { company: c.evaluator, body: { displayName: 'X' } }), 'company-inactive'));
check('3i cannot delete', refused(await api(ev, 'DELETE', `/api/v1/leases/${RANDOM_ID}/parties/${RANDOM_ID}/tenant`, { company: c.evaluator }), 'company-inactive'));
check('3j cannot approve', refused(await api(ev, 'POST', `/api/v1/work-orders/${RANDOM_ID}/approval`, { company: c.evaluator, body: {} }), 'company-inactive'));
check('3k cannot export', refused(await api(ev, 'POST', '/api/v1/contacts/exports', { company: c.evaluator, body: {} })));
check('3l cannot reveal sensitive fields', refused(await api(ev, 'POST', `/api/v1/contacts/${RANDOM_ID}/sensitive/tax_number/reveal`, { company: c.evaluator, body: {} })));
check('3m cannot record a payment', refused(await api(ev, 'POST', '/api/v1/payments', { company: c.evaluator, body: {} })));
check('3n cannot refund or void', refused(await api(ev, 'POST', `/api/v1/payments/${RANDOM_ID}/refund`, { company: c.evaluator, body: {} }))
  && refused(await api(ev, 'POST', `/api/v1/payments/${RANDOM_ID}/void`, { company: c.evaluator, body: {} })));
check('3o cannot open admin or audit views', refused(await api(ev, 'GET', '/api/v1/dashboards/admin', { company: c.evaluator }), 'forbidden'));
check('3p even a GET export route is closed by permission', refused(await api(ev, 'GET', '/api/v1/leads/exports', { company: c.evaluator })) || (await api(ev, 'GET', '/api/v1/leads/exports', { company: c.evaluator })).status === 404);
check('3q no access to the guided company', refused(await api(ev, 'GET', '/api/v1/contacts', { company: c.guided }), 'forbidden'));

section('4. Evaluator expiry: refused on the next request, not after the token expires');
const evId = execFileSync('bash', ['-c', `. ${ROOT}/identity/lib.sh; kc_login; kc_user_id eval.one@example.net`], { encoding: 'utf8', env: E }).trim();
const tokenBefore = await access(ev);
check('4a access works before expiry', (await api(tokenBefore, 'GET', '/api/v1/contacts', { company: c.evaluator })).status === 200);
execFileSync('bash', ['-c', `. ${ROOT}/identity/lib.sh; kc_login; kc update users/${evId} -r estatepro-demo -s "attributes.evaluator_expires_at=$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%SZ)"`], { env: E });
r = sh('bash', [join(ROOT, 'bin/enforce-access.sh')]);
check('4b enforcement run: Keycloak account disabled, membership suspended', r.code === 0 && /disabled eval.one/.test(r.out) && membership('eval.one@example.net', 'harbourline-demo-evaluator') === 'suspended', r.out);
check('4c the unexpired access token is refused at once', claims(tokenBefore).exp * 1000 > Date.now() && refused(await api(tokenBefore, 'GET', '/api/v1/contacts', { company: c.evaluator }), 'forbidden'));
check('4d its refresh token is refused', (await refresh(ev)).error === 'invalid_grant');
check('4e the expired evaluator cannot sign in', browserLogin('eval.one@example.net', evalPw).outcome === 'disabled');
check('4f check: consistent (no active evaluator remains)', bootstrap('check', '/dev/null').code === 0);
r = users('evaluator-renew', 'eval.one@example.net', '3');
sh('bash', [join(ROOT, 'bin/enforce-access.sh')]);
check('4g renewal restores the membership', membership('eval.one@example.net', 'harbourline-demo-evaluator') === 'active');
const snapshot = psql("select string_agg(status, ',' order by id) from company_memberships");
r = sh('bash', [join(ROOT, 'bin/enforce-access.sh')], { env: { KC_EXEC: 'false' } });
check('4h Keycloak unreadable: enforcement fails and changes nothing', r.code !== 0 && psql("select string_agg(status, ',' order by id) from company_memberships") === snapshot);
users('evaluator-remove', 'eval.one@example.net');
sh('bash', [join(ROOT, 'bin/enforce-access.sh')]);
check('4i removal suspends the membership', membership('eval.one@example.net', 'harbourline-demo-evaluator') === 'suspended');

section('5. Suspended memberships, disabled users, suspended companies');
check('5a works before', (await api(agent2, 'GET', '/api/v1/contacts', { company: c.guided })).status === 200);
psql("update company_memberships set status = 'suspended' where user_id = (select id from users where email = 'demo.agent2@example.com') and company_id = (select id from companies where slug = 'harbourline-demo')");
check('5b suspended membership refused on the next request', refused(await api(agent2, 'GET', '/api/v1/contacts', { company: c.guided }), 'forbidden'));
check('5c membership in the other company unaffected', (await api(agent2, 'GET', '/api/v1/contacts', { company: c.evaluator })).status === 200);
check('5d /me no longer lists the suspended company', !JSON.stringify((await api(agent2, 'GET', '/api/v1/me')).json).includes(c.guided));
check('5e check reports the suspension', /demo.agent2.*suspended/.test(bootstrap('check', '/dev/null').out));
psql("update company_memberships set status = 'ended' where user_id = (select id from users where email = 'demo.agent2@example.com') and company_id = (select id from companies where slug = 'harbourline-demo')");
check('5f ended membership refused', refused(await api(agent2, 'GET', '/api/v1/contacts', { company: c.guided }), 'forbidden'));
bootstrap('apply');
check('5g apply restores it', (await api(agent2, 'GET', '/api/v1/contacts', { company: c.guided })).status === 200);
psql("update users set status = 'disabled' where email = 'demo.agent2@example.com'");
check('5h disabled user refused everywhere, /me included', refused(await api(agent2, 'GET', '/api/v1/me'), 'forbidden') && refused(await api(agent2, 'GET', '/api/v1/contacts', { company: c.evaluator }), 'forbidden'));
psql("update users set status = 'active' where email = 'demo.agent2@example.com'");
psql("update companies set status = 'suspended' where slug = 'harbourline-demo'");
check('5i suspended company refused, reads included', refused(await api(agent1, 'GET', '/api/v1/contacts', { company: c.guided }), 'company-inactive'));
check('5j check reports the company status', /company harbourline-demo is suspended/.test(bootstrap('check', '/dev/null').out));
bootstrap('apply');
check('5k apply restores it', (await api(agent1, 'GET', '/api/v1/contacts', { company: c.guided })).status === 200);

section('6. Seed identities: only inside the reset window, least privilege');
check('6a outside the window: seed account refused by Keycloak', !!(await seederGrant('seed.pm@example.com', 'seed_pm_password')).error);
check('6b outside the window: seed memberships suspended', ['harbourline-demo', 'harbourline-demo-evaluator'].every((s) => membership('seed.pm@example.com', s) === 'suspended' && membership('seed.cashier@example.com', s) === 'suspended'));
const probeFile = join(E.WORK, 'probe.json');
r = sh('bash', [join(ROOT, 'bin/reset-window.sh'), 'run', '--', 'node', join(ROOT, 'tests/api-security.mjs'), 'window-probe', probeFile]);
check('6c reset window ran and closed', r.code === 0 && /reset window closed/.test(r.out), r.out.slice(-500));
const p = JSON.parse(readFileSync(probeFile, 'utf8'));
check('6d inside: seed identities get tokens', p.tokens.pm && p.tokens.cashier && p.tokens.verifier, JSON.stringify(p.tokens));
check('6e inside: seed property manager can seed both companies', p.pmCreateGuided === 201 && p.pmCreateEvaluator === 201, `${p.pmCreateGuided} ${p.pmCreateEvaluator}`);
check('6f inside: seed accounts still refused by the web app', p.pmBrowser === 'denied', p.pmBrowser);
check('6g cashier: can read contacts', p.cashierListContacts === 200);
check('6h cashier: can record payments (permission passes; empty body rejected)', [400, 422].includes(p.cashierRecordPayment.status), JSON.stringify(p.cashierRecordPayment));
check('6i cashier: cannot create contacts', refused(p.cashierCreateContact, 'forbidden'));
check('6j cashier: cannot see properties', refused(p.cashierProperties, 'forbidden'));
check('6k cashier: cannot approve work', refused(p.cashierApproveWork, 'forbidden'));
check('6l cashier: cannot change settings', refused(p.cashierSettings, 'forbidden'));
check('6m cashier: cannot export', refused(p.cashierExport, 'forbidden'));
check('6n verification identity: reads the evaluator copy, cannot write, no guided access',
  p.verifierRead === 200 && refused(p.verifierWrite, 'forbidden') && refused(p.verifierGuided, 'forbidden'), JSON.stringify([p.verifierRead, p.verifierWrite.status, p.verifierGuided.status]));
check('6o after: a seed token still within its lifetime is refused at once', claims(p.pmToken).exp * 1000 > Date.now() && refused(await api(p.pmToken, 'GET', '/api/v1/contacts', { company: c.guided }), 'forbidden'));
check('6p after: Keycloak refuses the seed account again', !!(await seederGrant('seed.pm@example.com', 'seed_pm_password')).error);
check('6q after: evaluator copy read-only, everything consistent', psql("select status from companies where slug = 'harbourline-demo-evaluator'") === 'read_only' && bootstrap('check', '/dev/null').code === 0);

section('7. Reset failure and recovery');
r = sh('bash', [join(ROOT, 'bin/reset-window.sh'), 'run', '--', 'bash', '-c', 'exit 3']);
check('7a failed reset keeps its exit code', r.code === 3, r.out.slice(-200));
check('7b and closes the window', bootstrap('check', '/dev/null').code === 0 && !!(await seederGrant('seed.pm@example.com', 'seed_pm_password')).error);
const bg = spawnSync('bash', ['-c', `bash ${join(ROOT, 'bin/reset-window.sh')} run -- sleep 120 & pid=$!; for i in $(seq 60); do [ "$(psql -X -At -d ${E.TEST_DB} -c "select status from companies where slug='harbourline-demo-evaluator'")" = active ] && break; sleep 1; done; kill -TERM $pid; wait $pid; echo "exit=$?"`], { encoding: 'utf8', env: E });
check('7c interrupted reset (TERM) exits 143', /exit=143/.test(bg.stdout), bg.stdout.slice(-200));
check('7d and closes the window', bootstrap('check', '/dev/null').code === 0 && membership('seed.pm@example.com', 'harbourline-demo') === 'suspended');
r = sh('bash', [join(ROOT, 'bin/reset-window.sh'), 'run', '--', 'docker', 'pause', E.KC_CONTAINER]);
check('7e Keycloak unreachable while closing: exit 70 with an alert', r.code === 70 && /ALERT/.test(r.out), `${r.code} ${r.out.slice(-200)}`);
check('7f memberships were suspended first anyway', membership('seed.pm@example.com', 'harbourline-demo') === 'suspended' && membership('seed.cashier@example.com', 'harbourline-demo-evaluator') === 'suspended');
sh('docker', ['unpause', E.KC_CONTAINER]);
for (let i = 0; i < 30 && sh('curl', ['-sf', `${KC}/realms/estatepro-demo`]).code !== 0; i += 1) await new Promise((res) => setTimeout(res, 1000));
r = sh('bash', [join(ROOT, 'bin/reset-window.sh'), 'run', '--', 'true']);
check('7g recovery: the next reset runs and closes cleanly', r.code === 0 && bootstrap('check', '/dev/null').code === 0 && !!(await seederGrant('seed.pm@example.com', 'seed_pm_password')).error, r.out.slice(-200));
// An evaluator active in the database (as during a live evaluation) must keep the window shut.
psql("insert into users (email, display_name, given_name, family_name, status, locale_code) values ('eval.two@example.net', 'Eval Two', 'Eval', 'Two', 'pending', 'en') on conflict (email) do nothing");
psql("insert into company_memberships (company_id, user_id, role_id, membership_type, status) select c.id, u.id, r.id, 'staff', 'active' from companies c join roles r on r.company_id = c.id and r.key = 'demo_evaluator', users u where c.slug = 'harbourline-demo-evaluator' and u.email = 'eval.two@example.net' on conflict (company_id, user_id) do update set status = 'active'");
r = sh('bash', [join(ROOT, 'bin/reset-window.sh'), 'run', '--', 'true']);
check('7h window refuses to open while an evaluator is active, and stays closed', r.code !== 0 && /refusing to make the evaluator copy writable/.test(r.out)
  && psql("select status from companies where slug = 'harbourline-demo-evaluator'") === 'read_only'
  && membership('seed.pm@example.com', 'harbourline-demo') === 'suspended' && !!(await seederGrant('seed.pm@example.com', 'seed_pm_password')).error, r.out.slice(-300));
sh('bash', ['-c', `printf '' > ${E.WORK}/none && bash ${ROOT}/sql/bootstrap.sh evaluators-sync ${E.WORK}/none`]);
bootstrap('apply');

section('8. Role escalation and forged tokens');
check('8a agent cannot change company settings', refused(await api(agent1, 'PUT', '/api/v1/settings/lettings', { company: c.guided, body: {} }), 'forbidden'));
check('8b agent cannot open the admin dashboard', refused(await api(agent1, 'GET', '/api/v1/dashboards/admin', { company: c.guided }), 'forbidden'));
check('8c technician cannot create contacts', refused(await api(tech, 'POST', '/api/v1/contacts', { company: c.guided, body: person('Nana Addo-Demo', c.guided) }), 'forbidden'));
check('8d staff API has no route to change memberships or roles', [
  await api(agent1, 'POST', '/api/v1/members', { company: c.guided, body: {} }),
  await api(agent1, 'PATCH', `/api/v1/members/${RANDOM_ID}`, { company: c.guided, body: { roleKey: 'company_owner' } }),
  await api(agent1, 'POST', '/api/v1/roles', { company: c.guided, body: {} })].every((x) => x.status === 404 || x.status === 405));
const real = await access(agent1);
const [h, , s] = real.split('.');
const forgedPayload = Buffer.from(JSON.stringify({ ...claims(real), email: 'presenter@example.com', sub: 'forged' })).toString('base64url');
check('8e token with altered claims (impersonating the owner) refused', (await api(`${h}.${forgedPayload}.${s}`, 'GET', '/api/v1/me')).status === 401);
const none = `${Buffer.from('{"alg":"none","typ":"JWT"}').toString('base64url')}.${forgedPayload}.`;
check('8f unsigned token refused', (await api(none, 'GET', '/api/v1/me')).status === 401);
const seederPm = await seederGrant('demo.pm@example.com', 'demo_pm_password');
check('8g staff password cannot obtain a token through the seeder client', !!seederPm.error);
psql("update company_memberships set role_id = (select id from roles where is_system and key = 'accountant') where user_id = (select id from users where email = 'demo.agent1@example.com') and company_id = (select id from companies where slug = 'harbourline-demo')");
r = await api(agent1, 'GET', '/api/v1/contacts', { company: c.guided });
check('8h even a role escalated in the database to accountant is refused without a second factor', r.status === 403 && /mfa/.test(r.code ?? ''), JSON.stringify(r.json).slice(0, 200));
bootstrap('apply');

section('9. Unauthorised financial operations');
check('9a agent cannot record payments', refused(await api(agent1, 'POST', '/api/v1/payments', { company: c.guided, body: {} }), 'forbidden'));
check('9b agent cannot import bank statements', refused(await api(agent1, 'POST', '/api/v1/payments/imports', { company: c.guided, body: {} }), 'forbidden'));
check('9c agent cannot refund, void or bounce', refused(await api(agent1, 'POST', `/api/v1/payments/${RANDOM_ID}/refund`, { company: c.guided, body: {} }))
  && refused(await api(agent1, 'POST', `/api/v1/payments/${RANDOM_ID}/void`, { company: c.guided, body: {} }))
  && refused(await api(agent1, 'POST', `/api/v1/payments/${RANDOM_ID}/bounce`, { company: c.guided, body: {} })));
check('9d technician cannot record payments', refused(await api(tech, 'POST', '/api/v1/payments', { company: c.guided, body: {} }), 'forbidden'));
check('9e cashier membership cannot be used outside the window', !!(await seederGrant('seed.cashier@example.com', 'seed_cashier_password')).error);
check('9f no bank-account or finance posting route exists in this release', (await api(agent1, 'POST', '/api/v1/bank-accounts', { company: c.guided, body: {} })).status === 404);

section('10. Final consistency');
check('10a check: consistent with the roster', bootstrap('check', '/dev/null').code === 0);

console.log(`== ${pass} passed, ${fail} failed`);
process.exit(fail === 0 ? 0 : 1);
