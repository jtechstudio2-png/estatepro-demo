// Step 5 checks that run INSIDE the Compose stack (the "tools" container, on the internal
// networks), against the real API, real Keycloak sign-ins and real storage and scanner,
// inside a reset window (seed and verification identities enabled):
//   bin/reset-window.sh run -- $DEMO_NODE tests/container-checks.mjs COMPANY_ID EVALUATOR_ID
// Every request goes through the API; uploads go to the public storage name, through nginx, as
// a browser's would. Prints "ok ..." / "FAIL ..." lines and exits 1 on any failure.
import { Identity, ApiError, fictionalPdf, sha256Hex, sleep } from '../seed/lib.mjs';

const [guided, evaluator] = process.argv.slice(2);
let failed = 0;
const check = (label, pass, detail = '') => { if (!pass) failed += 1; console.log(`${pass ? 'ok' : 'FAIL'} ${label}${pass || !detail ? '' : ` (${detail})`}`); };
const status = async (who, method, path, opts = {}) => {
  try { return (await who.call(method, path, opts)).status; } catch (e) { if (e instanceof ApiError) return e.status; throw e; }
};
const items = (body) => (Array.isArray(body) ? body : (body?.data ?? body?.items ?? []));

const pm = new Identity('seed.pm@example.com', 'seed_pm_password');
const ev = new Identity('verify.evaluator@example.com', 'verify_evaluator_password');

// ---- evaluator: read-only, own company only
const evLeases = items((await ev.call('GET', 'leases?limit=50', { company: evaluator })).body);
check('C1 evaluator reads the evaluator copy through the API', evLeases.length > 0, String(evLeases.length));
const evProps = items((await ev.call('GET', 'properties?limit=5', { company: evaluator })).body);
const writeStatus = await status(ev, 'POST', 'properties', { company: evaluator, body: { name: 'should not exist (demo check)', propertyTypeCode: 'apartment_building' } });
check('C2 evaluator cannot create records (read-only company)', [403, 409, 423].includes(writeStatus), String(writeStatus));
const settingsStatus = await status(ev, 'PUT', 'settings/lettings', { company: evaluator, body: {} });
check('C3 evaluator cannot change settings', [403, 409, 423].includes(settingsStatus), String(settingsStatus));
check('C4 evaluator refused the guided company (company isolation)', (await status(ev, 'GET', 'leases', { company: guided })) === 403);
const pmProps = items((await pm.call('GET', 'properties?limit=5', { company: guided })).body);
const foreign = pmProps[0]?.id;
check('C5 a guided-company record is not visible through the evaluator copy',
  foreign && [403, 404].includes(await status(ev, 'GET', `properties/${foreign}`, { company: evaluator })), foreign ?? 'no property');
check('C6 the evaluator copy\'s records are separate from the guided company\'s',
  evProps.length > 0 && !evProps.some((p) => pmProps.some((q) => q.id === p.id)));

// ---- uploads through the public storage name, scanned by the worker with ClamAV
const lease = items((await pm.call('GET', 'leases?limit=1', { company: guided })).body)[0];
async function upload(title, file, contentType) {
  const ticket = (await pm.call('POST', 'documents/uploads', { company: guided, body: {
    entityType: 'lease', entityId: lease.id, title, documentTypeCode: 'other', isSigned: false,
    fileName: `${title.toLowerCase().replace(/[^a-z0-9]+/g, '-')}.pdf`, contentType, size: file.length, sha256: sha256Hex(file),
  } })).body;
  const url = new URL(ticket.uploadUrl);
  const put = await fetch(ticket.uploadUrl, { method: 'PUT', headers: { 'content-type': contentType }, body: file });
  const confirmed = (await pm.call('POST', `documents/uploads/${ticket.id}/confirm`, { company: guided })).body;
  let doc;
  for (let i = 0; i < 120; i += 1) {
    doc = (await pm.call('GET', `documents/${confirmed.id}`, { company: guided })).body;
    if (!['pending', 'scanning', 'uploaded'].includes(doc.scanStatus)) break;
    await sleep(1000);
  }
  return { url, put: put.status, scan: doc.scanStatus, id: doc.id };
}
const stamp = new Date().toISOString().slice(0, 19);
const clean = await upload(`Container check clean file ${stamp}`, fictionalPdf('Container check', ['Fictional file for the Step 5 upload check.']), 'application/pdf');
check('C7 upload URL is the public storage name over TLS (through nginx)', clean.url.protocol === 'https:' && clean.url.hostname === process.env.FILES_HOST, clean.url.host);
check('C8 a clean fictional PDF is stored and scanned clean', clean.put === 200 && clean.scan === 'clean', `${clean.put} ${clean.scan}`);
// The EICAR anti-malware test string: harmless, detected by every scanner as a test signature.
const eicar = Buffer.from('X5O!P%@AP[4\\PZX54(P^)7CC)7}$EICAR-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*');
const bad = await upload(`Container check EICAR test file ${stamp}`, eicar, 'application/pdf');
check('C9 the EICAR test file is detected as infected by the scanner', bad.scan === 'infected', `${bad.put} ${bad.scan}`);
const dl = await status(pm, 'GET', `documents/${bad.id}/download`, { company: guided });
check('C10 an infected file cannot be downloaded', [403, 404, 409, 410, 422, 423].includes(dl), String(dl));
const unsigned = await fetch(`${clean.url.origin}${clean.url.pathname}`);
check('C11 storage refuses an unsigned request for a stored file', unsigned.status === 403, String(unsigned.status));

console.log(failed ? `container checks: ${failed} failed` : 'container checks: all passed');
process.exit(failed ? 1 : 0);
