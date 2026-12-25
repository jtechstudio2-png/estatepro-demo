// Signs in through Keycloak's real login pages (web client, authorisation code + PKCE) as a
// user who needs an authenticator app: enrols one at the first sign-in (and writes its key to
// SECRET_FILE, mode 600), or answers with a code from the key in SECRET_FILE afterwards.
// Prints one JSON line: {"outcome":"signed_in","access_token":"...","amr":[...]} or
// {"outcome":"error","message":"..."}. Test helper; the key file stays in the test directory.
//   node tests/mfa-login.cjs <keycloak base URL> <email> <password> <redirect URI> <SECRET_FILE>
const { chromium } = require('playwright');
const crypto = require('crypto');
const fs = require('fs');

const [base, email, password, redirect, secretFile] = process.argv.slice(2);
const oidc = `${base}/realms/estatepro-demo/protocol/openid-connect`;

function base32(s) {
  const a = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
  let bits = '';
  for (const c of s.replace(/[\s=]/g, '').toUpperCase()) bits += a.indexOf(c).toString(2).padStart(5, '0');
  const out = [];
  for (let i = 0; i + 8 <= bits.length; i += 8) out.push(parseInt(bits.slice(i, i + 8), 2));
  return Buffer.from(out);
}
function totp(secret) {
  const counter = Buffer.alloc(8);
  counter.writeBigUInt64BE(BigInt(Math.floor(Date.now() / 30000)));
  const h = crypto.createHmac('sha1', base32(secret)).update(counter).digest();
  const o = h[h.length - 1] & 15;
  return String((h.readUInt32BE(o) & 0x7fffffff) % 1e6).padStart(6, '0');
}

(async () => {
  const browser = await chromium.launch();
  const verifier = crypto.randomBytes(32).toString('base64url');
  const challenge = crypto.createHash('sha256').update(verifier).digest('base64url');
  const page = await (await browser.newContext()).newPage();
  let code = null;
  // The redirect target is a placeholder host; the code is read from the request itself.
  page.on('request', (r) => { if (r.url().startsWith(redirect)) code = new URL(r.url()).searchParams.get('code'); });
  await page.goto(`${oidc}/auth?client_id=estatepro-web&response_type=code&scope=openid&redirect_uri=${encodeURIComponent(redirect)}&code_challenge=${challenge}&code_challenge_method=S256&state=s&nonce=n`);
  await page.fill('#username', email);
  await page.fill('#password', password);
  await page.click('#kc-login');
  await page.waitForLoadState('domcontentloaded');
  if (await page.locator('#totp').count()) {
    await page.click('#mode-manual').catch(() => {});
    const secret = (await page.locator('#kc-totp-secret-key').innerText()).trim();
    fs.writeFileSync(secretFile, secret, { mode: 0o600 });
    fs.writeFileSync(`${secretFile}.last`, String(Math.floor(Date.now() / 30000)));
    await page.fill('#totp', totp(secret));
    await page.click('[type=submit]');
  } else if (await page.locator('#otp').count()) {
    // A code is accepted once per 30 s window: wait for a fresh window if this one is spent.
    const used = `${secretFile}.last`;
    const window = Math.floor(Date.now() / 30000);
    if (fs.existsSync(used) && Number(fs.readFileSync(used, 'utf8')) >= window) await page.waitForTimeout(31000 - (Date.now() % 30000));
    fs.writeFileSync(used, String(Math.floor(Date.now() / 30000)));
    await page.fill('#otp', totp(fs.readFileSync(secretFile, 'utf8').trim()));
    await page.click('[type=submit]');
  }
  for (let i = 0; i < 40 && !code; i += 1) await page.waitForTimeout(250);
  await browser.close();
  if (!code) { console.log(JSON.stringify({ outcome: 'error', message: 'no authorisation code' })); return; }
  const res = await fetch(`${oidc}/token`, {
    method: 'POST',
    body: new URLSearchParams({ grant_type: 'authorization_code', code, redirect_uri: redirect, client_id: 'estatepro-web', code_verifier: verifier }),
  });
  const body = await res.json();
  if (!body.access_token) { console.log(JSON.stringify({ outcome: 'error', message: JSON.stringify(body) })); return; }
  const claims = JSON.parse(Buffer.from(body.access_token.split('.')[1], 'base64url'));
  console.log(JSON.stringify({ outcome: 'signed_in', access_token: body.access_token, amr: claims.amr }));
})().catch((error) => { console.log(JSON.stringify({ outcome: 'error', message: String(error).slice(0, 300) })); process.exit(1); });
