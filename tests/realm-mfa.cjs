// Realm test, run by tests/test-realm.sh: signs in through Keycloak's real login pages as a
// user who must enrol an authenticator app, then signs in again with it, and prints the
// access-token claims the EstatePro API relies on (aud, email, email_verified, amr,
// auth_time). Needs Playwright with Chromium.
//   node tests/realm-mfa.cjs <keycloak base URL> <email> <password> <redirect URI>
const { chromium } = require('playwright');
const crypto = require('crypto');

const [base, email, password, redirect] = process.argv.slice(2);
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
const claims = (token) => JSON.parse(Buffer.from(token.split('.')[1], 'base64url'));

async function signIn(browser, step) {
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
  await step(page);
  for (let i = 0; i < 20 && !code; i += 1) await page.waitForTimeout(250);
  if (!code) throw new Error('no authorisation code');
  const res = await fetch(`${oidc}/token`, {
    method: 'POST',
    body: new URLSearchParams({ grant_type: 'authorization_code', code, redirect_uri: redirect, client_id: 'estatepro-web', code_verifier: verifier }),
  });
  const body = await res.json();
  if (!body.access_token) throw new Error(`token exchange failed: ${JSON.stringify(body)}`);
  return claims(body.access_token);
}

(async () => {
  const browser = await chromium.launch();
  let secret;
  const first = await signIn(browser, async (page) => {
    await page.click('#mode-manual').catch(() => {});
    secret = (await page.locator('#kc-totp-secret-key').innerText()).trim();
    await page.fill('#totp', totp(secret));
    await page.click('[type=submit]');
  });
  // Wait for the next 30 s window so the code differs from the one used to enrol.
  await new Promise((resolve) => setTimeout(resolve, 31000 - (Date.now() % 30000)));
  const second = await signIn(browser, async (page) => {
    await page.fill('#otp', totp(secret));
    await page.click('[type=submit]');
  });
  await browser.close();
  const pick = (c) => ({ aud: c.aud, email: c.email, email_verified: c.email_verified, amr: c.amr, auth_time: c.auth_time });
  console.log(JSON.stringify({ enrolment: pick(first), withAuthenticator: pick(second) }));
})().catch((error) => { console.error(error); process.exit(1); });
