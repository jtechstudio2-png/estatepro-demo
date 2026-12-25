// Signs in to the demo WEB APP through nginx, as a browser does: /auth/login on the web app,
// Keycloak's sign-in pages (with an authenticator app when the account needs one: enrols at the
// first sign-in and keeps the key in SECRET_FILE, mode 600), the web app's /auth/callback (its
// server-side code exchange), then opens PATH and reports what the page shows.
// When a company requires a second factor and the sign-in only enrolled one, EstatePro asks to
// sign in again with it: the helper does so ("stepUp": true in the result).
// Prints one JSON line: {"outcome":"signed_in","url":...,"status":...,"text":"..."} or
// {"outcome":"error","message":"..."}. Test helper for tests/test-containers.sh.
//   node tests/web-signin.cjs <web origin> <email> <password> <SECRET_FILE> <PATH> [HOST=IP,...]
// The host map points the public names at the machine running nginx (no DNS needed); the
// rehearsal certificate comes from a local CA, so only this test browser skips its check.
const { chromium } = require('playwright');
const crypto = require('crypto');
const fs = require('fs');

const [origin, email, password, secretFile, path, hostMap = ''] = process.argv.slice(2);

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

// A code is accepted once per 30 s window: wait for a fresh window if this one is spent.
async function answerOtp(page) {
  const used = `${secretFile}.last`;
  const window = Math.floor(Date.now() / 30000);
  if (fs.existsSync(used) && Number(fs.readFileSync(used, 'utf8')) >= window) await page.waitForTimeout(31000 - (Date.now() % 30000));
  fs.writeFileSync(used, String(Math.floor(Date.now() / 30000)));
  await page.fill('#otp', totp(fs.readFileSync(secretFile, 'utf8').trim()));
  await page.click('[type=submit]');
}
let stepUp = false;

(async () => {
  const rules = hostMap.split(',').filter(Boolean).map((p) => `MAP ${p.replace('=', ' ')}`).join(', ');
  const browser = await chromium.launch({ args: ['--no-proxy-server', ...(rules ? [`--host-resolver-rules=${rules}`] : [])] });
  const page = await (await browser.newContext({ ignoreHTTPSErrors: true })).newPage();
  await page.goto(`${origin}/auth/login?returnTo=${encodeURIComponent(path)}`);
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
    await answerOtp(page);
  }
  await page.waitForURL((u) => u.origin === origin && !u.pathname.startsWith('/auth/'), { timeout: 30000 });
  // Members of several companies choose one first (COMPANY: its exact name; default: the first).
  if (new URL(page.url()).pathname === '/select-company') {
    const company = process.env.COMPANY;
    const exact = company ? new RegExp(`^${company.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}$`) : null;
    const row = exact ? page.locator('li').filter({ has: page.locator('bdi', { hasText: exact }) }) : page.locator('li').first();
    // The buttons work once the page is hydrated: wait for it to settle, and click again if a
    // click arrived too early.
    await page.waitForLoadState('networkidle').catch(() => {});
    for (let attempt = 0; attempt < 10 && new URL(page.url()).pathname === '/select-company'; attempt += 1) {
      await row.getByRole('button').click();
      await page.waitForURL((u) => !u.pathname.startsWith('/select-company'), { timeout: 3000 }).catch(() => {});
      // A company that requires a second factor, after a sign-in that only enrolled one:
      // EstatePro asks to sign in again with it (step-up), as a user would.
      const again = page.getByRole('link', { name: 'Sign in again to continue' }).or(page.getByRole('button', { name: 'Sign in again to continue' }));
      if (new URL(page.url()).pathname === '/select-company' && await again.count()) {
        stepUp = true;
        await again.first().click();
        // stepUp=1 forces a fresh sign-in: password (and user name if asked), then the code.
        await page.waitForSelector('#otp, #password', { timeout: 30000 });
        if (await page.locator('#password').count()) {
          if (await page.locator('#username').count()) await page.fill('#username', email);
          await page.fill('#password', password);
          await page.click('#kc-login');
          await page.waitForSelector('#otp', { timeout: 30000 });
        }
        await answerOtp(page);
        await page.waitForURL((u) => u.origin === origin && !u.pathname.startsWith('/auth/'), { timeout: 30000 });
        await page.waitForLoadState('networkidle').catch(() => {});
      }
    }
    if (new URL(page.url()).pathname === '/select-company') throw new Error(`company choice did not open the company: ${(await page.locator('main').innerText()).replace(/\s+/g, ' ').slice(0, 400)}`);
  }
  const res = await page.goto(`${origin}${path}`);
  await page.waitForLoadState('networkidle').catch(() => {});
  const text = (await page.locator('main').first().innerText().catch(() => page.locator('body').innerText())).replace(/\s+/g, ' ').slice(0, 600);
  const cookies = (await page.context().cookies()).map((c) => ({ name: c.name, httpOnly: c.httpOnly, secure: c.secure, sameSite: c.sameSite }));
  // COOKIE_FILE: keep the web session cookie (mode 600) for follow-up requests by the test.
  if (process.env.COOKIE_FILE) {
    const jar = (await page.context().cookies()).filter((c) => c.name.startsWith('__Host-')).map((c) => `${c.name}=${c.value}`).join('; ');
    fs.writeFileSync(process.env.COOKIE_FILE, jar, { mode: 0o600 });
  }
  console.log(JSON.stringify({ outcome: 'signed_in', url: page.url(), status: res.status(), text, cookies, stepUp }));
  await browser.close();
})().catch((error) => { console.log(JSON.stringify({ outcome: 'error', message: String(error).slice(0, 400) })); process.exit(1); });
