// Signs in through Keycloak's real login pages (web client, authorisation code + PKCE)
// and prints one JSON line describing the outcome:
//   {"outcome":"signed_in","tokens":{...}}        code exchanged for tokens
//   {"outcome":"denied"|"disabled"|"invalid"|"error","message":"..."}
// Handles the "update password" step of a first sign-in when NEW_PASSWORD is given.
//   node tests/browser-login.cjs <keycloak base URL> <email> <password> <redirect URI> [NEW_PASSWORD]
const { chromium } = require('playwright');
const crypto = require('crypto');

const [base, email, password, redirect, newPassword] = process.argv.slice(2);
const oidc = `${base}/realms/estatepro-demo/protocol/openid-connect`;
const out = (o) => { console.log(JSON.stringify(o)); };

(async () => {
  const verifier = crypto.randomBytes(32).toString('base64url');
  const challenge = crypto.createHash('sha256').update(verifier).digest('base64url');
  const browser = await chromium.launch();
  const page = await (await browser.newContext()).newPage();
  let code = null;
  page.on('request', (r) => { if (r.url().startsWith(redirect)) code = new URL(r.url()).searchParams.get('code'); });
  await page.goto(`${oidc}/auth?client_id=estatepro-web&response_type=code&scope=openid&redirect_uri=${encodeURIComponent(redirect)}&code_challenge=${challenge}&code_challenge_method=S256&state=s&nonce=n`);
  await page.fill('#username', email);
  await page.fill('#password', password);
  await page.click('#kc-login');
  for (let i = 0; i < 40 && !code; i += 1) {
    await page.waitForTimeout(250);
    if (code) break;
    if (newPassword && await page.locator('#password-new').count()) {
      await page.fill('#password-new', newPassword);
      await page.fill('#password-confirm', newPassword);
      await page.click('[type=submit]');
      continue;
    }
    const error = await page.locator('#kc-error-message, #input-error, .pf-v5-c-alert__title, .kc-feedback-text').allInnerTexts().catch(() => []);
    const text = error.join(' ').trim();
    if (text) {
      await browser.close();
      const outcome = /access denied/i.test(text) ? 'denied' : /disabled/i.test(text) ? 'disabled' : /invalid/i.test(text) ? 'invalid' : 'error';
      return out({ outcome, message: text.slice(0, 200) });
    }
  }
  await browser.close();
  if (!code) return out({ outcome: 'error', message: 'no authorisation code and no error shown' });
  const res = await fetch(`${oidc}/token`, {
    method: 'POST',
    body: new URLSearchParams({ grant_type: 'authorization_code', code, redirect_uri: redirect, client_id: 'estatepro-web', code_verifier: verifier }),
  });
  const tokens = await res.json();
  if (!tokens.access_token) return out({ outcome: 'error', message: JSON.stringify(tokens).slice(0, 200) });
  out({ outcome: 'signed_in', tokens: { access_token: tokens.access_token, refresh_token: tokens.refresh_token } });
})().catch((error) => { out({ outcome: 'error', message: String(error).slice(0, 200) }); process.exit(1); });
